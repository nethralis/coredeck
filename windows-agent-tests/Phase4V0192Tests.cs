using System.Drawing;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase4V0192Tests
{
    [Theory]
    [InlineData("fullscreen")]
    [InlineData("fullscreen it")]
    [InlineData("full screen")]
    [InlineData("layar penuh")]
    [InlineData("bikin fullscreen")]
    [InlineData("toggle fullscreen")]
    public void FastPath_FullscreenVariants_MatchPlayerControlDeterministically_NeverVision(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("playerControl", hit.Intent);
        Assert.Equal("fullscreen", hit.Target);
        Assert.NotEqual("clickOnScreen", hit.Intent);
        Assert.Equal("local", hit.Provider);
        Assert.Equal("fast-path", hit.Model);
    }

    [Theory]
    [InlineData("tidur 30 menit", 30)]
    [InlineData("sleep timer 45 menit", 45)]
    [InlineData("mode tidur 15 menit", 15)]
    [InlineData("sleep timer 20 minutes", 20)]
    public void FastPath_SleepTimerStart_MatchesDeterministically(string input, int expectedMinutes)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("runVoiceRoutine", hit.Intent);
        Assert.Equal("sleep", hit.Target);
        Assert.Equal(expectedMinutes, hit.NumberValue);
    }

    [Theory]
    [InlineData("batalin sleep timer")]
    [InlineData("cancel sleep timer")]
    [InlineData("matikan sleep timer")]
    [InlineData("batalkan sleep timer")]
    public void FastPath_SleepTimerCancel_MatchesCancel_NeverStartsTimer(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("cancelSleepTimer", hit.Intent);
        Assert.NotEqual("sleep", hit.Target);
    }

    [Theory]
    [InlineData("open yt")]
    [InlineData("buka yt")]
    [InlineData("buka youtube")]
    [InlineData("open youtube")]
    public void FastPath_OpenYouTube_RoutesToOpenUrl(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("openUrl", hit.Intent);
        Assert.Equal("https://www.youtube.com/", hit.Target);
    }

    [Theory]
    [InlineData("next tab", "next", null)]
    [InlineData("tab selanjutnya", "next", null)]
    [InlineData("prev tab", "prev", null)]
    [InlineData("tab sebelumnya", "prev", null)]
    [InlineData("pindah ke tab youtube", "youtube", null)]
    [InlineData("switch tab to whatsapp", "whatsapp", null)]
    [InlineData("pindah ke tab 2", null, 2)]
    public void FastPath_SwitchTab_MatchesQueryIndexAndDirection(string input, string? expectedTarget, int? expectedIndex)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("switchTab", hit.Intent);
        Assert.Equal(expectedTarget, hit.Target);
        Assert.Equal(expectedIndex, hit.NumberValue);
    }

    [Fact]
    public void StreamingSanitizer_StripsRawJsonAndSnakeCaseToolNames_WhilePreservingSpaces()
    {
        var jsonLeak = NaraLiveProxyService.SanitizeStreamingTranscriptDelta(
            "{\"reqId\":\"abc123\",\"ok\":true,\"acted\":true}",
            out var r1);
        Assert.False(r1);
        Assert.DoesNotContain("reqId", jsonLeak);
        Assert.DoesNotContain("{", jsonLeak);

        var snakeLeak = NaraLiveProxyService.SanitizeStreamingTranscriptDelta(
            " Oke gue panggil player_control sama get_page_snapshot ya.",
            out var r2);
        Assert.False(r2);
        Assert.DoesNotContain("player_control", snakeLeak);
        Assert.DoesNotContain("get_page_snapshot", snakeLeak);
        Assert.StartsWith(" ", snakeLeak);
    }

    [Fact]
    public void SingleDoorSanitizer_NeverLeaksRawJsonOrSnakeCaseToolNames_AndRespectsPersona()
    {
        // 1. Raw JSON object -> short casual Indonesian reply
        var fromRawObj = NaraAssistantService.SanitizeUserFacingOutput(
            """{"reqId":"r99","ok":true,"acted":true,"state":"fullscreen"}""",
            isEn: false,
            toolName: "player_control",
            ok: true,
            personaTone: "casual");
        Assert.DoesNotContain("{", fromRawObj);
        Assert.DoesNotContain("reqId", fromRawObj);
        Assert.DoesNotContain("player_control", fromRawObj);
        Assert.Contains("Done", fromRawObj, StringComparison.OrdinalIgnoreCase);

        // 2. Neutral persona toggle respected
        var fromRawNeutral = NaraAssistantService.SanitizeUserFacingOutput(
            """{"reqId":"r99","ok":true}""",
            isEn: false,
            toolName: "player_control",
            ok: true,
            personaTone: "neutral");
        Assert.DoesNotContain("Done,", fromRawNeutral, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("{", fromRawNeutral);

        // 3. Raw JSON array -> clean summary
        var fromRawArr = NaraAssistantService.SanitizeUserFacingOutput(
            """[{"id":1,"title":"YouTube"},{"id":2,"title":"Miruro"}]""",
            isEn: false,
            toolName: "list_videos",
            ok: true);
        Assert.DoesNotContain("[", fromRawArr);
        Assert.DoesNotContain("{", fromRawArr);

        // 4. Embedded JSON + snake_case tool names stripped from prose
        var fromProse = NaraAssistantService.SanitizeUserFacingOutput(
            "Udah gue jalanin switch_tab, open_url, click_element, scan_screen {\"reqId\":\"a1\",\"ok\":true} beres!",
            isEn: false,
            ok: true);
        foreach (var forbidden in new[] { "switch_tab", "open_url", "click_element", "scan_screen", "reqId", "{" })
        {
            Assert.DoesNotContain(forbidden, fromProse, StringComparison.OrdinalIgnoreCase);
        }
        Assert.Contains("beres", fromProse, StringComparison.OrdinalIgnoreCase);

        // 5. ParseAiModelJson also runs replies through the single-door sanitizer
        var parsed = NaraAssistantService.ParseAiModelJson(
            """{"intent":"reply","reply":"Sip gue udah jalanin player_control buat lo!"}""");
        Assert.True(parsed.Ok);
        Assert.DoesNotContain("player_control", parsed.Reply!);
    }

    [Fact]
    public void SwitchTabResolver_SkipsPinnedDefault_SupportsFuzzyAliasIndexAndNextPrev_NeverAsksForUrl()
    {
        var tabs = new[]
        {
            new NaraLiveProxyService.BrowserTabInfo(1, 0, "WhatsApp", "https://web.whatsapp.com/", Active: false, Pinned: true, Audible: false),
            new NaraLiveProxyService.BrowserTabInfo(2, 1, "Miruro TV - Episode 4", "https://www.miruro.tv/watch/4", Active: true, Pinned: false, Audible: true),
            new NaraLiveProxyService.BrowserTabInfo(3, 2, "Lofi Girl - YouTube", "https://www.youtube.com/watch?v=jfKfPfyJRdk", Active: false, Pinned: false, Audible: false),
        };

        // 1-based index skips pinned WhatsApp
        var (idx1, inc1, err1) = NaraLiveProxyService.ResolveSwitchTabTarget(tabs, null, 1, null, includePinned: false);
        Assert.Null(err1);
        Assert.Equal(2, idx1!.Id);
        Assert.False(inc1);

        // "prev" from tab 2 wraps around unpinned tabs to tab 3 (skipping pinned WhatsApp!)
        var (prevTab, _, errPrev) = NaraLiveProxyService.ResolveSwitchTabTarget(tabs, null, null, "prev", includePinned: false);
        Assert.Null(errPrev);
        Assert.Equal(3, prevTab!.Id);

        // Alias "yt" fuzzy matches YouTube
        var (ytTab, _, errYt) = NaraLiveProxyService.ResolveSwitchTabTarget(tabs, "yt", null, null, includePinned: false);
        Assert.Null(errYt);
        Assert.Equal(3, ytTab!.Id);

        // Alias "wa" explicitly matches pinned WhatsApp
        var (waTab, incWa, errWa) = NaraLiveProxyService.ResolveSwitchTabTarget(tabs, "wa", null, null, includePinned: false);
        Assert.Null(errWa);
        Assert.Equal(1, waTab!.Id);
        Assert.True(incWa);

        // Missing query lists open tabs and NEVER asks for a URL
        var (missTab, _, errMiss) = NaraLiveProxyService.ResolveSwitchTabTarget(tabs, "spotify", null, null, includePinned: false);
        Assert.Null(missTab);
        Assert.NotNull(errMiss);
        Assert.DoesNotContain("url", errMiss!, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task SleepTimerService_StartStatusCancelAndExpiryOrder_WorkDeterministically()
    {
        var now = new DateTimeOffset(2026, 12, 29, 10, 0, 0, TimeSpan.Zero);
        var events = new List<string>();
        var broadcasts = new List<string>();
        var sleepFired = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        // 1. Start -> Status -> Cancel prevents expiry
        using (var cancelSvc = new SleepTimerService(
            utcNow: () => now,
            pauseMediaAsync: _ => { events.Add("pause"); return Task.CompletedTask; },
            delayAsync: (ms, ct) => Task.Delay(ms, ct),
            sleepPc: () => events.Add("sleep"),
            broadcastAsync: payload =>
            {
                broadcasts.Add(JsonSerializer.Serialize(payload));
                return Task.CompletedTask;
            },
            postPauseDelayMs: 20))
        {
            var idle = cancelSvc.GetStatus();
            Assert.True(idle.Ok);
            Assert.False(idle.Active);
            Assert.Equal(0, idle.RemainingSeconds);
            Assert.Null(idle.TargetUtcMs);

            var started = cancelSvc.Start(30);
            Assert.True(started.Ok);
            Assert.True(started.Active);
            Assert.Equal(1800, started.TotalSeconds);
            Assert.Equal(1800, started.RemainingSeconds);
            Assert.Equal(now.AddMinutes(30).ToUnixTimeMilliseconds(), started.TargetUtcMs);

            // Advance fake clock 10 minutes
            now = now.AddMinutes(10);
            var mid = cancelSvc.GetStatus();
            Assert.True(mid.Active);
            Assert.Equal(1200, mid.RemainingSeconds);

            var cancelled = cancelSvc.Cancel();
            Assert.True(cancelled.Ok);
            Assert.False(cancelled.Active);
            Assert.Equal(0, cancelled.RemainingSeconds);
            Assert.Null(cancelled.TargetUtcMs);
            Assert.Empty(events);
        }

        // 2. Expiry sequence: pauseMedia -> ~400ms delay -> sleepPc + broadcast active:false
        var expiryEvents = new List<string>();
        var expiryBroadcasts = new List<string>();
        int observedPostPauseDelayMs = 0;

        using var expirySvc = new SleepTimerService(
            utcNow: () => DateTimeOffset.UtcNow,
            pauseMediaAsync: _ =>
            {
                expiryEvents.Add("pause");
                return Task.CompletedTask;
            },
            delayAsync: async (ms, ct) =>
            {
                if (ms == SleepTimerService.DefaultPostPauseDelayMs)
                {
                    observedPostPauseDelayMs = ms;
                    expiryEvents.Add($"delay:{ms}");
                    await Task.Delay(15, ct);
                }
                else
                {
                    await Task.Delay(Math.Min(ms, 40), ct);
                }
            },
            sleepPc: () =>
            {
                expiryEvents.Add("sleep");
                sleepFired.TrySetResult(true);
            },
            broadcastAsync: payload =>
            {
                expiryBroadcasts.Add(JsonSerializer.Serialize(payload));
                return Task.CompletedTask;
            },
            postPauseDelayMs: SleepTimerService.DefaultPostPauseDelayMs);

        var st = expirySvc.StartDuration(TimeSpan.FromMilliseconds(35));
        Assert.True(st.Active);

        var completed = await Task.WhenAny(sleepFired.Task, Task.Delay(2000));
        Assert.Same(sleepFired.Task, completed);

        Assert.Equal(new[] { "pause", "delay:400", "sleep" }, expiryEvents);
        Assert.Equal(400, observedPostPauseDelayMs);
        Assert.False(expirySvc.GetStatus().Active);

        await Task.Delay(40);
        Assert.Contains(expiryBroadcasts, b => b.Contains("\"type\":\"sleep_timer_status\"") && b.Contains("\"active\":true"));
        Assert.Contains(expiryBroadcasts, b => b.Contains("\"type\":\"sleep_timer_status\"") && b.Contains("\"active\":false"));
    }

    [Fact]
    public async Task LiveTools_VoiceSleepRoutineAndCancel_DriveManagedSleepTimerService()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-v0192-sleep-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.dpapi"));
            using var switcher = new AudioOutputSwitcher();
            using var mixer = new AudioMixerService(switcher);
            using var discord = new DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            using var sleepTimer = new SleepTimerService(
                utcNow: () => DateTimeOffset.UtcNow,
                pauseMediaAsync: _ => Task.CompletedTask,
                delayAsync: (ms, ct) => Task.Delay(ms, ct),
                sleepPc: () => { });

            var proxy = new NaraLiveProxyService(
                store, mixer, new InputService(), new WindowManagerService(), discord,
                new ScreenshotService(), new FileTransferService(tempDir));
            proxy.AttachSleepTimerService(sleepTimer);

            using var startArgs = JsonDocument.Parse("""{"routine":"sleep","minutes":25}""");
            var (okStart, startMsg) = await proxy.ExecuteLiveToolAsync("run_voice_routine", startArgs.RootElement, CancellationToken.None);
            Assert.True(okStart, startMsg);
            Assert.True(sleepTimer.GetStatus().Active);
            Assert.Equal(1500, sleepTimer.GetStatus().TotalSeconds);
            Assert.DoesNotContain("saya", startMsg, StringComparison.OrdinalIgnoreCase);

            var (okCancel, cancelMsg) = await proxy.ExecuteLiveToolAsync("cancel_sleep_timer", null, CancellationToken.None);
            Assert.True(okCancel, cancelMsg);
            Assert.False(sleepTimer.GetStatus().Active);
            Assert.DoesNotContain("saya", cancelMsg, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public void MonitorAutoHideCursor_ParksAfter3sIdle_RespectsToggle_AndNeverFightsPhysicalMouse()
    {
        // Query param parsing: default true, explicit false/0 disables
        Assert.True(MediaModuleRouter.ParseAutoHideCursorQuery(null));
        Assert.True(MediaModuleRouter.ParseAutoHideCursorQuery("true"));
        Assert.False(MediaModuleRouter.ParseAutoHideCursorQuery("false"));
        Assert.False(MediaModuleRouter.ParseAutoHideCursorQuery("0"));

        var bounds = new Rectangle(1920, 0, 1920, 1080); // Monitor 2: Right=3840, Bottom=1080
        var curPos = new Point(2500, 500);
        var setCalls = new List<Point>();
        var t0 = new DateTimeOffset(2026, 12, 29, 12, 0, 0, TimeSpan.Zero);

        var ctrl = new MonitorAutoHideCursorController(
            enabled: true,
            initialNowUtc: t0,
            getCursorPos: () => (true, curPos),
            setCursorPos: (x, y) =>
            {
                curPos = new Point(x, y);
                setCalls.Add(curPos);
                return true;
            });

        // At +2.5s -> still under 3s idle, must NOT park
        Assert.False(ctrl.Tick(bounds, t0.AddMilliseconds(2500)));
        Assert.Empty(setCalls);

        // At +3.1s -> parks cleanly at (Right - 1, Bottom - 1) = (3839, 1079)
        Assert.True(ctrl.Tick(bounds, t0.AddMilliseconds(3100)));
        Assert.Single(setCalls);
        Assert.Equal(new Point(3839, 1079), setCalls[0]);

        // Subsequent ticks while parked must NOT spam SetCursorPos
        Assert.False(ctrl.Tick(bounds, t0.AddSeconds(10)));
        Assert.Single(setCalls);

        // Physical mouse moves externally -> resets idle timer, NEVER fights user!
        curPos = new Point(2200, 400);
        Assert.False(ctrl.Tick(bounds, t0.AddSeconds(11)));
        Assert.False(ctrl.Tick(bounds, t0.AddSeconds(13))); // only 2s since physical move
        Assert.Single(setCalls);

        // After full 3s stillness following physical move -> parks again
        Assert.True(ctrl.Tick(bounds, t0.AddSeconds(14.5)));
        Assert.Equal(2, setCalls.Count);

        // Disabling via WS `set_auto_hide_cursor` stops parking
        ctrl.SetEnabled(false, t0.AddSeconds(15));
        curPos = new Point(2100, 300);
        Assert.False(ctrl.Tick(bounds, t0.AddSeconds(25)));
        Assert.Equal(2, setCalls.Count);

        // Cursor on Monitor 1 (outside Monitor 2 bounds) is NEVER yanked
        ctrl.SetEnabled(true, t0.AddSeconds(26));
        curPos = new Point(500, 500);
        Assert.False(ctrl.Tick(bounds, t0.AddSeconds(35)));
        Assert.Equal(2, setCalls.Count);
    }

    [Fact]
    public void DeepDiveAudit_ExtendedVirtualKeys_FastBrowserTimeout_AndNewRegistryTools()
    {
        // InputService extended virtual key flags for media & navigation keys
        Assert.True(InputService.IsExtendedVirtualKey(0xB3)); // MEDIA_PLAY_PAUSE
        Assert.True(InputService.IsExtendedVirtualKey(0x25)); // LEFT
        Assert.True(InputService.IsExtendedVirtualKey(0x27)); // RIGHT
        Assert.True(InputService.IsExtendedVirtualKey(0x2E)); // DELETE
        Assert.False(InputService.IsExtendedVirtualKey((ushort)'F'));
        Assert.False(InputService.IsExtendedVirtualKey(0x20)); // SPACE

        // BrowserBridgeService enforces 2.8-3s ceiling for fast interactive media commands
        Assert.True(BrowserBridgeService.IsFastMediaCommand("player_control"));
        Assert.True(BrowserBridgeService.IsFastMediaCommand("skip_ad"));
        Assert.True(BrowserBridgeService.IsFastMediaCommand("click_element"));
        Assert.Equal(3000, BrowserBridgeService.ResolveEffectiveTimeoutMs("player_control", 9500));
        Assert.Equal(2800, BrowserBridgeService.ResolveEffectiveTimeoutMs("player_control", 2800));
        Assert.Equal(7500, BrowserBridgeService.ResolveEffectiveTimeoutMs("get_page_snapshot", 7500));

        // Tool registry includes switch_tab and cancel_sleep_timer
        var names = NaraToolRegistry.AllTools.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        Assert.Contains("switch_tab", names);
        Assert.Contains("cancel_sleep_timer", names);
    }

    [Fact]
    public async Task LiveTools_SwitchTab_SkipsPinnedByDefault_MatchesExplicitPinned_AndNeverAsksForUrl()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-v0192-tab-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.dpapi"));
            var bridge = new BrowserBridgeService(store) { ReconnectRetryWaitMs = 0 };
            var fakeWs = new FakeBridgeWebSocket(cmd =>
            {
                if (cmd.Command == "list_tabs")
                {
                    return new
                    {
                        ok = true,
                        tabs = new object[]
                        {
                            new { id = 10, index = 0, title = "WhatsApp", url = "https://web.whatsapp.com/", active = false, pinned = true, audible = false },
                            new { id = 20, index = 1, title = "Miruro TV - Anime", url = "https://www.miruro.tv/watch/1", active = true, pinned = false, audible = true },
                            new { id = 30, index = 2, title = "Lo-fi Beats - YouTube", url = "https://www.youtube.com/watch?v=1", active = false, pinned = false, audible = false }
                        }
                    };
                }
                if (cmd.Command == "switch_tab")
                {
                    return new { ok = true, message = "Switched tab." };
                }
                return new { ok = true };
            });

            using var wsCts = new CancellationTokenSource();
            var wsLoop = bridge.HandleExtensionWebSocketAsync(fakeWs, "Helium", wsCts.Token);

            using var switcher = new AudioOutputSwitcher();
            using var mixer = new AudioMixerService(switcher);
            using var discord = new DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            var proxy = new NaraLiveProxyService(
                store, mixer, new InputService(), new WindowManagerService(), discord,
                new ScreenshotService(), new FileTransferService(tempDir), bridge);

            // 1. Index 1 skips pinned WhatsApp and picks first unpinned tab (Miruro TV, id=20)
            using var idx1Args = JsonDocument.Parse("""{"index":1}""");
            var (ok1, msg1) = await proxy.ExecuteLiveToolAsync("switch_tab", idx1Args.RootElement, CancellationToken.None);
            Assert.True(ok1, msg1);
            var sw1 = fakeWs.SentPayloads.Last(p => p.Command == "switch_tab");
            Assert.Equal(20, sw1.Payload!.Value.GetProperty("tabId").GetInt32());
            Assert.False(sw1.Payload.Value.GetProperty("includePinned").GetBoolean());

            // 2. Direction "next" from Miruro (id=20) goes to YouTube (id=30), skipping pinned WhatsApp
            using var nextArgs = JsonDocument.Parse("""{"direction":"next"}""");
            var (ok2, msg2) = await proxy.ExecuteLiveToolAsync("switch_tab", nextArgs.RootElement, CancellationToken.None);
            Assert.True(ok2, msg2);
            var sw2 = fakeWs.SentPayloads.Last(p => p.Command == "switch_tab");
            Assert.Equal(30, sw2.Payload!.Value.GetProperty("tabId").GetInt32());

            // 3. Explicit query "whatsapp" DOES match pinned WhatsApp (id=10)!
            using var waArgs = JsonDocument.Parse("""{"query":"whatsapp"}""");
            var (ok3, msg3) = await proxy.ExecuteLiveToolAsync("switch_tab", waArgs.RootElement, CancellationToken.None);
            Assert.True(ok3, msg3);
            var sw3 = fakeWs.SentPayloads.Last(p => p.Command == "switch_tab");
            Assert.Equal(10, sw3.Payload!.Value.GetProperty("tabId").GetInt32());

            // 4. Missing tab query NEVER asks the user for a URL
            using var missArgs = JsonDocument.Parse("""{"query":"nonexistent-tab-xyz"}""");
            var (ok4, msg4) = await proxy.ExecuteLiveToolAsync("switch_tab", missArgs.RootElement, CancellationToken.None);
            Assert.False(ok4);
            Assert.DoesNotContain("url", msg4, StringComparison.OrdinalIgnoreCase);

            wsCts.Cancel();
            fakeWs.CloseInbound();
            try { await wsLoop; } catch { }
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public async Task LiveTools_OpenUrl_ReusesBlankTabViaExtension_WithReuseBlankTrue()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-v0192-open-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.dpapi"));
            var bridge = new BrowserBridgeService(store) { ReconnectRetryWaitMs = 0 };
            var fakeWs = new FakeBridgeWebSocket(cmd => new
            {
                ok = true,
                reused = true,
                url = "https://www.youtube.com/",
                message = "YouTube udah dibuka."
            });

            using var wsCts = new CancellationTokenSource();
            var wsLoop = bridge.HandleExtensionWebSocketAsync(fakeWs, "Helium", wsCts.Token);

            using var switcher = new AudioOutputSwitcher();
            using var mixer = new AudioMixerService(switcher);
            using var discord = new DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            var proxy = new NaraLiveProxyService(
                store, mixer, new InputService(), new WindowManagerService(), discord,
                new ScreenshotService(), new FileTransferService(tempDir), bridge);

            using var openArgs = JsonDocument.Parse("""{"url":"https://www.youtube.com/"}""");
            var (ok, msg) = await proxy.ExecuteLiveToolAsync("open_url", openArgs.RootElement, CancellationToken.None);
            Assert.True(ok, msg);

            var sent = Assert.Single(fakeWs.SentPayloads, p => p.Command == "open_url");
            Assert.Equal("https://www.youtube.com/", sent.Payload!.Value.GetProperty("url").GetString());
            Assert.True(sent.Payload.Value.GetProperty("reuseBlank").GetBoolean());

            wsCts.Cancel();
            fakeWs.CloseInbound();
            try { await wsLoop; } catch { }
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public async Task LiveTools_ClickOnScreenFullscreen_InterceptsAndNeverRoutesToVision()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-v0192-fs-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var store = new DpapiSecretStore(Path.Combine(tempDir, "secrets.dpapi"));
            var bridge = new BrowserBridgeService(store) { ReconnectRetryWaitMs = 0 };
            var fakeWs = new FakeBridgeWebSocket(cmd => new { ok = true, acted = true, message = "Fullscreen toggled." });

            using var wsCts = new CancellationTokenSource();
            var wsLoop = bridge.HandleExtensionWebSocketAsync(fakeWs, "Helium", wsCts.Token);

            using var switcher = new AudioOutputSwitcher();
            using var mixer = new AudioMixerService(switcher);
            using var discord = new DiscordIpcService(Path.Combine(tempDir, "discord.dpapi"));
            // Notice nara & touch are null — Vision CANNOT run; intercept MUST route to player_control("fullscreen") / F key!
            var proxy = new NaraLiveProxyService(
                store, mixer, new InputService(), new WindowManagerService(), discord,
                new ScreenshotService(), new FileTransferService(tempDir), bridge);

            using var fsArgs = JsonDocument.Parse("""{"target":"fullscreen"}""");
            var (ok, msg) = await proxy.ExecuteLiveToolAsync("click_on_screen", fsArgs.RootElement, CancellationToken.None);
            Assert.True(ok, msg);
            Assert.DoesNotContain("Vision", msg, StringComparison.OrdinalIgnoreCase);

            wsCts.Cancel();
            fakeWs.CloseInbound();
            try { await wsLoop; } catch { }
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    private sealed record CapturedBridgeCommand(string Command, JsonElement? Payload);

    private sealed class FakeBridgeWebSocket : WebSocket
    {
        private readonly Func<CapturedBridgeCommand, object> _responder;
        private readonly Channel<string> _inbound = Channel.CreateUnbounded<string>();
        private WebSocketState _state = WebSocketState.Open;

        public List<CapturedBridgeCommand> SentPayloads { get; } = new();

        public FakeBridgeWebSocket(Func<CapturedBridgeCommand, object> responder)
        {
            _responder = responder;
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
            JsonElement? payload = doc.RootElement.TryGetProperty("payload", out var pEl) && pEl.ValueKind != JsonValueKind.Null
                ? pEl.Clone()
                : null;

            var captured = new CapturedBridgeCommand(cmd, payload);
            SentPayloads.Add(captured);

            var respObj = _responder(captured);
            using var respDoc = JsonDocument.Parse(JsonSerializer.Serialize(respObj));
            var dict = new Dictionary<string, object?> { ["reqId"] = reqId };
            foreach (var prop in respDoc.RootElement.EnumerateObject())
            {
                dict[prop.Name] = prop.Value.Clone();
            }
            _inbound.Writer.TryWrite(JsonSerializer.Serialize(dict));
            return Task.CompletedTask;
        }
    }
}
