using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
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

            using var svc = new RefrytService(
                configDir: tempDir,
                processProvider: new StoppedRefrytProcessProvider());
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
        // Full v0.17.0 Deck tools in shared registry
        Assert.Contains("set_audio_output", json);
        Assert.Contains("toggle_phone_mic", json);
        Assert.Contains("set_volume", json);
        Assert.Contains("toggle_gaming_mode", json);
        Assert.Contains("switch_display", json);
        Assert.Contains("run_deck_shortcut", json);
        Assert.Contains("list_deck_shortcuts", json);

        // Shared tool registry produces identical tool count for Gemini Live & OpenAI (Groq/OpenRouter)
        var geminiDecls = CoreDeck.Agent.Modules.Deck.NaraToolRegistry.BuildGeminiLiveFunctionDeclarations();
        var openAiDecls = CoreDeck.Agent.Modules.Deck.NaraToolRegistry.BuildOpenAiToolSchemas();
        Assert.Equal(CoreDeck.Agent.Modules.Deck.NaraToolRegistry.AllTools.Count, geminiDecls.Length);
        Assert.Equal(geminiDecls.Length, openAiDecls.Length);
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

            // 3. get_capabilities returns concise JSON manifest with current AgentVersion (0.18.0), shared Deck tools, and zero source code
            var (capOk, capJson) = await proxy.ExecuteLiveToolAsync("get_capabilities", null, CancellationToken.None, sid);
            Assert.True(capOk);
            Assert.Contains(CoreDeck.Agent.Core.Network.LocalApiHost.AgentVersion, capJson);
            Assert.Contains("set_audio_output", capJson);
            Assert.Contains("toggle_phone_mic", capJson);
            Assert.Contains("toggle_gaming_mode", capJson);
            Assert.Contains("run_deck_shortcut", capJson);
            Assert.Contains("bookmark_video", capJson);
            Assert.Contains("type_text", capJson);
            Assert.DoesNotContain("using System", capJson);

            // 4. Bug #1 guard: browser_dom_action blocked when user asked to explain/translate previous text
            using var domArgs = JsonDocument.Parse("""{"action":"click_text","text":"indonesia - wikipedia"}""");
            var (guardOk, guardMsg) = await proxy.ExecuteLiveToolAsync(
                "browser_dom_action", domArgs.RootElement, CancellationToken.None, sid,
                isEn: true, lastUserUtterance: "explain it in English");
            Assert.False(guardOk);
            Assert.Contains("explain", guardMsg, StringComparison.OrdinalIgnoreCase);

            // 5. Bug #3: tool execution summaries match user language (EN vs ID)
            using var swArgs = JsonDocument.Parse("""{"displayIndex":1}""");
            var (swEnOk, swEnMsg) = await proxy.ExecuteLiveToolAsync("switch_display", swArgs.RootElement, CancellationToken.None, sid, isEn: true);
            Assert.True(swEnOk);
            Assert.Contains("Switched target display to Monitor 2", swEnMsg);
            var (swIdOk, swIdMsg) = await proxy.ExecuteLiveToolAsync("switch_display", swArgs.RootElement, CancellationToken.None, sid, isEn: false);
            Assert.True(swIdOk);
            Assert.Contains("Monitor 2", swIdMsg);

            // 6. Full Deck tools: set_audio_output, toggle_phone_mic, list_deck_shortcuts
            using var audioOutArgs = JsonDocument.Parse("""{"mode":"both"}""");
            var (aoOk, aoMsg) = await proxy.ExecuteLiveToolAsync("set_audio_output", audioOutArgs.RootElement, CancellationToken.None, sid, isEn: true);
            Assert.True(aoOk);
            Assert.Contains("PC + Phone", aoMsg);

            using var micArgs = JsonDocument.Parse("""{"state":"on"}""");
            var (micOk, micMsg) = await proxy.ExecuteLiveToolAsync("toggle_phone_mic", micArgs.RootElement, CancellationToken.None, sid, isEn: true);
            Assert.True(micOk);
            Assert.Contains("Phone microphone turned on", micMsg);

            var (scListOk, scListJson) = await proxy.ExecuteLiveToolAsync("list_deck_shortcuts", null, CancellationToken.None, sid, isEn: true);
            Assert.True(scListOk);
            Assert.Contains("label", scListJson);

            // 7. Bug #7: auto_scroll "slower" halves speed down to min 15 px/s, "faster" increases speed
            Assert.Equal(55, CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(110, "slower", null));
            Assert.Equal(28, CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(55, "slower", null));
            Assert.Equal(15, CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(20, "slower", null));
            Assert.Equal(15, CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(15, "slower", null));
            Assert.True(CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(110, "faster", null) > 110);
            Assert.Equal(600, CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.ComputeAdjustedAutoScrollSpeed(500, "faster", null));

            // 8. press_key rejects sentences with natural guidance (zero snake_case tool-name leak)
            using var badKeyArgs = JsonDocument.Parse("""{"keys":"halo dunia"}""");
            var (badKeyOk, badKeyMsg) = await proxy.ExecuteLiveToolAsync("press_key", badKeyArgs.RootElement, CancellationToken.None, sid);
            Assert.False(badKeyOk);
            Assert.Contains("ketik", badKeyMsg, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("type_text", badKeyMsg);

            // 9. close_tabs with specific indices when extension is offline does NOT fire blind Ctrl+W
            using var closeIdxArgs = JsonDocument.Parse("""{"indices":[1,3]}""");
            var (closeOk, closeMsg) = await proxy.ExecuteLiveToolAsync("close_tabs", closeIdxArgs.RootElement, CancellationToken.None, sid);
            Assert.False(closeOk);
            Assert.Contains("offline", closeMsg, StringComparison.OrdinalIgnoreCase);

            // 10. Smooth auto_scroll start & stop toggles cleanly
            using var stopArgs = JsonDocument.Parse("""{"direction":"stop"}""");
            var (stopOk, _) = await proxy.ExecuteLiveToolAsync("auto_scroll", stopArgs.RootElement, CancellationToken.None, sid);
            Assert.True(stopOk);
            Assert.False(proxy.IsAutoScrollActive);

            // 11. Control WS buffer limit is 64 KB
            Assert.Equal(64 * 1024, CoreDeck.Agent.Core.Network.LocalApiHost.MaxControlMessageBytes);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public async Task BrowserBridgeService_RetriesOnceOnStaleSocketReconnect_AndSupportsReloadExtension()
    {
        var tempFile = Path.Combine(Path.GetTempPath(), $"coredeck-dpapi-retry-{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempFile);
            var bridge = new BrowserBridgeService(store)
            {
                ReconnectRetryWaitMs = 1200
            };

            // 1. Stale socket drops mid-flight; fresh socket reconnects shortly after -> automatic 1x retry succeeds!
            var staleSocket = new FakeExtensionWebSocket(dropOnFirstSend: true);
            using var staleCts = new CancellationTokenSource();
            var staleLoop = bridge.HandleExtensionWebSocketAsync(staleSocket, "Helium", staleCts.Token);
            Assert.True(bridge.IsConnected);

            var freshSocket = new FakeExtensionWebSocket(dropOnFirstSend: false);
            using var freshCts = new CancellationTokenSource();
            Task? freshLoop = null;

            var reconnectTrigger = Task.Run(async () =>
            {
                await staleSocket.SendSeenTask;
                await Task.Delay(80);
                freshLoop = bridge.HandleExtensionWebSocketAsync(freshSocket, "Helium", freshCts.Token);
            });

            var (ok, data, err) = await bridge.SendCommandAsync("get_page_snapshot", null, timeoutMs: 2500);
            await reconnectTrigger;

            Assert.True(ok, $"Expected retry to succeed, got error: {err}");
            Assert.NotNull(data);
            Assert.Equal("get_page_snapshot", data!.Value.GetProperty("echoCommand").GetString());
            Assert.Single(freshSocket.ReceivedCommands);

            // 2. ReloadExtensionAsync sends "reload_extension" and receives immediate confirmation
            var (reloadOk, reloadMsg, reloadErr) = await bridge.ReloadExtensionAsync();
            Assert.True(reloadOk, $"Expected reload_extension ok, got error: {reloadErr}");
            Assert.Contains("reloading", reloadMsg, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("reload_extension", freshSocket.ReceivedCommands);

            staleCts.Cancel();
            freshCts.Cancel();
            freshSocket.CloseInbound();
            staleSocket.CloseInbound();
            try { await staleLoop; } catch { }
            if (freshLoop is not null) { try { await freshLoop; } catch { } }
        }
        finally
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
        }
    }

    private sealed class FakeExtensionWebSocket : WebSocket
    {
        private readonly bool _dropOnFirstSend;
        private readonly Channel<string> _inbound = Channel.CreateUnbounded<string>();
        private readonly TaskCompletionSource<bool> _sendSeen = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private WebSocketState _state = WebSocketState.Open;

        public List<string> ReceivedCommands { get; } = new();
        public Task SendSeenTask => _sendSeen.Task;

        public FakeExtensionWebSocket(bool dropOnFirstSend)
        {
            _dropOnFirstSend = dropOnFirstSend;
        }

        public void CloseInbound()
        {
            _state = WebSocketState.Closed;
            _inbound.Writer.TryComplete();
        }

        public override WebSocketCloseStatus? CloseStatus => _state == WebSocketState.Closed ? WebSocketCloseStatus.NormalClosure : null;
        public override string? CloseStatusDescription => null;
        public override WebSocketState State => _state;
        public override string? SubProtocol => null;
        public override void Abort() => CloseInbound();

        public override Task CloseAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken cancellationToken)
        {
            CloseInbound();
            return Task.CompletedTask;
        }

        public override Task CloseOutputAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken cancellationToken)
        {
            CloseInbound();
            return Task.CompletedTask;
        }

        public override void Dispose() => CloseInbound();

        public override async Task<WebSocketReceiveResult> ReceiveAsync(ArraySegment<byte> buffer, CancellationToken cancellationToken)
        {
            if (await _inbound.Reader.WaitToReadAsync(cancellationToken) && _inbound.Reader.TryRead(out var msg))
            {
                var bytes = Encoding.UTF8.GetBytes(msg);
                Array.Copy(bytes, 0, buffer.Array!, buffer.Offset, bytes.Length);
                return new WebSocketReceiveResult(bytes.Length, WebSocketMessageType.Text, true);
            }
            _state = WebSocketState.Closed;
            return new WebSocketReceiveResult(0, WebSocketMessageType.Close, true, WebSocketCloseStatus.NormalClosure, "closed");
        }

        public override Task SendAsync(ArraySegment<byte> buffer, WebSocketMessageType messageType, bool endOfMessage, CancellationToken cancellationToken)
        {
            var json = Encoding.UTF8.GetString(buffer.Array!, buffer.Offset, buffer.Count);
            using var doc = JsonDocument.Parse(json);
            var reqId = doc.RootElement.GetProperty("reqId").GetString()!;
            var cmd = doc.RootElement.GetProperty("command").GetString()!;
            ReceivedCommands.Add(cmd);
            _sendSeen.TrySetResult(true);

            if (_dropOnFirstSend)
            {
                CloseInbound();
                return Task.CompletedTask;
            }

            string reply = cmd == "reload_extension"
                ? JsonSerializer.Serialize(new { reqId, id = reqId, ok = true, message = "Extension reloading..." })
                : JsonSerializer.Serialize(new { reqId, id = reqId, ok = true, echoCommand = cmd });
            _inbound.Writer.TryWrite(reply);
            return Task.CompletedTask;
        }
    }

    private sealed class StoppedRefrytProcessProvider : IRefrytProcessProvider
    {
        public IReadOnlyList<int> GetRefrytProcessIds() => Array.Empty<int>();
        public IntPtr GetRefrytMainWindowHandle() => IntPtr.Zero;
        public string? FindExecutablePath() => null;
        public Task<(bool Ok, string Message)> LaunchAsync(string executablePath, CancellationToken ct = default) => Task.FromResult((false, "stub"));
        public Task<(bool Ok, string Message)> CloseAllAsync(CancellationToken ct = default) => Task.FromResult((true, "stub"));
    }
}
