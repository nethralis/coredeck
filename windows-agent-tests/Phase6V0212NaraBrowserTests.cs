using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase6V0212NaraBrowserTests
{
    [Fact]
    public void AllowedIntents_IncludesPressKeyAndWindowAction_AndSystemPromptDocumentsThem()
    {
        Assert.True(NaraAssistantService.IsAllowedIntent("pressKey"));
        Assert.True(NaraAssistantService.IsAllowedIntent("windowAction"));
        Assert.Contains("pressKey", NaraAssistantService.AllowedIntentNames);
        Assert.Contains("windowAction", NaraAssistantService.AllowedIntentNames);

        var prompt = NaraAssistantService.BuildIntentSystemPrompt(isEnglish: true);
        Assert.Contains("pressKey", prompt, StringComparison.Ordinal);
        Assert.Contains("windowAction", prompt, StringComparison.Ordinal);
        Assert.Contains("ALT+F4", prompt, StringComparison.Ordinal);
        Assert.Contains("UNIVERSAL PLAY 4-LAYER", prompt, StringComparison.Ordinal);
        Assert.Contains("UNIVERSAL FULLSCREEN", prompt, StringComparison.Ordinal);

        // ParseAiModelJson accepts & normalizes pressKey and windowAction cleanly (never drops them to unknown/400)
        var parsedKey = NaraAssistantService.ParseAiModelJson(
            """{"intent":"pressKey","target":"alt f4","reply":"Pressed ALT+F4."}""",
            isEn: true);
        Assert.True(parsedKey.Ok);
        Assert.Equal("pressKey", parsedKey.Intent);
        Assert.Equal("ALT+F4", parsedKey.Target);
        Assert.Single(parsedKey.Actions);
        Assert.Equal("ALT+F4", parsedKey.Actions[0].Target);

        var parsedWin = NaraAssistantService.ParseAiModelJson(
            """{"intent":"windowAction","target":"minimize","secondaryTarget":"chrome","reply":"Minimized Chrome."}""",
            isEn: true);
        Assert.True(parsedWin.Ok);
        Assert.Equal("windowAction", parsedWin.Intent);
        Assert.Equal("minimize", parsedWin.Target);
        Assert.Equal("chrome", parsedWin.SecondaryTarget);
    }

    [Theory]
    [InlineData("do alt f4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("alt f4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("alt+f4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("press alt f4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("tekan alt f4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("pencet alt f 4", "ALT+F4", new[] { "ALT", "F4" })]
    [InlineData("ctrl w", "CTRL+W", new[] { "CTRL", "W" })]
    [InlineData("do ctrl w", "CTRL+W", new[] { "CTRL", "W" })]
    [InlineData("ctrl shift t", "CTRL+SHIFT+T", new[] { "CTRL", "SHIFT", "T" })]
    [InlineData("ctrl+shift+t", "CTRL+SHIFT+T", new[] { "CTRL", "SHIFT", "T" })]
    [InlineData("alt tab", "ALT+TAB", new[] { "ALT", "TAB" })]
    [InlineData("win d", "WIN+D", new[] { "WIN", "D" })]
    [InlineData("press f11", "F11", new[] { "F11" })]
    [InlineData("tekan esc", "ESC", new[] { "ESC" })]
    public void DeterministicHotkeyFastPath_MapsHotkeysToPressKey_NeverCloseApp(
        string input,
        string expectedCombo,
        string[] expectedTokens)
    {
        Assert.True(NaraAssistantService.TryParseDeterministicHotkey(input, out var tokens));
        Assert.Equal(expectedTokens, tokens);

        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: true);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("pressKey", hit.Intent);
        Assert.NotEqual("closeApp", hit.Intent);
        Assert.Equal(expectedCombo, hit.Target);
        Assert.Equal("local", hit.Provider);
        Assert.Equal("fast-path", hit.Model);
        Assert.Single(hit.Actions);
        Assert.Equal("pressKey", hit.Actions[0].Intent);
        Assert.Equal(expectedCombo, hit.Actions[0].Target);
    }

    [Theory]
    [InlineData("close chrome")]
    [InlineData("do my homework")]
    [InlineData("open youtube")]
    [InlineData("do a barrel roll")]
    [InlineData("tab")]
    public void DeterministicHotkeyFastPath_DoesNotHijackNormalPhrases(string input)
    {
        Assert.False(NaraAssistantService.TryParseDeterministicHotkey(input, out _));
    }

    [Fact]
    public void BuildCapabilitiesManifestJson_ContainsUniversalPlayAndFullscreenRules_WithZeroSiteHardcoding()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck_v0212_caps_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.json"));
            using var switcher = new AudioOutputSwitcher();
            using var mixer = new AudioMixerService(switcher);
            using var discord = new DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            var nara = new NaraAssistantService(store);
            var proxy = new NaraLiveProxyService(
                store,
                mixer,
                new InputService(),
                new WindowManagerService(),
                discord,
                new ScreenshotService(),
                new FileTransferService(tempDir),
                nara: nara);

            var manifestJson = proxy.BuildCapabilitiesManifestJson();
            using var doc = JsonDocument.Parse(manifestJson);
            var root = doc.RootElement;

            Assert.True(root.TryGetProperty("universalBrowserRules", out var rules));
            var playRule = rules.GetProperty("playRule").GetString() ?? string.Empty;
            var fsRule = rules.GetProperty("fullscreenRule").GetString() ?? string.Empty;

            // Universal 4-layer Play rule
            Assert.Contains("4-layer", playRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("<video>", playRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("<audio>", playRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("geometric", playRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("Vision", playRule, StringComparison.OrdinalIgnoreCase);

            // Universal Fullscreen cascade rule
            Assert.Contains("<button>", fsRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("30", fsRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("double-click", fsRule, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("cross-origin", fsRule, StringComparison.OrdinalIgnoreCase);

            // STRICT zero site-specific hardcoding in capabilities manifest
            var lowerManifest = manifestJson.ToLowerInvariant();
            foreach (var forbiddenSite in new[] { "tiktok", "youtube", "miruro", "idlix", "netflix", "bilibili", "hianime" })
            {
                Assert.DoesNotContain(forbiddenSite, lowerManifest);
            }
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public void TryMatchCachedScanElement_NeverMatchesVideoToShorts_AndGuardsShortQueries()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck_v0212_scan_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.json"));
            var svc = new NaraAssistantService(store);
            var win = new ForegroundWindowMeta(4201, "chrome", "Helium", "Video Feed - Helium");

            // Cache contains Shorts (even with "Short videos" alias) and "NEXT Ep 2"
            var onlyShortsAndNext = new[]
            {
                new NaraScannedElement("Shorts", new[] { "Short videos", "Shorts video", "YouTube Shorts" }, 0.12, 0.34),
                new NaraScannedElement("NEXT Ep 2", new[] { "Next Episode" }, 0.85, 0.72),
            };
            svc.SetScanCacheForTest(new NaraScreenScanCache(
                win.Hwnd, win.ProcessName, win.AppName, win.Title, 0, DateTimeOffset.UtcNow, onlyShortsAndNext));

            // Query "video" must NEVER match "Shorts"
            Assert.Null(svc.TryMatchCachedScanElement("video", 0, win));
            Assert.Null(svc.TryMatchCachedScanElement("klik video", 0, win));
            Assert.Null(svc.TryMatchCachedScanElement("play video", 0, win));

            // Short query "x" must NEVER falsely match "NEXT Ep 2"
            Assert.Null(svc.TryMatchCachedScanElement("x", 0, win));

            // Explicit query "shorts" SHOULD still match "Shorts"
            var shortsHit = svc.TryMatchCachedScanElement("shorts", 0, win);
            Assert.NotNull(shortsHit);
            Assert.Equal("Shorts", shortsHit!.Label);

            // When both Shorts and a real Main Video exist, "video" matches Main Video (skipping Shorts)
            var mixed = new[]
            {
                new NaraScannedElement("Shorts", new[] { "Short videos", "Shorts video" }, 0.12, 0.34),
                new NaraScannedElement("Main Video", new[] { "Video player" }, 0.50, 0.45),
            };
            svc.SetScanCacheForTest(new NaraScreenScanCache(
                win.Hwnd, win.ProcessName, win.AppName, win.Title, 0, DateTimeOffset.UtcNow, mixed));

            var videoHit = svc.TryMatchCachedScanElement("video", 0, win);
            Assert.NotNull(videoHit);
            Assert.Equal("Main Video", videoHit!.Label);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public void ShouldEscalateFullscreenToDoubleClick_RespectsDomSuccess_FKeyToggle_AndPlayerRect()
    {
        // 1. Extension already succeeded -> do NOT double-click
        using var actedOk = JsonDocument.Parse("""{"acted":true,"fullscreen":true}""");
        Assert.False(NaraLiveProxyService.ShouldEscalateFullscreenToDoubleClick(
            actedOk.RootElement, out _, out _, isFullscreenAfterFKey: false, wasFullscreenBefore: false));

        // 2. Cross-origin iframe / gesture policy blocked DOM fullscreen, F key did NOT enter fullscreen -> escalate with exact rect!
        using var needsDbl = JsonDocument.Parse("""{"acted":false,"fullscreen":false,"needsCenterDoubleClick":true,"rect":{"nx":0.48,"ny":0.42}}""");
        Assert.True(NaraLiveProxyService.ShouldEscalateFullscreenToDoubleClick(
            needsDbl.RootElement, out var nx, out var ny, isFullscreenAfterFKey: false, wasFullscreenBefore: false));
        Assert.InRange(nx, 0.479, 0.481);
        Assert.InRange(ny, 0.419, 0.421);

        // 3. Same blocked DOM response, but F key DID enter fullscreen -> do NOT double-click (would toggle back out!)
        Assert.False(NaraLiveProxyService.ShouldEscalateFullscreenToDoubleClick(
            needsDbl.RootElement, out _, out _, isFullscreenAfterFKey: true, wasFullscreenBefore: false));

        // 4. Page has no player at all -> do NOT blindly double-click article text
        using var noPlayer = JsonDocument.Parse("""{"acted":false,"hasPlayer":false,"needsCenterDoubleClick":false}""");
        Assert.False(NaraLiveProxyService.ShouldEscalateFullscreenToDoubleClick(
            noPlayer.RootElement, out _, out _, isFullscreenAfterFKey: false, wasFullscreenBefore: false));

        // 5. Extension timed out / offline (null) and F key unverified -> escalate to safe default player center (0.50, 0.48)
        Assert.True(NaraLiveProxyService.ShouldEscalateFullscreenToDoubleClick(
            null, out var defNx, out var defNy, isFullscreenAfterFKey: false, wasFullscreenBefore: false));
        Assert.InRange(defNx, 0.499, 0.501);
        Assert.InRange(defNy, 0.479, 0.481);
    }
}
