using System.Security.Cryptography;
using System.Text;

namespace CoreDeck.Agent.Core.Security;

public sealed record HmacVerificationResult(bool IsValid, string? ErrorReason, string? ClientId);

public sealed class HmacAuthVerifier
{
    public const string ClientHeader = "X-CoreDeck-Client";
    public const string TimestampHeader = "X-CoreDeck-Timestamp";
    public const string NonceHeader = "X-CoreDeck-Nonce";
    public const string SignatureHeader = "X-CoreDeck-Signature";
    public const string EmptyBodySha256Hex = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

    public static readonly TimeSpan AllowedClockSkew = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan NonceTtl = TimeSpan.FromSeconds(60);
    private const int MaxNonceCacheEntries = 4096;

    private readonly DpapiSecretStore _secretStore;
    private readonly TimeProvider _timeProvider;
    private readonly object _nonceGate = new();
    private readonly Dictionary<string, DateTimeOffset> _usedNonces = new(StringComparer.Ordinal);

    public HmacAuthVerifier(DpapiSecretStore secretStore, TimeProvider? timeProvider = null)
    {
        _secretStore = secretStore;
        _timeProvider = timeProvider ?? TimeProvider.System;
    }

    public static string ComputeBodySha256Hex(ReadOnlySpan<byte> body)
    {
        if (body.IsEmpty) return EmptyBodySha256Hex;
        Span<byte> hash = stackalloc byte[32];
        SHA256.HashData(body, hash);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static string BuildCanonicalString(
        string method,
        string pathAndQuery,
        long timestampUnixSeconds,
        string nonce,
        string bodySha256Hex)
    {
        return $"{method.ToUpperInvariant()}\n{pathAndQuery}\n{timestampUnixSeconds}\n{nonce}\n{bodySha256Hex.ToLowerInvariant()}";
    }

    public static string ComputeSignatureHex(
        byte[] secretBytes,
        string method,
        string pathAndQuery,
        long timestampUnixSeconds,
        string nonce,
        string bodySha256Hex)
    {
        var canonical = BuildCanonicalString(method, pathAndQuery, timestampUnixSeconds, nonce, bodySha256Hex);
        var mac = HMACSHA256.HashData(secretBytes, Encoding.UTF8.GetBytes(canonical));
        return Convert.ToHexString(mac).ToLowerInvariant();
    }

    public HmacVerificationResult Verify(
        string? clientId,
        string? timestampHeader,
        string? nonce,
        string? signatureHex,
        string method,
        string pathAndQuery,
        string bodySha256Hex)
    {
        if (string.IsNullOrWhiteSpace(clientId) ||
            string.IsNullOrWhiteSpace(timestampHeader) ||
            string.IsNullOrWhiteSpace(nonce) ||
            string.IsNullOrWhiteSpace(signatureHex))
        {
            return new HmacVerificationResult(false, "missing_auth_headers", null);
        }

        if (nonce.Length < 16 || nonce.Length > 128)
        {
            return new HmacVerificationResult(false, "invalid_nonce", null);
        }

        if (!long.TryParse(timestampHeader.Trim(), out var tsSeconds))
        {
            return new HmacVerificationResult(false, "invalid_timestamp", null);
        }

        var now = _timeProvider.GetUtcNow();
        var skew = Math.Abs(now.ToUnixTimeSeconds() - tsSeconds);
        if (skew > (long)AllowedClockSkew.TotalSeconds)
        {
            return new HmacVerificationResult(false, "timestamp_out_of_window", null);
        }

        var trimmedClient = clientId.Trim();
        if (!_secretStore.TryGetSecretBytes(trimmedClient, out var secretBytes))
        {
            return new HmacVerificationResult(false, "unknown_client", null);
        }

        byte[] providedSigBytes;
        try
        {
            var trimmedSig = signatureHex.Trim();
            if (trimmedSig.Length != 64)
            {
                return new HmacVerificationResult(false, "invalid_signature_format", null);
            }
            providedSigBytes = Convert.FromHexString(trimmedSig);
        }
        catch
        {
            return new HmacVerificationResult(false, "invalid_signature_format", null);
        }

        var canonical = BuildCanonicalString(method, pathAndQuery, tsSeconds, nonce.Trim(), bodySha256Hex);
        var expectedSigBytes = HMACSHA256.HashData(secretBytes, Encoding.UTF8.GetBytes(canonical));
        Array.Clear(secretBytes, 0, secretBytes.Length);

        if (!CryptographicOperations.FixedTimeEquals(expectedSigBytes, providedSigBytes))
        {
            return new HmacVerificationResult(false, "signature_mismatch", null);
        }

        // Anti-replay nonce check runs only after HMAC verification succeeds, preventing unauthenticated cache DoS.
        var nonceKey = $"{trimmedClient}:{nonce.Trim()}";
        lock (_nonceGate)
        {
            PruneExpiredNoncesLocked(now);
            if (_usedNonces.ContainsKey(nonceKey))
            {
                return new HmacVerificationResult(false, "nonce_replayed", null);
            }

            if (_usedNonces.Count >= MaxNonceCacheEntries)
            {
                // Evict oldest entry defensively.
                var oldestKey = _usedNonces.OrderBy(kv => kv.Value).First().Key;
                _usedNonces.Remove(oldestKey);
            }

            _usedNonces[nonceKey] = now.Add(NonceTtl);
        }

        _secretStore.TouchLastSeen(trimmedClient);
        return new HmacVerificationResult(true, null, trimmedClient);
    }

    private void PruneExpiredNoncesLocked(DateTimeOffset now)
    {
        if (_usedNonces.Count == 0) return;

        List<string>? expired = null;
        foreach (var kv in _usedNonces)
        {
            if (kv.Value <= now)
            {
                expired ??= new List<string>();
                expired.Add(kv.Key);
            }
        }

        if (expired is not null)
        {
            foreach (var key in expired)
            {
                _usedNonces.Remove(key);
            }
        }
    }
}
