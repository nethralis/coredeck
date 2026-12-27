using System.Net;
using System.Net.NetworkInformation;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class FakeTimeProvider : TimeProvider
{
    private DateTimeOffset _utcNow;

    public FakeTimeProvider(DateTimeOffset startUtc) => _utcNow = startUtc;

    public override DateTimeOffset GetUtcNow() => _utcNow;

    public void Advance(TimeSpan delta) => _utcNow = _utcNow.Add(delta);
}

public sealed class SecurityFoundationTests : IDisposable
{
    private readonly string _tempDir;

    public SecurityFoundationTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "CoreDeckTests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void DpapiSecretStore_EncryptsOnDisk_ReloadsAndRevokesCleanly()
    {
        var dpapiPath = Path.Combine(_tempDir, "clients.dpapi");
        var store1 = new DpapiSecretStore(dpapiPath);

        var (info, secretB64) = store1.CreateClient("Pixel 8", "android");
        Assert.Equal("Pixel 8", info.DeviceName);

        // Verify disk file does NOT contain plaintext secret or clientId
        var rawFileText = Encoding.UTF8.GetString(File.ReadAllBytes(dpapiPath));
        Assert.DoesNotContain(secretB64, rawFileText, StringComparison.Ordinal);
        Assert.DoesNotContain(info.ClientId, rawFileText, StringComparison.Ordinal);

        // Reload in new store instance via DPAPI
        var store2 = new DpapiSecretStore(dpapiPath);
        Assert.True(store2.TryGetSecretBytes(info.ClientId, out var loadedBytes));
        Assert.Equal(Convert.FromBase64String(secretB64), loadedBytes);

        // Public list must NOT contain secret property
        var publicJson = JsonSerializer.Serialize(store2.ListClients());
        Assert.DoesNotContain(secretB64, publicJson, StringComparison.Ordinal);

        // Revoke
        Assert.True(store2.RevokeClient(info.ClientId));
        Assert.False(store2.TryGetSecretBytes(info.ClientId, out _));
    }

    [Fact]
    public void DpapiSecretStore_EncryptsAppSecretsOnDisk_AndMasksApiKeyHintsSafely()
    {
        var dpapiPath = Path.Combine(_tempDir, "clients.dpapi");
        var geminiNewKey = "AQ.Ab8RN6SuperSecretGeminiKeyValue7x9K";
        var geminiClassicKey = "AIzaSyD-ExampleClassicSecretKey1234";
        var groqKey = "gsk_ExampleSuperSecretGroqToken1a2b";

        var store1 = new DpapiSecretStore(dpapiPath);
        store1.SetSecret("nara.gemini_api_key", geminiNewKey);
        store1.SetSecret("nara.groq_api_key", groqKey);

        Assert.True(File.Exists(store1.SecretsFilePath));
        var rawCipherText = Encoding.UTF8.GetString(File.ReadAllBytes(store1.SecretsFilePath));
        Assert.DoesNotContain(geminiNewKey, rawCipherText, StringComparison.Ordinal);
        Assert.DoesNotContain(groqKey, rawCipherText, StringComparison.Ordinal);

        // Reload in fresh instance
        var store2 = new DpapiSecretStore(dpapiPath);
        Assert.Equal(geminiNewKey, store2.GetSecret("nara.gemini_api_key"));
        Assert.Equal(groqKey, store2.GetSecret("nara.groq_api_key"));

        // Safe non-reversible hints never expose raw keys
        var hintAq = DpapiSecretStore.MaskApiKeyHint(geminiNewKey);
        var hintAiza = DpapiSecretStore.MaskApiKeyHint(geminiClassicKey);
        var hintGroq = DpapiSecretStore.MaskApiKeyHint(groqKey);
        Assert.Equal("AQ...7x9K", hintAq);
        Assert.Equal("AIza...1234", hintAiza);
        Assert.Equal("gsk...1a2b", hintGroq);
        Assert.Equal("***", DpapiSecretStore.MaskApiKeyHint("short"));
        Assert.Null(DpapiSecretStore.MaskApiKeyHint(null));
        Assert.Null(DpapiSecretStore.MaskApiKeyHint("   "));

        // Clearing secret persists removal
        store2.SetSecret("nara.groq_api_key", "");
        Assert.False(store2.HasSecret("nara.groq_api_key"));
        var store3 = new DpapiSecretStore(dpapiPath);
        Assert.Null(store3.GetSecret("nara.groq_api_key"));
        Assert.Equal(geminiNewKey, store3.GetSecret("nara.gemini_api_key"));
    }

