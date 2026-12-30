using System.Net;
using System.Text;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Deck;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class DeckModulesTests : IDisposable
{
    private readonly string _tempDir;

    public DeckModulesTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "CoreDeckDeckTests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void WindowManager_WhitelistProtectsCoreDeckAndExplorer()
    {
        Assert.True(WindowManagerService.IsProtectedProcess("CoreDeck.Agent"));
        Assert.True(WindowManagerService.IsProtectedProcess("coredeck.agent"));
        Assert.True(WindowManagerService.IsProtectedProcess("explorer"));
        Assert.True(WindowManagerService.IsProtectedProcess("unknown", "Shell_TrayWnd"));
        Assert.True(WindowManagerService.IsProtectedProcess("unknown", "Progman"));

        Assert.False(WindowManagerService.IsProtectedProcess("notepad"));
        Assert.False(WindowManagerService.IsProtectedProcess("chrome"));
        Assert.False(WindowManagerService.IsProtectedProcess("Code"));
    }

    [Fact]
    public void InputService_ResolvesValidKeysAndRejectsUnknown()
    {
        Assert.True(InputService.TryResolveVirtualKey("CTRL", out var ctrl));
        Assert.Equal(0x11, ctrl);
        Assert.True(InputService.TryResolveVirtualKey("MEDIA_PLAY_PAUSE", out var play));
        Assert.Equal(0xB3, play);
        Assert.True(InputService.TryResolveVirtualKey("m", out var m));
        Assert.Equal((ushort)'M', m);

        Assert.False(InputService.TryResolveVirtualKey("", out _));
        Assert.False(InputService.TryResolveVirtualKey("SUPER_FAKE_KEY", out _));

        // Snip Tool (WIN+SHIFT+S) detection for cursor wake & Ctrl+W close tab key
        Assert.True(InputService.IsSnipToolCombo(new[] { "WIN", "SHIFT", "S" }));
        Assert.True(InputService.IsSnipToolCombo(new[] { "lwin", "shift", "s" }));
        Assert.False(InputService.IsSnipToolCombo(new[] { "CTRL", "W" }));
        Assert.False(InputService.IsSnipToolCombo(new[] { "WIN", "S" }));
        Assert.True(InputService.TryResolveVirtualKey("W", out var wKey));
        Assert.Equal((ushort)'W', wKey);
    }

    [Fact]
    public void InputService_TypeTextBatching_PreservesLongParagraphsNewlinesAndSurrogatePairsWithout256CharTruncation()
    {
        // > 500 chars multi-paragraph text with CRLF, LF, and UTF-16 surrogate pair right at a 64-char boundary
        var prefix63 = new string('A', 63);
        var emoji = "\U0001F680"; // 2 UTF-16 code units (high+low surrogate)
        var longParagraph = prefix63 + emoji + "\r\n" + string.Join("\n", Enumerable.Range(1, 15).Select(i => $"Paragraf {i}: CoreDeck Monitor & Keyboard Relay menulis teks panjang tanpa terpotong sama sekali."));
        Assert.True(longParagraph.Length > 700);

        var dispatchedBatches = new List<string>();
        var pauseDelays = new List<int>();

        InputService.TypeTextWithDispatcher(
            longParagraph,
            batch => dispatchedBatches.Add(batch),
            delayMs => pauseDelays.Add(delayMs));

        // Multiple safe batches (<= 64 chars each), inter-batch delay called between every pair of batches
        Assert.True(dispatchedBatches.Count > 10);
        Assert.Equal(dispatchedBatches.Count - 1, pauseDelays.Count);
        Assert.All(pauseDelays, d => Assert.Equal(InputService.InterBatchDelayMs, d));
        Assert.All(dispatchedBatches, b => Assert.InRange(b.Length, 1, InputService.DefaultTypeTextBatchChars));

        // Surrogate pair MUST NOT be split across batches!
        Assert.Equal(63, dispatchedBatches[0].Length);
        Assert.StartsWith(emoji, dispatchedBatches[1]);

        // Reassembling all batches matches the normalized original 100% intact (NO 256-char truncation!)
        var reassembled = string.Concat(dispatchedBatches);
        var expectedNormalized = longParagraph.Replace("\r\n", "\n");
        Assert.Equal(expectedNormalized, reassembled);

        // Safety cap at 16384 chars without splitting surrogate pair
        var huge = new string('x', InputService.MaxTypeTextLength - 1) + emoji + "TAIL";
        var cappedBatches = InputService.SplitTextIntoSafeBatches(huge);
        var cappedReassembled = string.Concat(cappedBatches);
        Assert.Equal(InputService.MaxTypeTextLength - 1, cappedReassembled.Length);
        Assert.False(char.IsHighSurrogate(cappedReassembled[^1]));
    }

    [Fact]
    public void NaraAssistantService_PinnedSessionContext_RetainsOnSameTab_InvalidatesOnSwitch_AndInjectsShortcutCheatSheet()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_pinned.dpapi"));
        var svc = new NaraAssistantService(store);

        var ytWin = new ForegroundWindowMeta(501, "chrome", "Helium", "Lo-fi Study Beats - YouTube");
        var tiktokWin = new ForegroundWindowMeta(502, "chrome", "Helium", "For You - TikTok");

        // 1. Pin initial YouTube tab + scanned elements
        svc.UpdatePinnedContext(ytWin, activeUrl: "https://www.youtube.com/watch?v=abc123", lastScanSummary: "Elements: Play, Mute, Like, Subscribe");
        var snap1 = svc.GetPinnedContextSnapshot();
        Assert.NotNull(snap1);
        Assert.Equal("Helium", snap1!.ActiveApp);
        Assert.Equal("Lo-fi Study Beats - YouTube", snap1.ActiveTitle);
        Assert.Equal("https://www.youtube.com/watch?v=abc123", snap1.ActiveUrl);
        Assert.Contains("Subscribe", snap1.LastScanSummary);

        // 2. Staying on the same window/tab keeps pinned URL & scan summary intact
        Assert.False(svc.SyncPinnedContextWindow(ytWin));
        var snap2 = svc.GetPinnedContextSnapshot();
        Assert.Equal("https://www.youtube.com/watch?v=abc123", snap2!.ActiveUrl);
        Assert.Contains("Subscribe", snap2.LastScanSummary);

        // 3. Built-in shortcut cheat-sheet + pinned context are both injected into system prompt
        var tracker = new NaraPinnedContextTracker();
        tracker.Update(ytWin.Hwnd, ytWin.AppName, ytWin.Title, snap2.ActiveUrl, snap2.LastScanSummary);
        var prompt = NaraAssistantService.BuildIntentSystemPrompt(isEnglish: false, pinnedContextBlock: tracker.FormatPinnedPromptBlock());
        Assert.Contains("YouTube:", prompt);
        Assert.Contains("Shift+N", prompt);
        Assert.Contains("TikTok:", prompt);
        Assert.Contains("Bilibili:", prompt);
        Assert.Contains("Ctrl+Shift+T", prompt);
        Assert.Contains("press_key", prompt);
        Assert.Contains("https://www.youtube.com/watch?v=abc123", prompt);
        Assert.Contains("Subscribe", prompt);

        // 4. Switching to a different tab/window automatically clears stale scan summary & URL
        Assert.True(svc.SyncPinnedContextWindow(tiktokWin));
        var snap3 = svc.GetPinnedContextSnapshot();
        Assert.NotNull(snap3);
        Assert.Equal("For You - TikTok", snap3!.ActiveTitle);
        Assert.Null(snap3.ActiveUrl);
        Assert.Null(snap3.LastScanSummary);
    }

    [Fact]
    public void PowerService_ClampsDelayAndStartsWithNoActiveTimer()
    {
        Assert.Equal(0, PowerService.ClampDelaySeconds(-50));
        Assert.Equal(86400, PowerService.ClampDelaySeconds(999999));
        Assert.Equal(300, PowerService.ClampDelaySeconds(300));

        var svc = new PowerService();
        var status = svc.GetStatus();
        Assert.False(status.HasActiveTimer);
        Assert.Equal(0, status.RemainingSeconds);
    }

    [Fact]
    public void AppDbStore_SeedsDefaultShortcutsAndSupportsCrud()
    {
        var dbPath = Path.Combine(_tempDir, "deck.db");
        var db = new AppDbStore(dbPath);

        var initial = db.ListShortcuts();
        Assert.True(initial.Count >= 6);

        var custom = new DeckShortcutRecord("custom_mute", "Mute Meet", "mic_off", "hotkey", "[\"CTRL\",\"D\"]", 99);
        db.UpsertShortcut(custom);

        var loaded = db.GetShortcut("custom_mute");
        Assert.NotNull(loaded);
        Assert.Equal("Mute Meet", loaded!.Label);

        Assert.True(db.DeleteShortcut("custom_mute"));
        Assert.Null(db.GetShortcut("custom_mute"));
    }

    [Fact]
    public void DeckModuleRouter_ParsesBothJsonAndPlusSeparatedHotkeys()
    {
        var fromPlus = DeckModuleRouter.ParseHotkeyPayload("ctrl + shift + m");
        Assert.Equal(new[] { "CTRL", "SHIFT", "M" }, fromPlus);

        var fromJson = DeckModuleRouter.ParseHotkeyPayload("[\"WIN\",\"D\"]");
        Assert.Equal(new[] { "WIN", "D" }, fromJson);
    }

    [Fact]
    public void AppLauncherService_EnforcesStrictWhitelistAndSafeHttpsSearchUrls()
    {
        // Whitelisted aliases resolve cleanly — Helium and Chrome are strictly distinct!
        Assert.Equal("helium", AppLauncherService.ResolveWhitelistedApp("helium")?.Id);
        Assert.Equal("helium", AppLauncherService.ResolveWhitelistedApp("Helium Browser")?.Id);
        Assert.Equal("chrome", AppLauncherService.ResolveWhitelistedApp("chrome")?.Id);
        Assert.Equal("chrome", AppLauncherService.ResolveWhitelistedApp("Google Chrome")?.Id);
        Assert.Equal("vscode", AppLauncherService.ResolveWhitelistedApp("vs code")?.Id);
        Assert.Equal("antigravity", AppLauncherService.ResolveWhitelistedApp("Antigravity")?.Id);
        Assert.Equal("discord", AppLauncherService.ResolveWhitelistedApp("Discord")?.Id);

        // Helium (imput\Helium\Application\chrome.exe) and Chrome (Google\Chrome\Application\chrome.exe) never collide
        var heliumApp = AppLauncherService.ResolveWhitelistedApp("helium")!;
        var chromeApp = AppLauncherService.ResolveWhitelistedApp("chrome")!;
        var heliumWin = new WindowItemInfo(1, 100, "New Tab - Helium", "chrome", false, false, false, null,
            @"C:\Users\lenovo\AppData\Local\imput\Helium\Application\chrome.exe");
        var chromeWin = new WindowItemInfo(2, 200, "New Tab - Google Chrome", "chrome", false, false, false, null,
            @"C:\Program Files\Google\Chrome\Application\chrome.exe");

        Assert.True(AppLauncherService.MatchesWindow(heliumApp, heliumWin));
        Assert.False(AppLauncherService.MatchesWindow(heliumApp, chromeWin));
        Assert.True(AppLauncherService.MatchesWindow(chromeApp, chromeWin));
        Assert.False(AppLauncherService.MatchesWindow(chromeApp, heliumWin));

        // Arbitrary shell commands are strictly rejected
        Assert.Null(AppLauncherService.ResolveWhitelistedApp("cmd.exe /c calc"));
        Assert.Null(AppLauncherService.ResolveWhitelistedApp("powershell -enc AAA"));

        // Safe URL-encoded Google & YouTube search URLs
        Assert.True(AppLauncherService.TryBuildSafeSearchUrl("google", "flutter & dotnet; calc", out var gUri, out var gEng));
        Assert.Equal("google", gEng);
        Assert.Equal("https", gUri!.Scheme);
        Assert.Equal("www.google.com", gUri.Host);
        Assert.Contains("flutter%20%26%20dotnet%3B%20calc", gUri.AbsoluteUri);

        Assert.True(AppLauncherService.TryBuildSafeSearchUrl("youtube", "lofi hip hop", out var yUri, out var yEng));
        Assert.Equal("youtube", yEng);
        Assert.Equal("www.youtube.com", yUri!.Host);
        Assert.Contains("search_query=lofi%20hip%20hop", yUri.AbsoluteUri);

        // Empty query rejected
        Assert.False(AppLauncherService.TryBuildSafeSearchUrl("google", "   ", out _, out _));
    }

    [Fact]
    public void DiscordIpcService_EncodesBinaryFrames_RanksFuzzyGuilds_AndEncryptsConfigWithDpapi()
    {
        // 1. Official 8-byte little-endian binary IPC framing
        var frame = DiscordIpcService.EncodeIpcFrame(1, "{\"cmd\":\"GET_GUILDS\"}");
        Assert.Equal(1, System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(frame.AsSpan(0, 4)));
        Assert.Equal(20, System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(frame.AsSpan(4, 4)));
        Assert.Equal(28, frame.Length);

        // 2. Fuzzy guild ranking
        var guilds = new[]
        {
            new DiscordGuildInfo("1", "Mabar Squad Gaming", null),
            new DiscordGuildInfo("2", "CoreDeck Dev Team", null),
            new DiscordGuildInfo("3", "Music Lounge", null),
        };
        var ranked = DiscordIpcService.FilterAndRankGuilds(guilds, "mabar");
        Assert.Single(ranked);
        Assert.Equal("1", ranked[0].Id);

        var subseq = DiscordIpcService.FilterAndRankGuilds(guilds, "msg");
        Assert.NotEmpty(subseq);
        Assert.Equal("1", subseq[0].Id);

        // 3. DPAPI encrypted storage persists & masks clientId without ever exposing secrets
        var tmpFile = Path.Combine(Path.GetTempPath(), $"coredeck_discord_test_{Guid.NewGuid():N}.dpapi");
        try
        {
            using (var svc = new DiscordIpcService(tmpFile))
            {
                var st = svc.SaveConfig("123456789012345678", "super_secret_value", "secret_access_token");
                Assert.True(st.Configured);
                Assert.True(st.HasAccessToken);
                Assert.Equal("1234...5678", st.ClientIdMasked);
            }

            // Raw file on disk must be DPAPI ciphertext (no plaintext secret!)
            var rawOnDisk = File.ReadAllText(tmpFile);
            Assert.DoesNotContain("super_secret_value", rawOnDisk);
            Assert.DoesNotContain("secret_access_token", rawOnDisk);

            using (var reloaded = new DiscordIpcService(tmpFile))
            {
                var st = reloaded.GetStatus();
                Assert.True(st.Configured);
                Assert.True(st.HasAccessToken);
                Assert.Equal("1234...5678", st.ClientIdMasked);
            }
        }
        finally
        {
            try { if (File.Exists(tmpFile)) File.Delete(tmpFile); } catch { }
        }
    }

    [Fact]
    public void NaraAssistantService_ValidatesKeys_StoresInDpapi_AndNeverExposesRawKey()
    {
        Assert.True(NaraAssistantService.IsValidGeminiApiKey("AQ.Ab8RN6SuperValidGeminiKeyValue7x9K"));
        Assert.True(NaraAssistantService.IsValidGeminiApiKey("AIzaSyD1234567890abcdefghij1234"));
        Assert.False(NaraAssistantService.IsValidGeminiApiKey("bad_key_1234567890123456"));
        Assert.False(NaraAssistantService.IsValidGeminiApiKey("AQ.short"));
        Assert.False(NaraAssistantService.IsValidGeminiApiKey("AQ.has spaces inside key 12345"));

        Assert.True(NaraAssistantService.IsValidGroqApiKey("gsk_ValidGroqSecretKey1234561a2b"));
        Assert.False(NaraAssistantService.IsValidGroqApiKey("sk-not-a-groq-key-1234567890"));

        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara.dpapi"));
        var svc = new NaraAssistantService(store);

        var initCfg = svc.GetPublicConfig();
        Assert.Equal("auto", initCfg.Provider);
        Assert.False(initCfg.GeminiConfigured);
        Assert.Null(initCfg.GeminiKeyHint);
        Assert.Equal("en-US-AvaMultilingualNeural", initCfg.TtsVoice);

        var rawGemini = "AQ.Ab8RN6SuperValidGeminiKeyValue7x9K";
        var rawGroq = "gsk_ValidGroqSecretKey1234561a2b";
        var (ok, cfg, err) = svc.UpdateConfig("gemini", rawGemini, rawGroq);
        Assert.True(ok);
        Assert.Null(err);
        Assert.Equal("gemini", cfg.Provider);
        Assert.True(cfg.GeminiConfigured);
        Assert.Equal("AQ...7x9K", cfg.GeminiKeyHint);
        Assert.True(cfg.GroqConfigured);
        Assert.Equal("gsk...1a2b", cfg.GroqKeyHint);

        // Public JSON must NEVER expose raw keys
        var pubJson = System.Text.Json.JsonSerializer.Serialize(cfg);
        Assert.DoesNotContain(rawGemini, pubJson, StringComparison.Ordinal);
        Assert.DoesNotContain(rawGroq, pubJson, StringComparison.Ordinal);

        // Null preserves existing keys; empty string clears specific key
        var (ok2, cfg2, _) = svc.UpdateConfig("auto", null, "");
        Assert.True(ok2);
        Assert.Equal("auto", cfg2.Provider);
        Assert.True(cfg2.GeminiConfigured);
        Assert.Equal("AQ...7x9K", cfg2.GeminiKeyHint);
        Assert.False(cfg2.GroqConfigured);
        Assert.Null(cfg2.GroqKeyHint);

        // Invalid key is rejected without wiping existing key
        var (badOk, cfg3, badErr) = svc.UpdateConfig(null, "not-valid-key", null);
        Assert.False(badOk);
        Assert.NotNull(badErr);
        Assert.True(cfg3.GeminiConfigured);

        // Log sanitizer scrubs all key patterns
        var scrubbed = NaraAssistantService.SanitizeLogText($"err {rawGemini} and {rawGroq} Bearer secret123");
        Assert.DoesNotContain("SuperValid", scrubbed);
        Assert.DoesNotContain("ValidGroq", scrubbed);
        Assert.DoesNotContain("secret123", scrubbed);
    }

    [Fact]
    public void NaraAssistantService_ParsesMultiStepActions_CloseTabVsCloseApp_Helium_AndSanitizesTts()
    {
        Assert.Equal("en-US-AvaMultilingualNeural", NaraAssistantService.ResolveVoiceForLocale("id_ID"));
        Assert.Equal("en-US-AvaMultilingualNeural", NaraAssistantService.ResolveVoiceForLocale("en_US"));

        // Multi-step: openApp(helium) -> webSearch(youtube, lofi) -> closeTab
        var multi = NaraAssistantService.ParseAiModelJson(
            """
            ```json
            {
              "intent": "openApp",
              "target": "Helium Browser",
              "reply": "Siap, aku buka Helium, cari lofi di YouTube, terus tutup tab.",
              "actions": [
                {"intent": "openApp", "target": "helium"},
                {"intent": "webSearch", "target": "youtube", "secondaryTarget": "lofi chill"},
                {"intent": "closeTab", "target": null}
              ]
            }
            ```
            """,
            "gemini:gemini-2.5-flash");

        Assert.True(multi.Ok);
        Assert.Equal("gemini", multi.Provider);
        Assert.Equal("gemini-2.5-flash", multi.Model);
        Assert.Equal("openApp", multi.Intent);
        Assert.Equal("helium", multi.Target);
        Assert.Equal(3, multi.Actions.Count);
        Assert.Equal("openApp", multi.Actions[0].Intent);
        Assert.Equal("helium", multi.Actions[0].Target);
        Assert.Equal("webSearch", multi.Actions[1].Intent);
        Assert.Equal("youtube", multi.Actions[1].Target);
        Assert.Equal("lofi chill", multi.Actions[1].SecondaryTarget);
        Assert.Equal("closeTab", multi.Actions[2].Intent);
        Assert.Null(multi.Actions[2].Target);

        // closeTab is strictly distinct from closeApp
        var closeTab = NaraAssistantService.ParseAiModelJson("{\"intent\":\"closeTab\",\"reply\":\"Tab ditutup.\"}");
        Assert.True(closeTab.Ok);
        Assert.Equal("closeTab", closeTab.Intent);
        Assert.Single(closeTab.Actions);
        Assert.Equal("closeTab", closeTab.Actions[0].Intent);

        var closeApp = NaraAssistantService.ParseAiModelJson("{\"intent\":\"closeApp\",\"target\":\"chrome\"}");
        Assert.True(closeApp.Ok);
        Assert.Equal("closeApp", closeApp.Intent);
        Assert.Equal("chrome", closeApp.Target);

        // Non-whitelisted app from LLM must be rejected safely
        var unsafeApp = NaraAssistantService.ParseAiModelJson("{\"intent\":\"openApp\",\"target\":\"powershell.exe\"}");
        Assert.False(unsafeApp.Ok);
        Assert.Equal("unknown", unsafeApp.Intent);
        Assert.Empty(unsafeApp.Actions);

        // Conversational reply + screenshotAll
        var replyRes = NaraAssistantService.ParseAiModelJson("{\"intent\":\"reply\",\"reply\":\"Halo, Nara siap membantu.\"}");
        Assert.True(replyRes.Ok);
        Assert.Equal("reply", replyRes.Intent);
        Assert.Equal("Halo, Nara siap membantu.", replyRes.Reply);

        var ssAllRes = NaraAssistantService.ParseAiModelJson("{\"intent\":\"screenshotAll\"}");
        Assert.True(ssAllRes.Ok);
        Assert.Equal("screenshotAll", ssAllRes.Intent);

        // TTS sanitization strips emojis, markdown, bullets, and extra spaces
        var cleanTts = NaraAssistantService.SanitizeTextForTts("  **Siap!**   Buka `Helium` 🚀✨  \n-  dan tutup tab ✓  ");
        Assert.Equal("Siap! Buka Helium - dan tutup tab", cleanTts);
    }

    [Fact]
    public async Task NaraAssistantService_RoutesGeminiHeaderFallbackAndGroqCleanly()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_http.dpapi"));
        var geminiKey = "AQ.Ab8RN6MockTestGeminiKeyValue7x9K";
        var groqKey = "gsk_MockTestGroqSecretKey123451a2b";

        var seenRequests = new List<(string Url, string? GoogleHeader, string? AuthHeader)>();
        var handler = new StubHttpMessageHandler(req =>
        {
            var url = req.RequestUri!.ToString();
            req.Headers.TryGetValues("x-goog-api-key", out var gVals);
            req.Headers.TryGetValues("Authorization", out var aVals);
            seenRequests.Add((url, gVals?.FirstOrDefault(), aVals?.FirstOrDefault()));

            // Simulate 404 on gemini-3.8-flash -> automatic fallback to gemini-3.5-flash-lite
            if (url.Contains("gemini-3.8-flash"))
            {
                return new HttpResponseMessage(HttpStatusCode.NotFound)
                {
                    Content = new StringContent("{\"error\":{\"message\":\"model not found\"}}", Encoding.UTF8, "application/json")
                };
            }

            if (url.Contains("gemini-3.5-flash-lite"))
            {
                var body = """
                {"candidates":[{"content":{"parts":[{"text":"{\"intent\":\"closeTab\",\"reply\":\"Siap, tab ditutup.\",\"actions\":[{\"intent\":\"closeTab\"}]}"}]}}]}
                """;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(body, Encoding.UTF8, "application/json")
                };
            }

            if (url.Contains("api.groq.com"))
            {
                var body = """
                {"choices":[{"message":{"content":"{\"intent\":\"openApp\",\"target\":\"helium\",\"reply\":\"Membuka Helium.\"}"}}]}
                """;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(body, Encoding.UTF8, "application/json")
                };
            }

            return new HttpResponseMessage(HttpStatusCode.BadRequest);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        svc.UpdateConfig("auto", geminiKey, groqKey);

        // 1. Gemini primary -> 404 fallback to gemini-3.5-flash-lite, key passed via x-goog-api-key header (NEVER URL)
        svc.UpdateConfig("gemini", null, null);
        var res1 = await svc.ResolveIntentAsync("tutup tab ini", "id_ID", new[]
        {
            new NaraHistoryTurn("user", "buka helium"),
            new NaraHistoryTurn("assistant", "Siap, Helium dibuka.")
        });
        Assert.True(res1.Ok);
        Assert.Equal("gemini", res1.Provider);
        Assert.Equal("gemini-3.5-flash-lite", res1.Model);
        Assert.Equal("closeTab", res1.Intent);
        Assert.Equal(2, seenRequests.Count);
        Assert.DoesNotContain(geminiKey, seenRequests[0].Url);
        Assert.Equal(geminiKey, seenRequests[0].GoogleHeader);
        Assert.Equal(geminiKey, seenRequests[1].GoogleHeader);

        // 2. Explicit Groq preference routes to Groq (openai/gpt-oss-120b) with Bearer header
        seenRequests.Clear();
        svc.UpdateConfig("groq", null, null);
        var res2 = await svc.ResolveIntentAsync("buka helium", "id_ID");
        Assert.True(res2.Ok);
        Assert.Equal("groq", res2.Provider);
        Assert.Equal(NaraAssistantService.GroqDefaultModel, res2.Model);
        Assert.Equal("openApp", res2.Intent);
        Assert.Equal("helium", res2.Target);
        Assert.Single(seenRequests);
        Assert.Equal($"Bearer {groqKey}", seenRequests[0].AuthHeader);
    }

    [Fact]
    public void NaraAssistantService_ParsesClickOnScreenAndVisionCoordinates_AndYoutubeHomepage()
    {
        // clickOnScreen intent parsing
        var clickIntent = NaraAssistantService.ParseAiModelJson(
            "{\"intent\":\"clickOnScreen\",\"target\":\"second video thumbnail\",\"numberValue\":0,\"reply\":\"Mengklik video kedua.\",\"actions\":[{\"intent\":\"clickOnScreen\",\"target\":\"second video thumbnail\",\"numberValue\":0}]}");
        Assert.True(clickIntent.Ok);
        Assert.Equal("clickOnScreen", clickIntent.Intent);
        Assert.Equal("second video thumbnail", clickIntent.Target);
        Assert.Single(clickIntent.Actions);

        // Vision coordinate parsing ([0..1] and [0..1000] fallback + not found)
        var v1 = NaraAssistantService.ParseVisionClickJson("{\"found\":true,\"x\":0.42,\"y\":0.63,\"label\":\"Second Video\"}");
        Assert.True(v1.Ok);
        Assert.True(v1.Found);
        Assert.InRange(v1.X, 0.419, 0.421);
        Assert.InRange(v1.Y, 0.629, 0.631);
        Assert.Equal("Second Video", v1.Label);

        var v1000 = NaraAssistantService.ParseVisionClickJson("{\"found\":true,\"x\":500,\"y\":250,\"label\":\"Subscribe\"}");
        Assert.True(v1000.Ok);
        Assert.InRange(v1000.X, 0.499, 0.501);
        Assert.InRange(v1000.Y, 0.249, 0.251);

        var vMiss = NaraAssistantService.ParseVisionClickJson("{\"found\":false,\"x\":0,\"y\":0,\"reason\":\"Not visible\"}");
        Assert.False(vMiss.Ok);
        Assert.False(vMiss.Found);

        // Empty YouTube query builds YouTube homepage cleanly
        Assert.True(AppLauncherService.TryBuildSafeSearchUrl("youtube", "", out var ytHome, out var ytEng));
        Assert.Equal("youtube", ytEng);
        Assert.Equal("https://www.youtube.com/", ytHome!.AbsoluteUri);
    }

    [Fact]
    public void NaraAssistantService_UniversalScanCache_MatchesAliasesAndInvalidatesOnWindowOrScroll()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_scan_cache.dpapi"));
        var svc = new NaraAssistantService(store);

        var parsedEls = NaraAssistantService.ParseScanElementsJson(
            """
            {
              "elements": [
                {"name": "Like", "aliases": ["heart", "love", "suka"], "x": 0.92, "y": 0.54},
                {"name": "Comment", "aliases": ["komentar", "balas"], "x": 0.92, "y": 0.64},
                {"name": "Next Video Arrow", "aliases": ["down arrow", "panah bawah"], "x": 0.95, "y": 0.78}
              ]
            }
            """);
        Assert.Equal(3, parsedEls.Count);

        var winA = new ForegroundWindowMeta(1001, "chrome", "Helium", "Video Feed - Helium");
        var winB = new ForegroundWindowMeta(2002, "code", "VS Code", "Program.cs - VS Code");

        svc.SetScanCacheForTest(new NaraScreenScanCache(
            winA.Hwnd, winA.ProcessName, winA.AppName, winA.Title, 0, DateTimeOffset.UtcNow, parsedEls));

        // Cache hit via Indonesian alias -> 0 Gemini calls!
        var hit = svc.TryMatchCachedScanElement("klik tombol suka", 0, winA);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok && hit.Found && hit.FromCache);
        Assert.Equal("Like", hit.Label);
        Assert.InRange(hit.X, 0.919, 0.921);

        // Small scroll does NOT clear cache yet
        svc.NotifyScrollActivity(120);
        Assert.NotNull(svc.GetScanCacheSnapshot());

        // Large scroll invalidates cache automatically
        svc.NotifyScrollActivity(400);
        Assert.Null(svc.GetScanCacheSnapshot());

        // Re-populate cache, then switch foreground window -> invalidates automatically
        svc.SetScanCacheForTest(new NaraScreenScanCache(
            winA.Hwnd, winA.ProcessName, winA.AppName, winA.Title, 0, DateTimeOffset.UtcNow, parsedEls));
        var afterSwitch = svc.TryMatchCachedScanElement("like", 0, winB);
        Assert.Null(afterSwitch);
        Assert.Null(svc.GetScanCacheSnapshot());

        // Persistent scroll sensitivity in SQLite app_prefs
        var db = new AppDbStore(Path.Combine(_tempDir, "scroll_prefs.db"));
        Assert.Null(db.GetPref(DeckModuleRouter.ScrollStepPrefKey));
        db.SetPref(DeckModuleRouter.ScrollStepPrefKey, "600");
        Assert.Equal("600", db.GetPref(DeckModuleRouter.ScrollStepPrefKey));
    }

    [Fact]
    public async Task NaraAssistantService_OpenRouterConfigRoutingAndUsageTracking_WorkWithGroqAndGemini()
    {
        Assert.True(NaraAssistantService.IsValidOpenRouterApiKey("sk-or-v1-1234567890abcdef1234567890"));
        Assert.False(NaraAssistantService.IsValidOpenRouterApiKey("bad-or-key-1234567890"));
        Assert.Equal("openrouter", NaraAssistantService.NormalizeProvider("OpenRouter"));

        // Rate limit duration parser handles Groq header formats
        Assert.Equal(180, NaraAssistantService.ParseRateLimitDurationSeconds("2m59.56s"));
        Assert.Equal(3723, NaraAssistantService.ParseRateLimitDurationSeconds("1h2m3s"));
        Assert.Equal(45, NaraAssistantService.ParseRateLimitDurationSeconds("45s"));
        Assert.Equal(1, NaraAssistantService.ParseRateLimitDurationSeconds("500ms"));

        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v161_usage.dpapi"));
        var geminiKey = "AQ.Ab8RN6MockTestGeminiKeyValue7x9K";
        var openRouterKey = "sk-or-v1-MockOpenRouterKeySecret987654";
        var groqKey = "gsk_MockTestGroqSecretKey123451a2b";

        var authKeyHits = 0;
        var handler = new StubHttpMessageHandler(req =>
        {
            var url = req.RequestUri!.ToString();

            if (url.Contains("openrouter.ai/api/v1/auth/key"))
            {
                authKeyHits++;
                var body = """{"data":{"usage":0.25,"limit":1.0,"limit_remaining":0.75,"is_free_tier":false}}""";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(body, Encoding.UTF8, "application/json")
                };
            }

            if (url.Contains("openrouter.ai/api/v1/chat/completions"))
            {
                var reqBody = req.Content?.ReadAsStringAsync().GetAwaiter().GetResult() ?? "";
                if (reqBody.Contains(NaraAssistantService.OpenRouterPrimaryModel))
                {
                    return new HttpResponseMessage(HttpStatusCode.TooManyRequests)
                    {
                        Content = new StringContent("{\"error\":\"rate_limited\"}", Encoding.UTF8, "application/json")
                    };
                }
                var body = """
                {
                  "choices":[{"message":{"content":"{\"intent\":\"reply\",\"reply\":\"Halo dari OpenRouter.\"}"}}],
                  "usage":{"prompt_tokens":40,"completion_tokens":20,"total_tokens":60}
                }
                """;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(body, Encoding.UTF8, "application/json")
                };
            }

            if (url.Contains("api.groq.com"))
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"choices":[{"message":{"content":"{\"intent\":\"reply\",\"reply\":\"Halo dari Groq.\"}"}}],"usage":{"total_tokens":150}}""",
                        Encoding.UTF8,
                        "application/json")
                };
                resp.Headers.Add("x-ratelimit-limit-requests", "100");
                resp.Headers.Add("x-ratelimit-remaining-requests", "75");
                resp.Headers.Add("x-ratelimit-reset-requests", "2m30s");
                resp.Headers.Add("x-ratelimit-limit-tokens", "6000");
                resp.Headers.Add("x-ratelimit-remaining-tokens", "5400");
                resp.Headers.Add("x-ratelimit-reset-tokens", "45s");
                return resp;
            }

            return new HttpResponseMessage(HttpStatusCode.BadRequest);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        var (ok, cfg, err) = svc.UpdateConfig("openrouter", geminiKey, groqKey, openRouterKey);
        Assert.True(ok);
        Assert.Null(err);
        Assert.True(cfg.OpenRouterConfigured);
        Assert.NotNull(cfg.OpenRouterKeyHint);
        Assert.DoesNotContain(openRouterKey, System.Text.Json.JsonSerializer.Serialize(cfg), StringComparison.Ordinal);

        // Log sanitizer scrubs sk-or- keys too
        var scrubbed = NaraAssistantService.SanitizeLogText($"leak {openRouterKey}");
        Assert.DoesNotContain("MockOpenRouterKeySecret", scrubbed);

        // OpenRouter primary 429 falls back to secondary :free model cleanly
        var orRes = await svc.ResolveIntentAsync("halo", "id_ID");
        Assert.True(orRes.Ok);
        Assert.Equal("openrouter", orRes.Provider);
        Assert.Equal(NaraAssistantService.OpenRouterFallbackModel, orRes.Model);

        // Groq call captures x-ratelimit-* headers
        svc.UpdateConfig("groq", null, null, null);
        var groqRes = await svc.ResolveIntentAsync("halo", "id_ID");
        Assert.True(groqRes.Ok);

        // Simulate Gemini Live usageMetadata recording
        svc.RecordGeminiUsage(120, 80, 200, countRequest: true);

        // Usage snapshot returns all 3 providers with percentages & reset countdowns
        var usage1 = await svc.GetUsageSnapshotAsync();
        Assert.True(usage1.Ok);
        Assert.Equal(3, usage1.Providers.Count);

        var gem = usage1.Providers.Single(p => p.Provider == "gemini");
        Assert.True(gem.Configured);
        Assert.Equal(200, gem.TokensUsed);
        Assert.Equal(1, gem.RequestsUsed);
        Assert.NotNull(gem.UsedPercent);
        Assert.NotNull(gem.ResetAtUtc);
        Assert.True(gem.ResetInSeconds >= 0);

        var orU = usage1.Providers.Single(p => p.Provider == "openrouter");
        Assert.True(orU.Configured);
        Assert.Equal(25.0, orU.UsedPercent);
        Assert.Equal(60, orU.TokensUsed);
        Assert.Equal(1, orU.RequestsUsed);
        Assert.Equal(1, authKeyHits);

        // Second call within 25s uses cached OpenRouter /auth/key response
        var usage2 = await svc.GetUsageSnapshotAsync();
        Assert.Equal(1, authKeyHits);

        var grq = usage1.Providers.Single(p => p.Provider == "groq");
        Assert.True(grq.Configured);
        Assert.Equal(25.0, grq.UsedPercent);
        Assert.Equal(150, grq.TokensUsed);
        Assert.Equal(1, grq.RequestsUsed);
        Assert.NotNull(grq.ResetInSeconds);
        Assert.True(grq.ResetInSeconds > 0);
    }

    [Fact]
    public void NaraAssistantService_ScanScreenParser_HandlesExactNaraAiLogMixedScaleCoordinates()
    {
        // Exact JSON snippet observed in nara_ai.log that previously caused count=0!
        const string exactLogJson = """
        {
          "elements": [
            {
              "name": "Back",
              "aliases": ["kembali", "previous"],
              "x": 0.011,
              "y": 14.0
            },
            {
              "name": "Forward",
              "aliases": ["maju", "next"],
              "x": 0.026,
              "y": 14.0
            },
            {
              "name": "Reload",
              "aliases": ["muat ulang", "refresh"],
              "x": 0.042,
              "y": 14.0
            }
          ]
        }
        """;

        var elements = NaraAssistantService.ParseScanElementsJson(exactLogJson, imageWidth: 1920, imageHeight: 1080);
        Assert.Equal(3, elements.Count);
        Assert.Equal("Back", elements[0].Name);
        Assert.InRange(elements[0].X, 0.01, 0.02);
        Assert.InRange(elements[0].Y, 0.01, 0.05);
        Assert.Equal("Forward", elements[1].Name);
        Assert.InRange(elements[1].X, 0.02, 0.03);
        Assert.Equal("Reload", elements[2].Name);
        Assert.InRange(elements[2].X, 0.04, 0.05);

        // Also test percentage scale (0..100), pixel scale (>1000), and clamp [0.01, 0.99]
        const string mixedVariants = """
        {
          "elements": [
            {"name": "PctCenter", "aliases": [], "x": 50, "y": 25},
            {"name": "PixelBtn", "aliases": [], "x": 1440, "y": 540},
            {"name": "EdgeClamp", "aliases": [], "x": 0.0, "y": 1.0},
            {"name": "NegativeInvalid", "aliases": [], "x": -50, "y": 0.5}
          ]
        }
        """;
        var parsed = NaraAssistantService.ParseScanElementsJson(mixedVariants, 1920, 1080);
        Assert.Equal(3, parsed.Count);
        Assert.InRange(parsed[0].X, 0.49, 0.51);
        Assert.InRange(parsed[0].Y, 0.24, 0.26);
        Assert.InRange(parsed[1].X, 0.74, 0.76);
        Assert.InRange(parsed[1].Y, 0.49, 0.51);
        Assert.Equal(0.01, parsed[2].X);
        Assert.Equal(0.99, parsed[2].Y);
    }

    [Fact]
    public async Task NaraAssistantService_SmartHybridRouting_GroqFallback_ThinkStrip_ExplainGuard_AndTestProvider()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v170_hybrid.dpapi"));
        var geminiKey = "AQ.Ab8RN6MockTestGeminiKeyValue7x9K";
        var openRouterKey = "sk-or-v1-MockOpenRouterKeySecret987654";
        var groqKey = "gsk_MockTestGroqSecretKey123451a2b";

        // Retired llama-3.3-70b-versatile auto-migrates to openai/gpt-oss-120b
        Assert.Equal("openai/gpt-oss-120b", NaraAssistantService.NormalizeGroqModel("llama-3.3-70b-versatile"));
        Assert.Equal("qwen/qwen3-32b", NaraAssistantService.NormalizeGroqModel("qwen/qwen3-32b"));

        // Strip <think>...</think> blocks cleanly
        Assert.Equal("{\"intent\":\"reply\",\"reply\":\"Hello\"}",
            NaraAssistantService.StripThinkingTags("<think>analyzing user prompt</think>\n{\"intent\":\"reply\",\"reply\":\"Hello\"}"));

        // Hard self-check blocks false success claims when ok == false
        var truthful = NaraAssistantService.EnforceTruthfulFailureReply(false, "Done! Saved to memory.", isEn: true);
        Assert.DoesNotContain("Saved", truthful!, StringComparison.OrdinalIgnoreCase);

        int openRouterExplainCalls = 0;
        var seenModels = new List<string>();
        var handler = new StubHttpMessageHandler(req =>
        {
            var url = req.RequestUri!.ToString();
            var reqBody = req.Content?.ReadAsStringAsync().GetAwaiter().GetResult() ?? "";

            if (url.Contains("api.groq.com"))
            {
                using var doc = System.Text.Json.JsonDocument.Parse(reqBody);
                var m = doc.RootElement.GetProperty("model").GetString()!;
                seenModels.Add($"groq:{m}");

                // Simulate primary Groq model 404 -> auto-fallback to qwen/qwen3-32b returning <think> block!
                if (m == "openai/gpt-oss-120b" && reqBody.Contains("set volume"))
                {
                    return new HttpResponseMessage(HttpStatusCode.NotFound)
                    {
                        Content = new StringContent("{\"error\":{\"message\":\"model temporarily unavailable\"}}", Encoding.UTF8, "application/json")
                    };
                }
                var replyContent = reqBody.Contains("Reply OK.")
                    ? "OK"
                    : "<think>User wants volume 40</think>{\"intent\":\"setVolume\",\"numberValue\":40,\"reply\":\"Volume set to 40%.\"}";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        System.Text.Json.JsonSerializer.Serialize(new
                        {
                            choices = new[] { new { message = new { content = replyContent } } },
                            usage = new { total_tokens = 25 }
                        }),
                        Encoding.UTF8,
                        "application/json")
                };
            }

            if (url.Contains("openrouter.ai/api/v1/chat/completions"))
            {
                using var doc = System.Text.Json.JsonDocument.Parse(reqBody);
                var m = doc.RootElement.GetProperty("model").GetString()!;
                seenModels.Add($"openrouter:{m}");
                if (reqBody.Contains("Reply OK."))
                {
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("{\"model\":\"openrouter/free\",\"choices\":[{\"message\":{\"content\":\"OK\"}}],\"usage\":{\"total_tokens\":10}}", Encoding.UTF8, "application/json")
                    };
                }

                // Bug #1 test: first call mistakenly emits bogus webSearch ("indonesia - wikipedia"),
                // adaptive guard MUST reject it and retry -> second call returns direct reply!
                openRouterExplainCalls++;
                var content = openRouterExplainCalls == 1
                    ? "{\"intent\":\"webSearch\",\"target\":\"google\",\"secondaryTarget\":\"indonesia - wikipedia\",\"reply\":\"Searching Wikipedia.\"}"
                    : "{\"intent\":\"reply\",\"reply\":\"Indonesia is an archipelago nation in Southeast Asia.\",\"actions\":[]}";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        System.Text.Json.JsonSerializer.Serialize(new
                        {
                            model = "openrouter/free",
                            choices = new[] { new { message = new { content } } },
                            usage = new { total_tokens = 45 }
                        }),
                        Encoding.UTF8,
                        "application/json")
                };
            }

            if (url.Contains("generativelanguage.googleapis.com"))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"OK\"}]}}]}", Encoding.UTF8, "application/json")
                };
            }

            return new HttpResponseMessage(HttpStatusCode.BadRequest);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        var (ok, cfg, err) = svc.UpdateConfig(
            provider: "auto",
            geminiApiKey: geminiKey,
            groqApiKey: groqKey,
            openRouterApiKey: openRouterKey,
            routingMode: "smart_hybrid",
            autoFallback: true);
        Assert.True(ok, err);
        Assert.Equal("smart_hybrid", cfg.RoutingMode);
        Assert.True(cfg.AutoFallback);
        Assert.True(cfg.HasGeminiKey && cfg.HasGroqKey && cfg.HasOpenRouterKey);
        Assert.Equal("openai/gpt-oss-120b", cfg.GroqModel);
        Assert.Equal("openrouter/free", cfg.OpenRouterModel);
        Assert.NotNull(cfg.AvailableModels);
        Assert.Contains("openai/gpt-oss-120b", cfg.AvailableModels!.Groq);
        Assert.Contains("qwen/qwen3-32b", cfg.AvailableModels.Groq);
        Assert.DoesNotContain("llama-3.3-70b-versatile", cfg.AvailableModels.Groq);

        // 1. Simple command in smart_hybrid -> Groq 1-shot fast path (falls back 120b -> qwen3-32b & strips <think>)
        var volRes = await svc.ResolveIntentAsync("set volume to 40", "en_US");
        Assert.True(volRes.Ok);
        Assert.Equal("groq", volRes.Provider);
        Assert.Equal("qwen/qwen3-32b", volRes.Model);
        Assert.Equal("setVolume", volRes.Intent);
        Assert.Equal(40, volRes.NumberValue);

        // 2. Explain request in smart_hybrid -> OpenRouter, Bug #1 blocks bogus webSearch and retries -> direct reply!
        var explainRes = await svc.ResolveIntentAsync(
            "explain it in English",
            "id_ID",
            new[]
            {
                new NaraHistoryTurn("user", "Apa itu Indonesia?"),
                new NaraHistoryTurn("assistant", "Indonesia adalah negara kepulauan di Asia Tenggara.")
            });
        Assert.True(explainRes.Ok);
        Assert.Equal("openrouter", explainRes.Provider);
        Assert.Equal("openrouter/free", explainRes.Model);
        Assert.Equal("reply", explainRes.Intent);
        Assert.Empty(explainRes.Actions);
        Assert.Equal(2, openRouterExplainCalls);

        // 3. TestProviderAsync verifies live connectivity & returns latencyMs for all 3 providers
        var tGem = await svc.TestProviderAsync("gemini");
        Assert.True(tGem.Ok);
        Assert.Equal("gemini", tGem.Provider);
        Assert.True(tGem.LatencyMs >= 0);

        var tGroq = await svc.TestProviderAsync("groq");
        Assert.True(tGroq.Ok);
        Assert.Equal("groq", tGroq.Provider);
        Assert.Equal("openai/gpt-oss-120b", tGroq.Model);

        var tOr = await svc.TestProviderAsync("openrouter");
        Assert.True(tOr.Ok);
        Assert.Equal("openrouter", tOr.Provider);
        Assert.Equal("openrouter/free", tOr.Model);

        var tBad = await svc.TestProviderAsync("groq", "invalid-key");
        Assert.False(tBad.Ok);
    }

    [Fact]
    public void AppLauncherService_RelaxedDiscovery_AllowsSafeInstalledApps_AndStrictlyBlocksDangerousShellTools()
    {
        // Strict security denylist blocks ALL destructive/dangerous shell tools & injection patterns
        var dangerousInputs = new[]
        {
            "cmd", "cmd.exe", "powershell", "powershell.exe", "pwsh", "pwsh.exe",
            "regedit", "diskpart", "format", "bcdedit", "wscript", "cscript",
            "mshta", "rundll32", "schtasks",
            "notepad & calc", "refryt; powershell", "app | cmd", "app > out.txt",
            "evil.bat", "script.ps1", "C:\\Windows\\System32\\cmd.exe"
        };
        foreach (var bad in dangerousInputs)
        {
            Assert.True(AppLauncherService.IsBlockedDangerousApp(bad), $"Expected '{bad}' to be blocked");
        }

        // Safe apps pass denylist
        Assert.False(AppLauncherService.IsBlockedDangerousApp("Refryt"));
        Assert.False(AppLauncherService.IsBlockedDangerousApp("Notion"));
        Assert.False(AppLauncherService.IsBlockedDangerousApp("Helium Browser"));

        // Fuzzy discovery matches installed apps like Refryt (exact, case-insensitive, minor typo)
        var mockInstalled = new[]
        {
            new DiscoveredAppInfo("refryt", "Refryt", @"C:\Users\lenovo\AppData\Local\Programs\Refryt\Refryt.exe", "local_programs"),
            new DiscoveredAppInfo("blender", "Blender 4.2", @"C:\Program Files\Blender Foundation\Blender.exe", "start_menu"),
            new DiscoveredAppInfo("powershell", "powershell", @"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe", "path")
        };

        var exact = AppLauncherService.FindBestDiscoveredApp("Refryt", mockInstalled);
        Assert.NotNull(exact);
        Assert.Equal("Refryt", exact!.DisplayName);

        var fuzzy = AppLauncherService.FindBestDiscoveredApp("refrit", mockInstalled);
        Assert.NotNull(fuzzy);
        Assert.Equal("Refryt", fuzzy!.DisplayName);

        var prefix = AppLauncherService.FindBestDiscoveredApp("blender", mockInstalled);
        Assert.NotNull(prefix);
        Assert.Equal("Blender 4.2", prefix!.DisplayName);

        // Even if powershell appeared in a candidate list, it is strictly rejected
        Assert.Null(AppLauncherService.FindBestDiscoveredApp("powershell", mockInstalled));

        // Relaxed LLM parser allows safe apps like Refryt while rejecting dangerous tools
        var refrytIntent = NaraAssistantService.ParseAiModelJson("{\"intent\":\"openApp\",\"target\":\"Refryt\"}");
        Assert.True(refrytIntent.Ok);
        Assert.Equal("openApp", refrytIntent.Intent);
        Assert.Equal("Refryt", refrytIntent.Target);

        var regeditIntent = NaraAssistantService.ParseAiModelJson("{\"intent\":\"openApp\",\"target\":\"regedit\"}");
        Assert.False(regeditIntent.Ok);
    }

    [Fact]
    public async Task NaraAssistantService_GroqWhisperStt_WrapsPcmToWav_AndRejectsNonLatinScripts()
    {
        // 1. PCM16 -> valid 44-byte RIFF/WAVE header wrapping
        var pcm = new byte[3200]; // 100ms of 16kHz 16-bit mono
        var wav = NaraAssistantService.WrapPcm16ToWav(pcm, sampleRate: 16000, channels: 1, bitsPerSample: 16);
        Assert.Equal(44 + pcm.Length, wav.Length);
        Assert.Equal("RIFF", Encoding.ASCII.GetString(wav, 0, 4));
        Assert.Equal("WAVE", Encoding.ASCII.GetString(wav, 8, 4));
        Assert.Equal("fmt ", Encoding.ASCII.GetString(wav, 12, 4));
        Assert.Equal("data", Encoding.ASCII.GetString(wav, 36, 4));
        Assert.Equal(pcm.Length, BitConverter.ToInt32(wav, 40));
        // Already-WAV input passes through without double-wrapping
        Assert.Equal(wav.Length, NaraAssistantService.WrapPcm16ToWav(wav).Length);

        // 2. Strict non-Latin script filter
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("प्रसाद"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("buka प्रसाद sekarang"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("你好世界"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("مرحبا"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("привет"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("สวัสดี"));
        Assert.True(NaraAssistantService.ContainsDisallowedNonLatinScript("안녕하세요"));
        Assert.False(NaraAssistantService.ContainsDisallowedNonLatinScript("Buka Chrome dan kecilin volume 30%."));
        Assert.False(NaraAssistantService.ContainsDisallowedNonLatinScript("Open Spotify, play lofi!"));

        // 3. Groq Whisper HTTP integration (clean Indonesian + rejected Devanagari)
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v180_stt.dpapi"));
        var groqKey = "gsk_MockTestGroqSecretKey123451a2b";
        int callNum = 0;
        string? capturedUrl = null;
        string? capturedBody = null;

        var handler = new StubHttpMessageHandler(req =>
        {
            callNum++;
            capturedUrl = req.RequestUri!.ToString();
            capturedBody = req.Content?.ReadAsStringAsync().GetAwaiter().GetResult();
            var json = callNum == 1
                ? """{"text":"buka chrome sekarang","language":"id"}"""
                : """{"text":"प्रसाद","language":"hi"}""";
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(json, Encoding.UTF8, "application/json")
            };
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        svc.UpdateConfig("auto", null, groqKey);

        var okRes = await svc.TranscribeAudioGroqWhisperAsync(pcm, "audio/pcm", "id_ID");
        Assert.True(okRes.Ok);
        Assert.Equal("buka chrome sekarang", okRes.Text);
        Assert.Equal("groq", okRes.Provider);
        Assert.Equal("whisper-large-v3-turbo", okRes.Model);
        Assert.False(okRes.RejectedNonLatin);
        Assert.Contains("api.groq.com/openai/v1/audio/transcriptions", capturedUrl!);
        Assert.Contains("whisper-large-v3-turbo", capturedBody!);

        var badRes = await svc.TranscribeAudioGroqWhisperAsync(pcm, "audio/pcm", "id_ID");
        Assert.False(badRes.Ok);
        Assert.True(badRes.RejectedNonLatin);
        Assert.Equal(string.Empty, badRes.Text);
    }

    [Fact]
    public void NaraLiveProxyService_PreservesStreamingSpaces_SilencePadding_AndLowBargeInSensitivity()
    {
        // 1. Streaming transcript delta NEVER trims leading/trailing spaces
        var d1 = NaraLiveProxyService.SanitizeStreamingTranscriptDelta("Sekarang", out var r1);
        var d2 = NaraLiveProxyService.SanitizeStreamingTranscriptDelta(" sudah", out var r2);
        var d3 = NaraLiveProxyService.SanitizeStreamingTranscriptDelta(" terbuka.", out var r3);
        Assert.False(r1 || r2 || r3);
        Assert.Equal("Sekarang sudah terbuka.", d1 + d2 + d3);

        // Strips <think> and [Active: ...] without collapsing spaces
        var withThink = NaraLiveProxyService.SanitizeStreamingTranscriptDelta("<think>ok</think> Udah diminimize.", out var r4);
        Assert.False(r4);
        Assert.Equal(" Udah diminimize.", withThink);

        var withHidden = NaraLiveProxyService.SanitizeStreamingTranscriptDelta("[Active: app=Chrome | title=YouTube] Done, minimized.", out var r5);
        Assert.False(r5);
        Assert.Equal("Done, minimized.", withHidden);

        // Rejects non-Latin in streaming transcript deltas
        var hindi = NaraLiveProxyService.SanitizeStreamingTranscriptDelta("प्रसाद", out var rHindi);
        Assert.True(rHindi);
        Assert.Equal(string.Empty, hindi);

        // 2. Silence padding ~480ms (15,360 bytes at 16kHz 16-bit mono)
        var frames = NaraLiveProxyService.BuildSilencePaddingFrames();
        Assert.True(frames.Count >= 4);
        Assert.Equal(15360, frames.Sum(f => f.Length));
        Assert.All(frames, frame => Assert.All(frame, b => Assert.Equal((byte)0, b)));

        // 3. Low barge-in sensitivity when manualVad is false
        var setupJson = NaraLiveProxyService.BuildSetupPayload(
            NaraAssistantService.GeminiLivePrimaryModel,
            isEn: false,
            manualVad: false);
        Assert.Contains("START_SENSITIVITY_LOW", setupJson);
        Assert.Contains("END_SENSITIVITY_LOW", setupJson);
        Assert.Contains("\"prefixPaddingMs\":240", setupJson);
        Assert.Contains("\"silenceDurationMs\":750", setupJson);
    }

    [Fact]
    public async Task NaraAssistantService_GeminiPrimary503CircuitBreaker_SkipsDirectlyToLiteIn0ms()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v180_circuit.dpapi"));
        var geminiKey = "AQ.Ab8RN6MockTestGeminiKeyValue7x9K";
        int primaryHits = 0;
        int liteHits = 0;

        var handler = new StubHttpMessageHandler(req =>
        {
            var url = req.RequestUri!.ToString();
            if (url.Contains(NaraAssistantService.GeminiPrimaryModel))
            {
                primaryHits++;
                return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)
                {
                    Content = new StringContent("{\"error\":{\"message\":\"overloaded\"}}", Encoding.UTF8, "application/json")
                };
            }
            if (url.Contains(NaraAssistantService.GeminiFallbackModel))
            {
                liteHits++;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"candidates":[{"content":{"parts":[{"text":"{\"intent\":\"reply\",\"reply\":\"Udah beres.\"}"}]}}]}""",
                        Encoding.UTF8,
                        "application/json")
                };
            }
            return new HttpResponseMessage(HttpStatusCode.BadRequest);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        svc.UpdateConfig("gemini", geminiKey, null);

        Assert.False(svc.IsGeminiPrimaryCircuitOpen());

        // Turn 1: hits gemini-3.8-flash -> 503 -> opens circuit (90-120s) -> falls back to gemini-3.5-flash-lite
        var res1 = await svc.ResolveIntentAsync("buka chrome", "id_ID");
        Assert.True(res1.Ok);
        Assert.Equal(NaraAssistantService.GeminiFallbackModel, res1.Model);
        Assert.Equal(1, primaryHits);
        Assert.Equal(1, liteHits);
        Assert.True(svc.IsGeminiPrimaryCircuitOpen());
        var remainingCooldown = svc.GeminiPrimaryCircuitOpenUntilUtc - DateTimeOffset.UtcNow;
        Assert.InRange(remainingCooldown.TotalSeconds, 85, 125);

        // Turn 2: circuit is open -> skips gemini-3.8-flash immediately (0 calls to primary!) -> straight to lite
        var res2 = await svc.ResolveIntentAsync("tutup tab ini", "id_ID");
        Assert.True(res2.Ok);
        Assert.Equal(NaraAssistantService.GeminiFallbackModel, res2.Model);
        Assert.Equal(1, primaryHits);
        Assert.Equal(2, liteHits);
    }

    [Fact]
    public async Task NaraAssistantService_UsageRemainingPercent_StartsAt100AndDropsConsistentlyToZero()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v180_usage_rem.dpapi"));
        var geminiKey = "AQ.Ab8RN6MockTestGeminiKeyValue7x9K";
        var openRouterKey = "sk-or-v1-MockOpenRouterKeySecret987654";
        var groqKey = "gsk_MockTestGroqSecretKey123451a2b";

        var handler = new StubHttpMessageHandler(req =>
        {
            var url = req.RequestUri!.ToString();
            if (url.Contains("openrouter.ai/api/v1/auth/key"))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"data":{"usage":0.40,"limit":1.0,"limit_remaining":0.60,"is_free_tier":false}}""", Encoding.UTF8, "application/json")
                };
            }
            if (url.Contains("api.groq.com"))
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"choices":[{"message":{"content":"{\"intent\":\"reply\",\"reply\":\"Siap.\"}"}}],"usage":{"total_tokens":50}}""", Encoding.UTF8, "application/json")
                };
                resp.Headers.Add("x-ratelimit-limit-requests", "100");
                resp.Headers.Add("x-ratelimit-remaining-requests", "30");
                resp.Headers.Add("x-ratelimit-reset-requests", "60s");
                return resp;
            }
            return new HttpResponseMessage(HttpStatusCode.BadRequest);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        svc.UpdateConfig("groq", geminiKey, groqKey, openRouterKey);

        // Before any calls: Gemini & Groq start at 100.0% remaining (0.0% used)
        var initial = await svc.GetUsageSnapshotAsync();
        var gemInit = initial.Providers.Single(p => p.Provider == "gemini");
        var groqInit = initial.Providers.Single(p => p.Provider == "groq");
        var orInit = initial.Providers.Single(p => p.Provider == "openrouter");
        Assert.Equal(100.0, gemInit.RemainingPercent);
        Assert.Equal(0.0, gemInit.UsedPercent);
        Assert.Equal(100.0, groqInit.RemainingPercent);
        Assert.Equal(0.0, groqInit.UsedPercent);
        Assert.Equal(60.0, orInit.RemainingPercent);
        Assert.Equal(40.0, orInit.UsedPercent);

        // After calls: remaining drops accurately and usedPercent == 100 - remainingPercent
        await svc.ResolveIntentAsync("buka chrome", "id_ID");
        for (int i = 0; i < 3; i++) svc.RecordGeminiUsage(50, 50, 100, countRequest: true);

        var after = await svc.GetUsageSnapshotAsync();
        var gemAfter = after.Providers.Single(p => p.Provider == "gemini");
        var groqAfter = after.Providers.Single(p => p.Provider == "groq");
        Assert.Equal(80.0, gemAfter.RemainingPercent); // 3/15 RPM used -> 12/15 = 80% remaining
        Assert.Equal(20.0, gemAfter.UsedPercent);
        Assert.Equal(30.0, groqAfter.RemainingPercent); // 30/100 req remaining
        Assert.Equal(70.0, groqAfter.UsedPercent);
    }

    [Fact]
    public async Task NaraAssistantService_AntiHallucinationGuard_AsksBackOnUnclearOrNonLatinSpeech()
    {
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "nara_v180_guard.dpapi"));
        int networkHits = 0;
        var handler = new StubHttpMessageHandler(_ =>
        {
            networkHits++;
            return new HttpResponseMessage(HttpStatusCode.OK);
        });

        using var http = new HttpClient(handler);
        var svc = new NaraAssistantService(store, http);
        svc.UpdateConfig("groq", null, "gsk_MockTestGroqSecretKey123451a2b");

        foreach (var bad in new[] { "", "   ", "...", "hmm", "a", "प्रसाद" })
        {
            var res = await svc.ResolveIntentAsync(bad, "id_ID");
            Assert.True(res.Ok);
            Assert.Equal("reply", res.Intent);
            Assert.Empty(res.Actions);
            Assert.Equal("guard:unclear_speech", res.Provider);
            Assert.False(string.IsNullOrWhiteSpace(res.Reply));
            Assert.True(res.SuppressRawToolBubble);
        }

        // Zero LLM calls wasted and zero destructive tools triggered!
        Assert.Equal(0, networkHits);
    }

    [Fact]
    public void DesktopUiAutomationService_SmokeTest_FuzzyMatch_AndHiddenActiveContext()
    {
        var svc = new DesktopUiAutomationService();
        var summary = svc.GetActiveContextSummary();
        Assert.NotNull(summary);

        var controls = svc.InspectForegroundControls(maxItems: 10);
        Assert.NotNull(controls);

        // Deterministic fuzzy matching across desktop/Electron apps
        var mockControls = new[]
        {
            new DesktopUiControlItem(1, "New Chat", "Button", 0.12, 0.10, 230, 108),
            new DesktopUiControlItem(2, "Mute Microphone", "Button", 0.25, 0.92, 480, 994),
            new DesktopUiControlItem(3, "Search messages", "Edit", 0.50, 0.06, 960, 65)
        };
        var match1 = DesktopUiAutomationService.FindBestMatchingControl("klik tombol new chat", mockControls);
        Assert.NotNull(match1);
        Assert.Equal("New Chat", match1!.Name);

        var match2 = DesktopUiAutomationService.FindBestMatchingControl("search", mockControls);
        Assert.NotNull(match2);
        Assert.Equal("Search messages", match2!.Name);

        // Hidden active context formatting & strict stripping so it never leaks to chat UI
        var hiddenLine = DesktopUiAutomationService.FormatHiddenActiveContext("Helium", "Lo-fi - YouTube", "Lo-fi - YouTube - Helium", "Play");
        Assert.StartsWith("[Active:", hiddenLine);
        Assert.Contains("app=Helium", hiddenLine);
        Assert.Contains("tab=Lo-fi - YouTube", hiddenLine);
        Assert.Equal("Chrome udah dibuka.", DesktopUiAutomationService.StripHiddenActiveContext($"{hiddenLine} Chrome udah dibuka.").Trim());
    }

    [Fact]
    public async Task NaraToolRegistry_HasCompleteSharedCoreDeckV018Tools_AndBridgeWiringWorks()
    {
        Assert.Equal("0.23.1", CoreDeck.Agent.Core.Network.LocalApiHost.AgentVersion);

        var names = NaraToolRegistry.AllTools.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        var requiredTools = new[]
        {
            "list_coredeck_status",
            "set_audio_output", "toggle_phone_mic", "set_phone_mic_loopback",
            "camera_take_photo", "camera_record_toggle",
            "switch_display", "set_display_mode",
            "toggle_gaming_mode",
            "list_deck_shortcuts", "run_deck_shortcut",
            "get_page_snapshot", "list_videos", "click_video", "read_video_info",
            "read_page_text", "search_on_page", "player_control", "reload_extension",
            "close_tab", "close_tabs", "auto_scroll",
            "desktop_ui_inspect", "desktop_ui_click",
            "search_pc_files"
        };
        foreach (var reqTool in requiredTools)
        {
            Assert.Contains(reqTool, names);
        }

        // Identical tool count across Gemini Live and OpenAI (Groq/OpenRouter) schemas
        var geminiDecls = NaraToolRegistry.BuildGeminiLiveFunctionDeclarations();
        var openAiDecls = NaraToolRegistry.BuildOpenAiToolSchemas();
        Assert.Equal(NaraToolRegistry.AllTools.Count, geminiDecls.Length);
        Assert.Equal(NaraToolRegistry.AllTools.Count, openAiDecls.Length);

        // AttachCoreDeckBridge end-to-end execution check
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "bridge.dpapi"));
        var db = new AppDbStore(Path.Combine(_tempDir, "bridge.db"));
        using var switcher = new AudioOutputSwitcher();
        using var mixer = new AudioMixerService(switcher);
        using var discord = new DiscordIpcService(Path.Combine(_tempDir, "bridge_discord.dpapi"));
        var nara = new NaraAssistantService(store);
        var proxy = new NaraLiveProxyService(
            store, mixer, new InputService(), new WindowManagerService(), discord,
            new CoreDeck.Agent.Modules.ClipDrop.ScreenshotService(),
            new CoreDeck.Agent.Modules.ClipDrop.FileTransferService(_tempDir),
            dbStore: db, nara: nara);

        bool loopbackArg = false;
        string? displayModeArg = null;
        string? searchQueryArg = null;
        bool reloaded = false;

        proxy.AttachCoreDeckBridge(
            getStatus: () => Task.FromResult<object>(new { audioOutput = "both", volumePercent = 55 }),
            setLoopback: en => { loopbackArg = en; return Task.FromResult<object>(new { ok = true, loopbackEnabled = en }); },
            takeCameraPhoto: () => Task.FromResult<object>(new { ok = true, fileName = "Camera_20261229.jpg" }),
            toggleCameraRecord: start => Task.FromResult<object>(new { ok = true, recording = start ?? true }),
            setDisplayMode: m => { displayModeArg = m; return Task.FromResult<object>(new { ok = true, mode = m }); },
            searchFiles: q => { searchQueryArg = q; return Task.FromResult<object>(new { ok = true, files = new[] { "demo.pdf" } }); },
            reloadExtension: () => { reloaded = true; return Task.FromResult<object>(new { ok = true, message = "Extension reloading..." }); });

        var (stOk, stMsg) = await proxy.ExecuteLiveToolAsync("list_coredeck_status", null, CancellationToken.None);
        Assert.True(stOk);
        Assert.Contains("\"audioOutput\":\"both\"", stMsg);

        using var lbArgs = System.Text.Json.JsonDocument.Parse("""{"enabled":true}""");
        var (lbOk, _) = await proxy.ExecuteLiveToolAsync("set_phone_mic_loopback", lbArgs.RootElement, CancellationToken.None);
        Assert.True(lbOk);
        Assert.True(loopbackArg);

        var (phOk, phMsg) = await proxy.ExecuteLiveToolAsync("camera_take_photo", null, CancellationToken.None);
        Assert.True(phOk);
        Assert.Contains("Camera_20261229.jpg", phMsg);

        using var recArgs = System.Text.Json.JsonDocument.Parse("""{"action":"start"}""");
        var (recOk, _) = await proxy.ExecuteLiveToolAsync("camera_record_toggle", recArgs.RootElement, CancellationToken.None);
        Assert.True(recOk);

        using var dmArgs = System.Text.Json.JsonDocument.Parse("""{"mode":"extend"}""");
        var (dmOk, _) = await proxy.ExecuteLiveToolAsync("set_display_mode", dmArgs.RootElement, CancellationToken.None);
        Assert.True(dmOk);
        Assert.Equal("extend", displayModeArg);

        using var sfArgs = System.Text.Json.JsonDocument.Parse("""{"query":"demo"}""");
        var (sfOk, sfMsg) = await proxy.ExecuteLiveToolAsync("search_pc_files", sfArgs.RootElement, CancellationToken.None);
        Assert.True(sfOk);
        Assert.Equal("demo", searchQueryArg);
        Assert.Contains("demo.pdf", sfMsg);

        var (reOk, _) = await proxy.ExecuteLiveToolAsync("reload_extension", null, CancellationToken.None);
        Assert.True(reOk);
        Assert.True(reloaded);
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;

        public StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
            => _responder = responder;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => Task.FromResult(_responder(request));
    }
}
