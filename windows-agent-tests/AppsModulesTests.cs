using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class AppsModulesTests
{
    [Fact]
    public void RefrytService_ParsesPlaybackAndLikedJsonAccurately()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-refryt-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            File.WriteAllText(Path.Combine(tempDir, "playback.json"), """
            {
              "version": 1,
              "queue": [
                {
                  "video_id": "vid1",
                  "title": "Midnight Drive",
                  "artists": [{"name": "Nora", "id": "a1"}],
                  "album": "Night Tape",
                  "duration": 210,
                  "thumbnail": "https://example.com/1.jpg"
                },
                {
                  "video_id": "vid2",
                  "title": "City Rain",
                  "artists": [{"name": "Kai", "id": "a2"}, {"name": "Mina", "id": "a3"}],
                  "album": "Rainy",
                  "duration": 185,
                  "thumbnail": "https://example.com/2.jpg"
                }
              ],
              "current": 1,
              "position": 42.5,
              "repeat": "all",
              "shuffle": true,
              "volume": 64.4,
              "muted": false
            }
            """);

            File.WriteAllText(Path.Combine(tempDir, "liked.json"), """
            {
              "version": 1,
              "tracks": [
                {
                  "video_id": "vid9",
                  "title": "Saved Track",
                  "artists": [{"name": "Soloist", "id": "a9"}],
                  "duration": 190
                }
              ]
            }
            """);

            using var svc = new RefrytService(tempDir);
            var snap = svc.GetSnapshot();

            Assert.True(snap.Installed);
            Assert.Equal(1, snap.CurrentIndex);
            Assert.Equal(64, snap.VolumePercent);
            Assert.True(snap.Shuffle);
            Assert.Equal("all", snap.Repeat);
            Assert.NotNull(snap.NowPlaying);
            Assert.Equal("City Rain", snap.NowPlaying!.Title);
            Assert.Equal("Kai, Mina", snap.NowPlaying.Artist);
            Assert.Equal(2, snap.Queue.Count);
            Assert.Single(snap.Liked);
            Assert.Equal("Saved Track", snap.Liked[0].Title);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public void TaskManagerService_ProtectsCriticalSystemAndAgentProcesses()
    {
        Assert.True(TaskManagerService.IsProtectedTask(4, "System"));
        Assert.True(TaskManagerService.IsProtectedTask(Environment.ProcessId, "anything"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "CoreDeck.Agent"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "explorer"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "csrss"));
        Assert.False(TaskManagerService.IsProtectedTask(99999, "notepad"));
    }

    [Fact]
    public void BrowserBridgeService_GeneratesAndValidatesDpapiToken()
    {
        var tempFile = Path.Combine(Path.GetTempPath(), $"coredeck-dpapi-{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempFile);
            var bridge = new BrowserBridgeService(store);

            var token = bridge.EnsureAuthToken();
            Assert.True(token.Length >= 32);
            Assert.Equal(token, bridge.EnsureAuthToken());
            Assert.True(bridge.ValidateExtensionToken(token));
            Assert.False(bridge.ValidateExtensionToken("wrong-token-123"));
            Assert.False(bridge.ValidateExtensionToken(null));
            Assert.False(bridge.IsConnected);
        }
        finally
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
        }
    }

    [Fact]
    public void PhoneMicService_ExposesCleanIdleStatus()
    {
        using var svc = new PhoneMicService();
        var status = svc.GetStatus();
        Assert.False(status.Streaming);
        Assert.Equal(PhoneMicService.TargetSampleRate, status.SampleRate);
        Assert.Equal(PhoneMicService.TargetChannels, status.Channels);
    }

    [Fact]
    public void NaraLiveProxyService_SetupPayloadIncludesAudioAndAllTools()
    {
        var json = CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.BuildSetupPayload(
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            isEn: false);
        Assert.Contains("\"AUDIO\"", json);
        Assert.Contains("open_app", json);
        Assert.Contains("close_tab", json);
        Assert.Contains("close_tabs", json);
        Assert.Contains("browser_dom_action", json);
        Assert.Contains("bookmark_video", json);
        Assert.Contains("click_on_screen", json);
        Assert.Contains("scan_screen", json);
        Assert.Contains("type_text", json);
        Assert.Contains("auto_scroll", json);
        Assert.Contains("save_memory", json);
        Assert.Contains("list_memories", json);
        Assert.Contains("get_capabilities", json);
        Assert.Contains("refryt_control", json);
        Assert.Contains("discord_voice", json);
        Assert.Contains("take_screenshot", json);
        // Strict ID & EN language constraint + built-in web shortcut cheat-sheet + pinned context
        using var doc = JsonDocument.Parse(json);
        var sysText = doc.RootElement
            .GetProperty("setup")
            .GetProperty("systemInstruction")
            .GetProperty("parts")[0]
            .GetProperty("text")
            .GetString()!;

        Assert.Contains("Devanagari", sysText);
        Assert.Contains("Bahasa Indonesia", sysText);
        Assert.Contains("YouTube:", sysText);
        Assert.Contains("Shift+N", sysText);
        Assert.Contains("TikTok:", sysText);
        Assert.Contains("Bilibili:", sysText);
        Assert.Contains("Ctrl+Shift+T", sysText);
        Assert.Contains("press_key", sysText);

        var withPinned = CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.BuildSetupPayload(
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            isEn: true,
            pinnedContextBlock: "[Pinned Active Context] App: Helium | Title: Anime Ep 1 - Bilibili | URL: https://www.bilibili.tv/play/123");
        using var pinnedDoc = JsonDocument.Parse(withPinned);
        var pinnedSysText = pinnedDoc.RootElement
            .GetProperty("setup")
            .GetProperty("systemInstruction")
            .GetProperty("parts")[0]
            .GetProperty("text")
            .GetString()!;
        Assert.Contains("Bilibili:", pinnedSysText);
        Assert.Contains("https://www.bilibili.tv/play/123", pinnedSysText);
    }

    [Fact]
    public async Task NaraLiveProxyService_Tools_MemoryCapabilitiesRoutingAndAutoScroll_WorkAccurately()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-live-v161-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.dpapi"));
            var db = new CoreDeck.Agent.Core.Storage.AppDbStore(Path.Combine(tempDir, "app.db"));
            using var switcher = new CoreDeck.Agent.Modules.Deck.AudioOutputSwitcher();
            using var mixer = new CoreDeck.Agent.Modules.Deck.AudioMixerService(switcher);
            var input = new CoreDeck.Agent.Modules.Deck.InputService();
            var windows = new CoreDeck.Agent.Modules.Deck.WindowManagerService();
            using var discord = new CoreDeck.Agent.Modules.Deck.DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            var screenshot = new CoreDeck.Agent.Modules.ClipDrop.ScreenshotService();
            var files = new CoreDeck.Agent.Modules.ClipDrop.FileTransferService(tempDir);
            var bridge = new BrowserBridgeService(store);
            var nara = new CoreDeck.Agent.Modules.Deck.NaraAssistantService(store);
            var touch = new TouchInputService();

            var proxy = new CoreDeck.Agent.Modules.Deck.NaraLiveProxyService(
                store, mixer, input, windows, discord, screenshot, files,
                bridge, null, null, db, nara, touch);

            // 1. Browser vs desktop window classification
            Assert.True(CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.IsBrowserWindow(
                new CoreDeck.Agent.Modules.Deck.ForegroundWindowMeta(1, "chrome", "Helium", "YouTube - Helium")));
            Assert.True(CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.IsBrowserWindow(
                new CoreDeck.Agent.Modules.Deck.ForegroundWindowMeta(2, "msedge", "Edge", "Docs - Microsoft Edge")));
            Assert.False(CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.IsBrowserWindow(
                new CoreDeck.Agent.Modules.Deck.ForegroundWindowMeta(3, "Code", "VS Code", "Program.cs - VS Code")));
            Assert.False(CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.IsBrowserWindow(
                new CoreDeck.Agent.Modules.Deck.ForegroundWindowMeta(4, "Antigravity", "Antigravity", "Antigravity")));

            // 2. Real save_memory + live session reload + deduplication + list_memories + run_memory end-to-end
            const string sid = "test-sess-1";
            using var saveArgs = JsonDocument.Parse("""{"trigger":"mode santai","actionType":"instruction","actionPayload":"Buka playlist lofi sore","description":"Santai sore"}""");
            var (saveOk, saveMsg) = await proxy.ExecuteLiveToolAsync("save_memory", saveArgs.RootElement, CancellationToken.None, sid);
            Assert.True(saveOk);
            Assert.Contains("mode santai", saveMsg);

            // Live session known memories immediately refreshed without reconnecting!
            var sessionMems = proxy.GetSessionKnownMemories(sid);
            Assert.Single(sessionMems);
            Assert.Equal("mode santai", sessionMems[0].TriggerPhrase);

            // Re-saving same trigger updates cleanly instead of duplicating
            using var updateArgs = JsonDocument.Parse("""{"trigger":"Mode Santai","actionType":"instruction","actionPayload":"Putar jazz malam","description":"Santai malam"}""");
            var (updOk, _) = await proxy.ExecuteLiveToolAsync("save_memory", updateArgs.RootElement, CancellationToken.None, sid);
            Assert.True(updOk);
            Assert.Single(db.ListNaraMemories());
            Assert.Equal("Putar jazz malam", proxy.GetSessionKnownMemories(sid)[0].ActionPayload);

            var (listOk, listJson) = await proxy.ExecuteLiveToolAsync("list_memories", null, CancellationToken.None, sid);
            Assert.True(listOk);
            Assert.Contains("Mode Santai", listJson);
            Assert.Contains("Putar jazz malam", listJson);

            // run_memory executes and increments use_count in SQLite
            using var runArgs = JsonDocument.Parse("""{"trigger":"mode santai"}""");
            var (runOk, runMsg) = await proxy.ExecuteLiveToolAsync("run_memory", runArgs.RootElement, CancellationToken.None, sid);
            Assert.True(runOk);
            Assert.Contains("Putar jazz malam", runMsg);
            Assert.Equal(1, db.ListNaraMemories()[0].UseCount);

            // 3. get_capabilities returns concise JSON manifest with 0.16.2 version and zero source code
            var (capOk, capJson) = await proxy.ExecuteLiveToolAsync("get_capabilities", null, CancellationToken.None, sid);
            Assert.True(capOk);
            Assert.Contains("0.16.2", capJson);
            Assert.Contains("bookmark_video", capJson);
            Assert.Contains("type_text", capJson);
            Assert.DoesNotContain("using System", capJson);

            // 4. press_key rejects sentences with clear guidance to use type_text
            using var badKeyArgs = JsonDocument.Parse("""{"keys":"halo dunia"}""");
            var (badKeyOk, badKeyMsg) = await proxy.ExecuteLiveToolAsync("press_key", badKeyArgs.RootElement, CancellationToken.None, sid);
            Assert.False(badKeyOk);
            Assert.Contains("type_text", badKeyMsg);

            // 5. close_tabs with specific indices when extension is offline does NOT fire blind Ctrl+W
            using var closeIdxArgs = JsonDocument.Parse("""{"indices":[1,3]}""");
            var (closeOk, closeMsg) = await proxy.ExecuteLiveToolAsync("close_tabs", closeIdxArgs.RootElement, CancellationToken.None, sid);
            Assert.False(closeOk);
            Assert.Contains("offline", closeMsg, StringComparison.OrdinalIgnoreCase);

            // 6. Smooth auto_scroll start & stop toggles cleanly
            using var stopArgs = JsonDocument.Parse("""{"direction":"stop"}""");
            var (stopOk, _) = await proxy.ExecuteLiveToolAsync("auto_scroll", stopArgs.RootElement, CancellationToken.None, sid);
            Assert.True(stopOk);
            Assert.False(proxy.IsAutoScrollActive);

            // 7. Agent version bumped to 0.16.2 & Control WS buffer limit is 64 KB
            Assert.Equal("0.16.2", CoreDeck.Agent.Core.Network.LocalApiHost.AgentVersion);
            Assert.Equal(64 * 1024, CoreDeck.Agent.Core.Network.LocalApiHost.MaxControlMessageBytes);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }
}