    [Fact]
    public void PairingService_SingleUseBurn_And_ExpiryEnforced()
    {
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 12, 26, 15, 0, 0, TimeSpan.Zero));
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "pair.dpapi"), clock);
        var pairing = new PairingService(store, clock);

        // 1. Valid claim works once, second claim with same code MUST fail
        var session1 = pairing.CreatePairingSession("IDEAPAD", new[] { "192.168.1.5" }, 51820);
        var claim1 = pairing.Claim(session1.PairCode, "My Phone", "android");
        Assert.True(claim1.Success);
        Assert.NotNull(claim1.ClientId);
        Assert.NotNull(claim1.ClientSecretBase64);

        var replayClaim = pairing.Claim(session1.PairCode, "Attacker", "android");
        Assert.False(replayClaim.Success);
        Assert.Equal("no_active_session", replayClaim.ErrorCode);

        // 2. Expired code MUST fail
        var session2 = pairing.CreatePairingSession("IDEAPAD", new[] { "192.168.1.5" }, 51820, TimeSpan.FromSeconds(120));
        clock.Advance(TimeSpan.FromSeconds(121));
        var expiredClaim = pairing.Claim(session2.PairCode, "Late Phone", "android");
        Assert.False(expiredClaim.Success);
        Assert.Equal("expired", expiredClaim.ErrorCode);
    }

    [Fact]
    public void HmacAuthVerifier_ValidatesSignature_BlocksTamperReplayAndSkew()
    {
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 12, 26, 15, 0, 0, TimeSpan.Zero));
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "hmac.dpapi"), clock);
        var (info, secretB64) = store.CreateClient("Galaxy", "android");
        var secretBytes = Convert.FromBase64String(secretB64);

        var verifier = new HmacAuthVerifier(store, clock);
        var ts = clock.GetUtcNow().ToUnixTimeSeconds();
        var nonce = "abcdef0123456789abcdef0123456789";
        var bodyBytes = Encoding.UTF8.GetBytes("{\"action\":\"lock\"}");
        var bodyHash = HmacAuthVerifier.ComputeBodySha256Hex(bodyBytes);
        var sig = HmacAuthVerifier.ComputeSignatureHex(secretBytes, "POST", "/api/v1/deck/power", ts, nonce, bodyHash);

        // 1. Valid request passes
        var ok = verifier.Verify(info.ClientId, ts.ToString(), nonce, sig, "POST", "/api/v1/deck/power", bodyHash);
        Assert.True(ok.IsValid);
        Assert.Equal(info.ClientId, ok.ClientId);

        // 2. Exact replay with same nonce MUST be rejected
        var replay = verifier.Verify(info.ClientId, ts.ToString(), nonce, sig, "POST", "/api/v1/deck/power", bodyHash);
        Assert.False(replay.IsValid);
        Assert.Equal("nonce_replayed", replay.ErrorReason);

        // 3. Tampered body MUST be rejected
        var nonce2 = "11111111111111112222222222222222";
        var tamperedHash = HmacAuthVerifier.ComputeBodySha256Hex(Encoding.UTF8.GetBytes("{\"action\":\"shutdown\"}"));
        var sigForOriginal = HmacAuthVerifier.ComputeSignatureHex(secretBytes, "POST", "/api/v1/deck/power", ts, nonce2, bodyHash);
        var tampered = verifier.Verify(info.ClientId, ts.ToString(), nonce2, sigForOriginal, "POST", "/api/v1/deck/power", tamperedHash);
        Assert.False(tampered.IsValid);
        Assert.Equal("signature_mismatch", tampered.ErrorReason);

        // 4. Stale timestamp (> 30s skew) MUST be rejected
        var staleTs = ts - 45;
        var nonce3 = "33333333333333334444444444444444";
        var staleSig = HmacAuthVerifier.ComputeSignatureHex(secretBytes, "GET", "/api/v1/auth/verify", staleTs, nonce3, HmacAuthVerifier.EmptyBodySha256Hex);
        var stale = verifier.Verify(info.ClientId, staleTs.ToString(), nonce3, staleSig, "GET", "/api/v1/auth/verify", HmacAuthVerifier.EmptyBodySha256Hex);
        Assert.False(stale.IsValid);
        Assert.Equal("timestamp_out_of_window", stale.ErrorReason);
    }

    [Fact]
    public void HmacAuthVerifier_KnownTestVector_MatchesCrossPlatformSpec()
    {
        // Shared test vector verified identically in Flutter (mobile-app/test/hmac_signer_test.dart)
        var secretBytes = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
        var bodyHash = HmacAuthVerifier.ComputeBodySha256Hex(Encoding.UTF8.GetBytes("{\"hello\":\"coredeck\"}"));
        var sig = HmacAuthVerifier.ComputeSignatureHex(
            secretBytes,
            "POST",
            "/api/v1/test?x=1",
            1798297200,
            "00112233445566778899aabbccddeeff",
            bodyHash);

        Assert.Equal("7f0a5dea4a18c8699c1847c181e1699355c7bd91838ec759c1d6c9fac0a516d7", bodyHash);
        Assert.Equal("c4a5379183cc98ad7af01346f1ea7219516587bf8fad65f2bce14dec958c9081", sig);
    }

    [Fact]
    public async Task LocalApiHost_EndToEndSecurity_EnforcesHmacNoCorsSingleUsePairAndRevoke()
    {
        var port = 51921;
        var db = new CoreDeck.Agent.Core.Storage.AppDbStore(Path.Combine(_tempDir, "e2e.db"));
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "e2e.dpapi"));
        var pairing = new PairingService(store);
        var verifier = new HmacAuthVerifier(store);

        await using var host = new LocalApiHost(store, pairing, verifier, db, port);
        await host.StartAsync();

        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // 1. Public health works & has NO wildcard CORS
        using var healthReq = new HttpRequestMessage(HttpMethod.Get, "/api/v1/health");
        healthReq.Headers.Add("Origin", "https://evil.example");
        var healthResp = await http.SendAsync(healthReq);
        Assert.Equal(HttpStatusCode.OK, healthResp.StatusCode);
        Assert.False(healthResp.Headers.Contains("Access-Control-Allow-Origin"));

        // 2. Protected route rejected without HMAC
        var unauthResp = await http.GetAsync("/api/v1/auth/verify");
        Assert.Equal(HttpStatusCode.Unauthorized, unauthResp.StatusCode);

        // 3. One-time QR pairing claim works once, second attempt fails
        var session = pairing.CreatePairingSession("TEST-PC", new[] { "127.0.0.1" }, port);
        var claimPayload = JsonSerializer.Serialize(new { pairCode = session.PairCode, deviceName = "TestPhone", platform = "android" });
        var claimResp = await http.PostAsync("/api/v1/pair/claim", new StringContent(claimPayload, Encoding.UTF8, "application/json"));
        Assert.Equal(HttpStatusCode.OK, claimResp.StatusCode);

        var claimJson = JsonDocument.Parse(await claimResp.Content.ReadAsStringAsync()).RootElement;
        var clientId = claimJson.GetProperty("clientId").GetString()!;
        var clientSecret = claimJson.GetProperty("clientSecret").GetString()!;
        var secretBytes = Convert.FromBase64String(clientSecret);

        var replayClaimResp = await http.PostAsync("/api/v1/pair/claim", new StringContent(claimPayload, Encoding.UTF8, "application/json"));
        Assert.Equal(HttpStatusCode.Unauthorized, replayClaimResp.StatusCode);

        // 4. Signed request passes & /api/v1/clients NEVER leaks clientSecret
        HttpRequestMessage BuildSigned(HttpMethod method, string path, string nonce)
        {
            var ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var sig = HmacAuthVerifier.ComputeSignatureHex(secretBytes, method.Method, path, ts, nonce, HmacAuthVerifier.EmptyBodySha256Hex);
            var req = new HttpRequestMessage(method, path);
            req.Headers.Add(HmacAuthVerifier.ClientHeader, clientId);
            req.Headers.Add(HmacAuthVerifier.TimestampHeader, ts.ToString());
            req.Headers.Add(HmacAuthVerifier.NonceHeader, nonce);
            req.Headers.Add(HmacAuthVerifier.SignatureHeader, sig);
            return req;
        }

        var verifyNonce = Guid.NewGuid().ToString("N");
        var verifyResp = await http.SendAsync(BuildSigned(HttpMethod.Get, "/api/v1/auth/verify", verifyNonce));
        Assert.Equal(HttpStatusCode.OK, verifyResp.StatusCode);

        // Exact nonce replay rejected
        var replayVerifyResp = await http.SendAsync(BuildSigned(HttpMethod.Get, "/api/v1/auth/verify", verifyNonce));
        Assert.Equal(HttpStatusCode.Unauthorized, replayVerifyResp.StatusCode);

        // Clients endpoint never exposes secret
        var clientsResp = await http.SendAsync(BuildSigned(HttpMethod.Get, "/api/v1/clients", Guid.NewGuid().ToString("N")));
        Assert.Equal(HttpStatusCode.OK, clientsResp.StatusCode);
        var clientsBody = await clientsResp.Content.ReadAsStringAsync();
        Assert.Contains(clientId, clientsBody, StringComparison.Ordinal);
        Assert.DoesNotContain(clientSecret, clientsBody, StringComparison.Ordinal);

        // 5. Revoke client immediately invalidates future requests
        var revokeResp = await http.SendAsync(BuildSigned(HttpMethod.Delete, $"/api/v1/clients/{clientId}", Guid.NewGuid().ToString("N")));
        Assert.Equal(HttpStatusCode.OK, revokeResp.StatusCode);

        var afterRevokeResp = await http.SendAsync(BuildSigned(HttpMethod.Get, "/api/v1/auth/verify", Guid.NewGuid().ToString("N")));
        Assert.Equal(HttpStatusCode.Unauthorized, afterRevokeResp.StatusCode);
    }

    [Fact]
    public async Task LocalApiHost_NaraConfigEndpoints_EnforceHmacAndNeverExposeRawApiKeys()
    {
        var port = 51922;
        var db = new CoreDeck.Agent.Core.Storage.AppDbStore(Path.Combine(_tempDir, "nara_e2e.db"));
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_e2e.dpapi"));
        var pairing = new PairingService(store);
        var verifier = new HmacAuthVerifier(store);

        using var audioSwitcher = new CoreDeck.Agent.Modules.Deck.AudioOutputSwitcher();
        using var audioMixer = new CoreDeck.Agent.Modules.Deck.AudioMixerService(audioSwitcher);
        using var deckRouter = new CoreDeck.Agent.Modules.Deck.DeckModuleRouter(
            new CoreDeck.Agent.Modules.Deck.PowerService(),
            audioMixer,
            new CoreDeck.Agent.Modules.Deck.InputService(),
            new CoreDeck.Agent.Modules.Deck.WindowManagerService(),
            db,
            discord: null,
            secretStore: store);

        await using var host = new LocalApiHost(store, pairing, verifier, db, port, deckRouter: deckRouter);
        await host.StartAsync();

        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // 1. Unauthenticated /api/v1/nara/config is rejected
        var unauth = await http.GetAsync("/api/v1/nara/config");
        Assert.Equal(HttpStatusCode.Unauthorized, unauth.StatusCode);

        // 2. Pair a client and send HMAC-signed POST + GET /api/v1/nara/config
        var (clientInfo, secretB64) = store.CreateClient("NaraPhone", "android");
        var secretBytes = Convert.FromBase64String(secretB64);

        HttpRequestMessage BuildSigned(HttpMethod method, string path, string? jsonBody = null)
        {
            var bodyBytes = jsonBody is null ? Array.Empty<byte>() : Encoding.UTF8.GetBytes(jsonBody);
            var bodyHash = bodyBytes.Length == 0
                ? HmacAuthVerifier.EmptyBodySha256Hex
                : HmacAuthVerifier.ComputeBodySha256Hex(bodyBytes);
            var ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var nonce = Guid.NewGuid().ToString("N");
            var sig = HmacAuthVerifier.ComputeSignatureHex(secretBytes, method.Method, path, ts, nonce, bodyHash);
            var req = new HttpRequestMessage(method, path);
            req.Headers.Add(HmacAuthVerifier.ClientHeader, clientInfo.ClientId);
            req.Headers.Add(HmacAuthVerifier.TimestampHeader, ts.ToString());
            req.Headers.Add(HmacAuthVerifier.NonceHeader, nonce);
            req.Headers.Add(HmacAuthVerifier.SignatureHeader, sig);
            if (jsonBody is not null)
            {
                req.Content = new StringContent(jsonBody, Encoding.UTF8, "application/json");
            }
            return req;
        }

        var rawGemini = "AQ.Ab8RN6EndToEndSecretKey7x9K";
        var rawGroq = "gsk_EndToEndSecretGroqKey1a2b";
        var postJson = JsonSerializer.Serialize(new { provider = "auto", geminiApiKey = rawGemini, groqApiKey = rawGroq });
        var postResp = await http.SendAsync(BuildSigned(HttpMethod.Post, "/api/v1/nara/config", postJson));
        Assert.Equal(HttpStatusCode.OK, postResp.StatusCode);
        var postBody = await postResp.Content.ReadAsStringAsync();
        Assert.Contains("\"ok\":true", postBody);
        Assert.Contains("\"geminiKeyHint\":\"AQ...7x9K\"", postBody);
        Assert.Contains("\"groqKeyHint\":\"gsk...1a2b\"", postBody);
        Assert.DoesNotContain(rawGemini, postBody, StringComparison.Ordinal);
        Assert.DoesNotContain(rawGroq, postBody, StringComparison.Ordinal);

        // 3. GET /api/v1/nara/config returns masked hints only
        var getResp = await http.SendAsync(BuildSigned(HttpMethod.Get, "/api/v1/nara/config"));
        Assert.Equal(HttpStatusCode.OK, getResp.StatusCode);
        var getBody = await getResp.Content.ReadAsStringAsync();
        Assert.Contains("\"geminiConfigured\":true", getBody);
        Assert.Contains("\"geminiKeyHint\":\"AQ...7x9K\"", getBody);
        Assert.Contains("\"ttsVoice\":\"en-US-AvaMultilingualNeural\"", getBody);
        Assert.DoesNotContain(rawGemini, getBody, StringComparison.Ordinal);
        Assert.DoesNotContain(rawGroq, getBody, StringComparison.Ordinal);

        // 4. Health reports current AgentVersion
        var healthBody = await http.GetStringAsync("/api/v1/health");
        Assert.Contains($"\"version\":\"{LocalApiHost.AgentVersion}\"", healthBody);
    }

    [Fact]
    public void NetworkInterfaceHelper_FiltersOutVirtualAdaptersAndPrioritizesGatewayLan()
    {
        var candidates = new[]
        {
            new NetworkAdapterCandidate("vEthernet (WSL)", "Hyper-V Virtual Ethernet Adapter", NetworkInterfaceType.Ethernet, OperationalStatus.Up, false, new[] { IPAddress.Parse("172.25.16.1") }),
            new NetworkAdapterCandidate("DockerNAT", "Docker Virtual Adapter", NetworkInterfaceType.Ethernet, OperationalStatus.Up, false, new[] { IPAddress.Parse("10.0.75.1") }),
            new NetworkAdapterCandidate("Ethernet", "Realtek PCIe", NetworkInterfaceType.Ethernet, OperationalStatus.Down, true, new[] { IPAddress.Parse("192.168.1.50") }),
            new NetworkAdapterCandidate("Wi-Fi", "Intel(R) Wi-Fi 6 AX201", NetworkInterfaceType.Wireless80211, OperationalStatus.Up, true, new[] { IPAddress.Parse("192.168.1.24") }),
            new NetworkAdapterCandidate("APIPA", "Unconfigured NIC", NetworkInterfaceType.Ethernet, OperationalStatus.Up, false, new[] { IPAddress.Parse("169.254.12.34") }),
        };

        var result = NetworkInterfaceHelper.FilterActiveIpv4Addresses(candidates);
        Assert.Single(result);
        Assert.Equal("192.168.1.24", result[0]);
    }
}
