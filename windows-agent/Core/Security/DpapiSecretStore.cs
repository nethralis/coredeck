using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace CoreDeck.Agent.Core.Security;

public sealed record PairedClientPublicInfo(
    string ClientId,
    string DeviceName,
    string Platform,
    DateTimeOffset PairedAtUtc,
    DateTimeOffset LastSeenUtc);

public sealed class DpapiSecretStore
{
    private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("CoreDeck.DpapiSecretStore.v1");
    private static readonly byte[] AppSecretsEntropy = Encoding.UTF8.GetBytes("CoreDeck.DpapiAppSecrets.v1");
    private static readonly TimeSpan LastSeenPersistInterval = TimeSpan.FromMinutes(5);

    private readonly string _filePath;
    private readonly string _secretsFilePath;
    private readonly TimeProvider _timeProvider;
    private readonly object _gate = new();
    private readonly Dictionary<string, StoredClientRecord> _clients = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _appSecrets = new(StringComparer.Ordinal);
    private DateTimeOffset _lastPersistUtc = DateTimeOffset.MinValue;

    public string FilePath => _filePath;
    public string SecretsFilePath => _secretsFilePath;

    public DpapiSecretStore(string? filePath = null, TimeProvider? timeProvider = null)
    {
        _timeProvider = timeProvider ?? TimeProvider.System;
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CoreDeck",
            "clients.dpapi");

        var dir = Path.GetDirectoryName(_filePath) ?? Environment.CurrentDirectory;
        var baseName = Path.GetFileNameWithoutExtension(_filePath);
        _secretsFilePath = Path.Combine(dir, $"{baseName}.secrets.dpapi");

