using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace CoreDeck.Agent.Core.Security;

public sealed record PairingSession(
    string PairCode,
    DateTimeOffset CreatedAtUtc,
    DateTimeOffset ExpiresAtUtc,
    string QrPayloadJson);

public sealed record PairClaimResult(
    bool Success,
    string? ErrorCode,
    string? ClientId,
    string? ClientSecretBase64,
    PairedClientPublicInfo? ClientInfo);

public sealed class PairingService
{
    public static readonly TimeSpan DefaultTtl = TimeSpan.FromSeconds(120);

    private readonly DpapiSecretStore _secretStore;
    private readonly TimeProvider _timeProvider;
    private readonly object _gate = new();
    private ActiveSession? _active;

    public event Action<PairedClientPublicInfo>? PairingClaimed;

    public PairingService(DpapiSecretStore secretStore, TimeProvider? timeProvider = null)
    {
        _secretStore = secretStore;
        _timeProvider = timeProvider ?? TimeProvider.System;
    }

    public PairingSession CreatePairingSession(
        string hostName,
        IReadOnlyList<string> activeIps,
        int port,
        TimeSpan? ttl = null)
    {
        var effectiveTtl = ttl ?? DefaultTtl;
        if (effectiveTtl <= TimeSpan.Zero || effectiveTtl > TimeSpan.FromMinutes(10))
        {
            effectiveTtl = DefaultTtl;
        }

        var now = _timeProvider.GetUtcNow();
        var expiresAt = now.Add(effectiveTtl);
        var pairCode = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();

        var qrObj = new
        {
            v = 1,
            app = "coredeck",
            host = hostName,
            ips = activeIps,
            port,
            pairCode,
            exp = expiresAt.ToUnixTimeSeconds()
        };

        var qrJson = JsonSerializer.Serialize(qrObj);
        var session = new PairingSession(pairCode, now, expiresAt, qrJson);

        lock (_gate)
        {
            _active = new ActiveSession(Encoding.UTF8.GetBytes(pairCode), expiresAt);
        }

        return session;
    }

    public PairClaimResult Claim(string? pairCode, string? deviceName, string? platform)
    {
        if (string.IsNullOrWhiteSpace(pairCode))
        {
            return new PairClaimResult(false, "invalid_code", null, null, null);
        }

        var providedBytes = Encoding.UTF8.GetBytes(pairCode.Trim().ToLowerInvariant());
        var now = _timeProvider.GetUtcNow();

        lock (_gate)
        {
            if (_active is null)
            {
                return new PairClaimResult(false, "no_active_session", null, null, null);
            }

            if (now > _active.ExpiresAtUtc)
            {
                _active = null;
                return new PairClaimResult(false, "expired", null, null, null);
            }

            var matches = providedBytes.Length == _active.PairCodeBytes.Length &&
                          CryptographicOperations.FixedTimeEquals(providedBytes, _active.PairCodeBytes);
            if (!matches)
            {
                return new PairClaimResult(false, "invalid_code", null, null, null);
            }

            // Single-use burn: invalidate immediately before issuing credentials.
            Array.Clear(_active.PairCodeBytes, 0, _active.PairCodeBytes.Length);
            _active = null;
        }

        var (info, secretBase64) = _secretStore.CreateClient(
            deviceName ?? "Android Device",
            platform ?? "android");

        PairingClaimed?.Invoke(info);
        return new PairClaimResult(true, null, info.ClientId, secretBase64, info);
    }

    public void CancelActiveSession()
    {
        lock (_gate)
        {
            if (_active is not null)
            {
                Array.Clear(_active.PairCodeBytes, 0, _active.PairCodeBytes.Length);
                _active = null;
            }
        }
    }

    public bool HasActiveSession
    {
        get
        {
            lock (_gate)
            {
                if (_active is null) return false;
                if (_timeProvider.GetUtcNow() > _active.ExpiresAtUtc)
                {
                    _active = null;
                    return false;
                }
                return true;
            }
        }
    }

    private sealed record ActiveSession(byte[] PairCodeBytes, DateTimeOffset ExpiresAtUtc);
}