        LoadFromDisk();
        LoadAppSecretsFromDisk();
    }

    public (PairedClientPublicInfo Info, string ClientSecretBase64) CreateClient(string deviceName, string platform)
    {
        var cleanName = string.IsNullOrWhiteSpace(deviceName) ? "Android Device" : deviceName.Trim();
        if (cleanName.Length > 64) cleanName = cleanName[..64];

        var cleanPlatform = string.IsNullOrWhiteSpace(platform) ? "android" : platform.Trim().ToLowerInvariant();
        if (cleanPlatform.Length > 24) cleanPlatform = cleanPlatform[..24];

        var clientId = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
        var secretBytes = RandomNumberGenerator.GetBytes(32);
        var secretBase64 = Convert.ToBase64String(secretBytes);
        var now = _timeProvider.GetUtcNow();

        var record = new StoredClientRecord
        {
            ClientId = clientId,
            SecretBase64 = secretBase64,
            DeviceName = cleanName,
            Platform = cleanPlatform,
            PairedAtUtc = now,
            LastSeenUtc = now
        };

        lock (_gate)
        {
            _clients[clientId] = record;
            PersistLocked();
        }

        return (record.ToPublicInfo(), secretBase64);
    }

    public bool TryGetSecretBytes(string clientId, out byte[] secretBytes)
    {
        secretBytes = Array.Empty<byte>();
        if (string.IsNullOrWhiteSpace(clientId)) return false;

        lock (_gate)
        {
            if (!_clients.TryGetValue(clientId, out var rec))
            {
                return false;
            }

            try
            {
                secretBytes = Convert.FromBase64String(rec.SecretBase64);
                return secretBytes.Length == 32;
            }
            catch
            {
                return false;
            }
        }
    }

    public PairedClientPublicInfo? GetClientInfo(string clientId)
    {
        if (string.IsNullOrWhiteSpace(clientId)) return null;
        lock (_gate)
        {
            return _clients.TryGetValue(clientId, out var rec) ? rec.ToPublicInfo() : null;
        }
    }

    public IReadOnlyList<PairedClientPublicInfo> ListClients()
    {
        lock (_gate)
        {
            return _clients.Values
                .OrderByDescending(c => c.LastSeenUtc)
                .Select(c => c.ToPublicInfo())
                .ToList();
        }
    }

    public void TouchLastSeen(string clientId)
    {
        if (string.IsNullOrWhiteSpace(clientId)) return;
        lock (_gate)
        {
            if (!_clients.TryGetValue(clientId, out var rec)) return;
            var now = _timeProvider.GetUtcNow();
            rec.LastSeenUtc = now;
            if (now - _lastPersistUtc >= LastSeenPersistInterval)
            {
                PersistLocked();
            }
        }
    }

    public bool RevokeClient(string clientId)
    {
        if (string.IsNullOrWhiteSpace(clientId)) return false;
        lock (_gate)
        {
            if (!_clients.Remove(clientId)) return false;
            PersistLocked();
            return true;
        }
    }

    public int Count
    {
        get
        {
            lock (_gate) return _clients.Count;
        }
    }

    /// <summary>
    /// Stores or deletes an arbitrary sensitive application secret (e.g. Gemini / Groq API key)
    /// encrypted via Windows DPAPI CurrentUser scope. Passing null or empty clears the secret.
    /// </summary>
    public void SetSecret(string key, string? value)
    {
        if (string.IsNullOrWhiteSpace(key)) return;
        var cleanKey = key.Trim();

        lock (_gate)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                if (_appSecrets.Remove(cleanKey))
                {
                    PersistAppSecretsLocked();
                }
                return;
            }

            _appSecrets[cleanKey] = value.Trim();
            PersistAppSecretsLocked();
        }
    }

    public string? GetSecret(string key)
    {
        if (string.IsNullOrWhiteSpace(key)) return null;
        lock (_gate)
        {
            return _appSecrets.TryGetValue(key.Trim(), out var val) && !string.IsNullOrWhiteSpace(val)
                ? val
                : null;
        }
    }

    public bool HasSecret(string key) => !string.IsNullOrWhiteSpace(GetSecret(key));

    /// <summary>
    /// Returns a safe, non-reversible masked hint (e.g. "AQ...7x9K", "AIza...1234", "gsk...1a2b").
    /// NEVER returns a raw key.
    /// </summary>
    public static string? MaskApiKeyHint(string? rawKey)
    {
        if (string.IsNullOrWhiteSpace(rawKey)) return null;
        var key = rawKey.Trim();
        if (key.Length < 8) return "***";

        string prefix;
        if (key.StartsWith("AIza", StringComparison.Ordinal))
        {
            prefix = "AIza";
        }
        else if (key.StartsWith("AQ", StringComparison.Ordinal))
        {
            prefix = "AQ";
        }
        else if (key.StartsWith("gsk", StringComparison.OrdinalIgnoreCase))
        {
            prefix = key[..3];
        }
        else
        {
            prefix = key[..Math.Min(3, key.Length / 2)];
        }

        var suffix = key[^4..];
        return $"{prefix}...{suffix}";
    }

    private void LoadAppSecretsFromDisk()
    {
        if (!File.Exists(_secretsFilePath)) return;

        try
        {
            var encrypted = File.ReadAllBytes(_secretsFilePath);
            var plain = ProtectedData.Unprotect(encrypted, AppSecretsEntropy, DataProtectionScope.CurrentUser);
            try
            {
                var dict = JsonSerializer.Deserialize<Dictionary<string, string>>(plain);
                if (dict is null) return;

                lock (_gate)
                {
                    _appSecrets.Clear();
                    foreach (var kv in dict)
                    {
                        if (!string.IsNullOrWhiteSpace(kv.Key) && !string.IsNullOrWhiteSpace(kv.Value))
                        {
                            _appSecrets[kv.Key] = kv.Value;
                        }
                    }
                }
            }
            finally
            {
                Array.Clear(plain, 0, plain.Length);
            }
        }
        catch
        {
            // Corrupted or undecryptable store (different Windows user profile): start clean safely.
        }
    }

    private void PersistAppSecretsLocked()
    {
        var dir = Path.GetDirectoryName(_secretsFilePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var plain = JsonSerializer.SerializeToUtf8Bytes(_appSecrets);
        var encrypted = ProtectedData.Protect(plain, AppSecretsEntropy, DataProtectionScope.CurrentUser);
        Array.Clear(plain, 0, plain.Length);

        var tempPath = _secretsFilePath + ".tmp";
        File.WriteAllBytes(tempPath, encrypted);
        File.Move(tempPath, _secretsFilePath, overwrite: true);
    }

    private void LoadFromDisk()
    {
        if (!File.Exists(_filePath)) return;

        try
        {
            var encrypted = File.ReadAllBytes(_filePath);
            var plain = ProtectedData.Unprotect(encrypted, Entropy, DataProtectionScope.CurrentUser);
            var list = JsonSerializer.Deserialize<List<StoredClientRecord>>(plain);
            if (list is null) return;

            lock (_gate)
            {
                _clients.Clear();
                foreach (var rec in list)
                {
                    if (!string.IsNullOrWhiteSpace(rec.ClientId) && !string.IsNullOrWhiteSpace(rec.SecretBase64))
                    {
                        _clients[rec.ClientId] = rec;
                    }
                }
            }
        }
        catch
        {
            // Corrupted or undecryptable store (e.g., different Windows user profile): start clean safely.
        }
    }

    private void PersistLocked()
    {
        var dir = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var plain = JsonSerializer.SerializeToUtf8Bytes(_clients.Values.ToList());
        var encrypted = ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser);
        Array.Clear(plain, 0, plain.Length);

        var tempPath = _filePath + ".tmp";
        File.WriteAllBytes(tempPath, encrypted);
        File.Move(tempPath, _filePath, overwrite: true);
        _lastPersistUtc = _timeProvider.GetUtcNow();
    }

    private sealed class StoredClientRecord
    {
        public string ClientId { get; set; } = string.Empty;
        public string SecretBase64 { get; set; } = string.Empty;
        public string DeviceName { get; set; } = string.Empty;
        public string Platform { get; set; } = string.Empty;
        public DateTimeOffset PairedAtUtc { get; set; }
        public DateTimeOffset LastSeenUtc { get; set; }

        public PairedClientPublicInfo ToPublicInfo() =>
            new(ClientId, DeviceName, Platform, PairedAtUtc, LastSeenUtc);
    }
}
