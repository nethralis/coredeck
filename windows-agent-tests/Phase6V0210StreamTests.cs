using System.Diagnostics;
using System.Drawing;
using System.Net;
using System.Net.NetworkInformation;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase6V0210StreamTests
{
    [Fact]
    public async Task LowLatencyH264FrameQueue_CreateForTransport_UsesGopAwareBoundedQueueAndSetsDroppingOnOverflow()
    {
        foreach (var transport in new[] { "lan", "usb" })
        {
            using var q = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport(transport);
            Assert.False(q.UsesLatestFrameChannel);
            Assert.InRange(q.Capacity, 4, 6);
            Assert.Equal(5, q.Capacity);

            var now = Stopwatch.GetTimestamp();
            var idr1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x67, 0x01 };
            var p1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x11 };
            var p2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x12 };
            var p3 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x13 };
            var p4 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x14 };
            var p5Overflow = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x15 };
            var p6WhileDropping = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x16 };
            var idr2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x65, 0x02 };

            // Fill 5 frames (IDR + 4 P-frames): absorbed cleanly with zero drops
            Assert.Equal(0, q.Enqueue(idr1, true, now));
            Assert.Equal(0, q.Enqueue(p1, false, now));
            Assert.Equal(0, q.Enqueue(p2, false, now));
            Assert.Equal(0, q.Enqueue(p3, false, now));
            Assert.Equal(0, q.Enqueue(p4, false, now));
            Assert.False(q.IsDroppingUntilKeyFrame);

            // 6th frame triggers overflow: drops stalled GOP + incoming P-frame and gates until next IDR
            var droppedOnOverflow = q.Enqueue(p5Overflow, false, now);
            Assert.Equal(6, droppedOnOverflow);
            Assert.True(q.IsDroppingUntilKeyFrame);

            // Subsequent P-frames are rejected cleanly (zero datamosh!)
            Assert.Equal(1, q.Enqueue(p6WhileDropping, false, now));
            Assert.True(q.IsDroppingUntilKeyFrame);

            // Next IDR resets GOP gate and is delivered immediately
            Assert.Equal(0, q.Enqueue(idr2, true, now));
            Assert.False(q.IsDroppingUntilKeyFrame);

            var next = await q.DequeueAsync(CancellationToken.None);
            Assert.NotNull(next);
            Assert.True(next!.Value.IsKeyFrame);
            Assert.Equal(idr2, next.Value.Data);
        }
    }

    [Fact]
    public async Task LowLatencyH264FrameQueue_NeverOverwritesUnreadIdrWithPFrame_AndPreservesTransitionHelpers()
    {
        // Even with capacity 1 and legacy useDropOldestChannel: true, an unread IDR MUST NEVER be overwritten by a P-frame
        using var q = new IntelQsvStreamRunner.LowLatencyH264FrameQueue(
            maxBufferedFrames: 1,
            maxFrameAgeMs: 250.0,
            useDropOldestChannel: true);

        Assert.False(q.UsesLatestFrameChannel);
        Assert.Equal(1, q.Capacity);

        var now = Stopwatch.GetTimestamp();
        var unreadIdr = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x67, 0xAA };
        var p1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0xBB };
        var p2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0xCC };

        Assert.Equal(0, q.Enqueue(unreadIdr, true, now));
        Assert.Equal(1, q.Enqueue(p1, false, now)); // P1 rejected; unread IDR preserved & drop gate engaged
        Assert.True(q.IsDroppingUntilKeyFrame);
        Assert.Equal(1, q.Enqueue(p2, false, now)); // P2 rejected while gated

        var delivered = await q.DequeueAsync(CancellationToken.None);
        Assert.NotNull(delivered);
        Assert.True(delivered!.Value.IsKeyFrame);
        Assert.Equal(unreadIdr, delivered.Value.Data);

        // DropToNextKeyFrame + ResetForStreamTransition keep working cleanly
        q.DropToNextKeyFrame();
        Assert.True(q.IsDroppingUntilKeyFrame);
        Assert.Equal(1, q.Enqueue(p1, false, now));

        q.ResetForStreamTransition();
        Assert.False(q.IsDroppingUntilKeyFrame);

        var freshIdr = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x65, 0xDD };
        Assert.Equal(0, q.Enqueue(freshIdr, true, now));
        var afterReset = await q.DequeueAsync(CancellationToken.None);
        Assert.NotNull(afterReset);
        Assert.True(afterReset!.Value.IsKeyFrame);
        Assert.Equal(freshIdr, afterReset.Value.Data);
    }

    [Fact]
    public void BuildH264DdaZeroCopyQsvArgs_UsesZeroCopyVppQsv_PreservesAntiFlickerLanAndUsb_AndStaysD3ColdSafe()
    {
        var lanProfile = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);
        Assert.Equal(8250, lanProfile.MaxRateKbps);   // 1.5x anti-flicker preserved
        Assert.Equal(11000, lanProfile.BufSizeKbps);  // 2x anti-flicker preserved
        Assert.Equal(30, lanProfile.Gop);

        var zeroCopyLan = IntelQsvStreamRunner.BuildH264DdaZeroCopyQsvArgs(
            intelAdapterIndex: 0,
            ddaOutputIndex: 1,
            monitorBounds: new Rectangle(0, 0, 1920, 1080),
            targetWidth: 1600,
            targetHeight: 900,
            fps: lanProfile.Fps,
            bitrateKbps: lanProfile.BitrateKbps,
            maxRateKbps: lanProfile.MaxRateKbps,
            bufSizeKbps: lanProfile.BufSizeKbps,
            gop: lanProfile.Gop,
            qvbrQuality: lanProfile.QvbrQuality,
            transport: "lan");

        Assert.Contains("ddagrab=output_idx=1:framerate=30:draw_mouse=1,hwmap=mode=direct:derive_device=qsv,format=qsv,vpp_qsv=w=1600:h=900:format=nv12:out_range=tv:out_color_matrix=bt709", zeroCopyLan);
        Assert.Contains("-c:v h264_qsv", zeroCopyLan);
        Assert.Contains("-g 30", zeroCopyLan);
        Assert.Contains("-maxrate 8250k -bufsize 11000k", zeroCopyLan);
        Assert.DoesNotContain("hwdownload", zeroCopyLan, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("hwupload", zeroCopyLan, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("scale=", zeroCopyLan, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("cuda", zeroCopyLan, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("nvenc", zeroCopyLan, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("-low_delay_brc", zeroCopyLan, StringComparison.OrdinalIgnoreCase);

        // USB Turbo 60fps uses smooth zero-flicker 1.0x VBV + 1.0s GOP (60 at 60fps)
        var usbTurbo = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: true, targetWidth: 1920);
        Assert.Equal(60, usbTurbo.Fps);
        Assert.Equal(12000, usbTurbo.BufSizeKbps);
        Assert.Equal(15000, usbTurbo.MaxRateKbps);
        Assert.Equal(60, usbTurbo.Gop);

        var zeroCopyUsb = IntelQsvStreamRunner.BuildH264DdaZeroCopyQsvArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1920, 1080,
            usbTurbo.Fps, usbTurbo.BitrateKbps, usbTurbo.MaxRateKbps, usbTurbo.BufSizeKbps, usbTurbo.Gop, usbTurbo.QvbrQuality, "usb");
        Assert.DoesNotContain("-low_delay_brc", zeroCopyUsb, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("vpp_qsv=w=1920:h=1080:format=nv12:out_range=tv:out_color_matrix=bt709", zeroCopyUsb);

        // Gaming CPU priority guard: Normal during gaming, AboveNormal when not gaming
        Assert.Equal(ProcessPriorityClass.Normal, IntelQsvStreamRunner.ResolveFfmpegProcessPriority(gamingActive: true));
        Assert.Equal(ProcessPriorityClass.AboveNormal, IntelQsvStreamRunner.ResolveFfmpegProcessPriority(gamingActive: false));
    }

    [Fact]
    public void ResolveDynamicRttProfile_StrictlyLocksUserResolutionAndBitrate_EvenOnPingSpikes()
    {
        // Normal LAN 900p 30fps
        var lanLow = IntelQsvStreamRunner.ResolveDynamicRttProfile(
            rttMs: 14, requestedFps: 30, requestedBitrateKbps: 5500, transport: "lan", turboNvenc: false, requestedMaxWidth: 1600);
        Assert.False(lanLow.IsSteppedDown);
        Assert.Equal(1600, lanLow.TargetMaxWidth);
        Assert.Equal(30, lanLow.TargetFps);
        Assert.Equal(5500, lanLow.TargetBitrateKbps);

        // USB Turbo 60fps stays locked (1.0x non-choking VBV + 1.0s GOP)
        var usbBoundary = IntelQsvStreamRunner.ResolveDynamicRttProfile(
            rttMs: 35, requestedFps: 60, requestedBitrateKbps: 12000, transport: "usb", turboNvenc: true, requestedMaxWidth: 1920);
        Assert.False(usbBoundary.IsSteppedDown);
        Assert.Equal(1920, usbBoundary.TargetMaxWidth);
        Assert.Equal(60, usbBoundary.TargetFps);
        Assert.Equal(12000, usbBoundary.EncodingProfile.BufSizeKbps);
        Assert.Equal(60, usbBoundary.EncodingProfile.Gop);

        // High RTT spikes (55ms / 110ms / 180ms) MUST NEVER auto step-down 900p -> 720p or alter bitrate/FPS!
        foreach (var spikeRtt in new[] { 55, 110, 180 })
        {
            var locked = IntelQsvStreamRunner.ResolveDynamicRttProfile(
                rttMs: spikeRtt, requestedFps: 30, requestedBitrateKbps: 5500, transport: "lan", turboNvenc: false, requestedMaxWidth: 1600);
            Assert.False(locked.IsSteppedDown);
            Assert.Equal("locked_user_profile", locked.Tier);
            Assert.Equal(1600, locked.TargetMaxWidth);
            Assert.Equal(30, locked.TargetFps);
            Assert.Equal(5500, locked.TargetBitrateKbps);
        }
    }

    [Fact]
    public void AutomationsService_HangDetector_Requires15sConsecutive_ResetsOnResponse_AndSuppressesDuringGaming()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck_v0210_auto_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var db = new AppDbStore(Path.Combine(tempDir, "auto.db"));
            using var audio = new AudioMixerService(new AudioOutputSwitcher());
            var windows = new WindowManagerService();
            var input = new InputService();
            var files = new FileTransferService(tempDir);
            using var svc = new AutomationsService(db, audio, windows, input, files);

            var notepad = new WindowItemInfo(1001, 4242, "Untitled - Notepad", "notepad", false, false, false, null);
            var wuwa = new WindowItemInfo(2002, 7777, "Wuthering Waves", "Client-Win64-Shipping", false, false, false, null);
            var t0 = new DateTimeOffset(2026, 12, 29, 12, 0, 0, TimeSpan.Zero);

            // 1. 5 consecutive hung ticks (12.5s) MUST NOT emit alert
            for (int tick = 0; tick < 5; tick++)
            {
                var alerts = svc.EvaluateHangDetectorTick(
                    new[] { notepad },
                    _ => true,
                    t0.AddSeconds(tick * 2.5),
                    isGameActiveOverride: false);
                Assert.Empty(alerts);
            }

            // 2. Window responds on tick 6 -> resets counter immediately
            var recovered = svc.EvaluateHangDetectorTick(
                new[] { notepad },
                _ => false,
                t0.AddSeconds(12.5),
                isGameActiveOverride: false);
            Assert.Empty(recovered);

            // 3. Another 5 consecutive hung ticks -> STILL no alert because counter was reset!
            for (int tick = 0; tick < 5; tick++)
            {
                var alerts = svc.EvaluateHangDetectorTick(
                    new[] { notepad },
                    _ => true,
                    t0.AddSeconds(15.0 + tick * 2.5),
                    isGameActiveOverride: false);
                Assert.Empty(alerts);
            }

            // 4. 6th consecutive hung tick (15s) -> emits exactly 1 alert!
            var fired = svc.EvaluateHangDetectorTick(
                new[] { notepad },
                _ => true,
                t0.AddSeconds(27.5),
                isGameActiveOverride: false);
            Assert.Single(fired);
            Assert.Equal(4242, fired[0].Pid);

            // 5. Known game process (Client-Win64-Shipping / WuWa) NEVER alerts even after 10 hung ticks!
            for (int tick = 0; tick < 10; tick++)
            {
                var gameAlerts = svc.EvaluateHangDetectorTick(
                    new[] { wuwa },
                    _ => true,
                    t0.AddSeconds(100 + tick * 2.5),
                    isGameActiveOverride: false);
                Assert.Empty(gameAlerts);
            }

            // 6. While any game is active (GamingCompanionService.IsGameActive() == true), hang detector pauses completely
            var chrome = new WindowItemInfo(3003, 9999, "Chrome", "chrome", false, false, false, null);
            for (int tick = 0; tick < 10; tick++)
            {
                var suppressed = svc.EvaluateHangDetectorTick(
                    new[] { chrome },
                    _ => true,
                    t0.AddSeconds(200 + tick * 2.5),
                    isGameActiveOverride: true);
                Assert.Empty(suppressed);
            }
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task GamingCompanionService_DetectsKnownGames_AndSkipsTextInputDiskLogWhenActive()
    {
        Assert.True(GamingCompanionService.IsKnownGameProcess("Client-Win64-Shipping"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("Client-Win64-Shipping.exe"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("GenshinImpact"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("StarRail"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("ZenlessZoneZero"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("WutheringWaves"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("Valorant-Win64-Shipping"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("cs2"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("dota2"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("eldenring"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("Cyberpunk2077"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("GTA5"));
        Assert.True(GamingCompanionService.IsKnownGameProcess("CustomGame-Win64-Shipping"));

        Assert.False(GamingCompanionService.IsKnownGameProcess("chrome"));
        Assert.False(GamingCompanionService.IsKnownGameProcess("Code"));
        Assert.False(GamingCompanionService.IsKnownGameProcess("notepad"));
        Assert.False(GamingCompanionService.IsKnownGameProcess("explorer"));
        Assert.False(GamingCompanionService.IsKnownGameProcess(null));

        var evalGame = GamingCompanionService.EvaluateForeground("Client-Win64-Shipping", isFullscreenD3d: false);
        Assert.True(evalGame.IsGameActive);
        Assert.True(evalGame.SuppressBackgroundPolling);
        Assert.Equal("Client-Win64-Shipping", evalGame.ActiveGameProcessName);

        var evalD3d = GamingCompanionService.EvaluateForeground("SomeIndieGame", isFullscreenD3d: true);
        Assert.True(evalD3d.IsGameActive);
        Assert.True(evalD3d.IsFullscreenD3d);
        Assert.Equal("SomeIndieGame", evalD3d.ActiveGameProcessName);

        var evalDesktop = GamingCompanionService.EvaluateForeground("Code", isFullscreenD3d: false);
        Assert.False(evalDesktop.IsGameActive);
        Assert.False(evalDesktop.SuppressBackgroundPolling);
        Assert.Null(evalDesktop.ActiveGameProcessName);

        // Verify TextInputDetector skips keyboard_auto.log disk writes while game is active
        var tempLog = Path.Combine(Path.GetTempPath(), $"coredeck_kb_game_{Guid.NewGuid():N}.log");
        try
        {
            GamingCompanionService.SetTestOverride(isGameActive: true, gameProcessName: "WutheringWaves");
            Assert.True(GamingCompanionService.IsGameActive());
            Assert.Equal("WutheringWaves", GamingCompanionService.GetActiveGameProcessName());
            Assert.True(GamingCompanionService.ShouldSuppressBackgroundPolling());

            var resDuringGame = await TextInputDetector.DetectTextInputAsync(
                isIBeamProbe: () => true,
                uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null),
                caretProbe: () => false,
                delayMs: 0,
                writeLog: true,
                ct: CancellationToken.None,
                logPathOverride: tempLog);

            Assert.True(resDuringGame.IsTextInput);
            Assert.False(File.Exists(tempLog));

            // Once game exits, disk logging resumes normally
            GamingCompanionService.SetTestOverride(isGameActive: false);
            var resAfterGame = await TextInputDetector.DetectTextInputAsync(
                isIBeamProbe: () => true,
                uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null),
                caretProbe: () => false,
                delayMs: 0,
                writeLog: true,
                ct: CancellationToken.None,
                logPathOverride: tempLog);

            Assert.True(resAfterGame.IsTextInput);
            Assert.True(File.Exists(tempLog));
        }
        finally
        {
            GamingCompanionService.SetTestOverride(null);
            try { if (File.Exists(tempLog)) File.Delete(tempLog); } catch { }
        }
    }

    [Fact]
    public void NetworkInterfaceHelper_AllowsTailscaleWintunCgnat_AndPrioritizesLanFirst()
    {
        // CGNAT 100.64.0.0/10 validation
        Assert.True(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("100.64.0.1")));
        Assert.True(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("100.92.14.5")));
        Assert.True(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("100.127.255.254")));
        Assert.False(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("100.63.255.255")));
        Assert.False(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("100.128.0.1")));
        Assert.False(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("192.168.1.24")));
        Assert.False(NetworkInterfaceHelper.IsTailscaleIpv4(IPAddress.Parse("10.8.0.2")));
        Assert.False(NetworkInterfaceHelper.IsTailscaleIpv4(null));

        var candidates = new[]
        {
            // Tailscale listed FIRST and even with gateway -> LAN MUST still be prioritized at index 0!
            new NetworkAdapterCandidate("Tailscale", "Wintun Userspace Tunnel", NetworkInterfaceType.Tunnel, OperationalStatus.Up, true, new[] { IPAddress.Parse("100.92.14.5") }),
            // Non-Tailscale Wintun VPN (10.8.0.2) -> MUST stay filtered out
            new NetworkAdapterCandidate("WireGuard", "Wintun Userspace Tunnel", NetworkInterfaceType.Tunnel, OperationalStatus.Up, false, new[] { IPAddress.Parse("10.8.0.2") }),
            // WSL virtual adapter -> MUST stay filtered out
            new NetworkAdapterCandidate("vEthernet (WSL)", "Hyper-V Virtual Ethernet Adapter", NetworkInterfaceType.Ethernet, OperationalStatus.Up, false, new[] { IPAddress.Parse("172.25.16.1") }),
            // Active Wi-Fi LAN -> MUST be index 0
            new NetworkAdapterCandidate("Wi-Fi", "Intel(R) Wi-Fi 6 AX201", NetworkInterfaceType.Wireless80211, OperationalStatus.Up, true, new[] { IPAddress.Parse("192.168.1.24") }),
        };

        var active = NetworkInterfaceHelper.FilterActiveIpv4Addresses(candidates);
        Assert.Equal(2, active.Count);
        Assert.Equal("192.168.1.24", active[0]);
        Assert.Equal("100.92.14.5", active[1]);

        Assert.Equal("100.92.14.5", NetworkInterfaceHelper.GetTailscaleIpv4Address(candidates));
        Assert.Null(NetworkInterfaceHelper.GetTailscaleIpv4Address(candidates.Skip(1)));
    }

    [Fact]
    public async Task SecondScreenService_ScheduleRestoreInternalWithGrace_CancelsOnReconnect_AndExecutesAfterGrace()
    {
        Assert.InRange(SecondScreenService.DefaultReconnectGracePeriod.TotalSeconds, 12.0, 15.0);

        // 1. Reconnect within grace cancels pending restore -> restoreAction NEVER runs
        int cancelTestCalls = 0;
        var cancelledTask = SecondScreenService.ScheduleRestoreInternalWithGrace(
            autoExtendedByStream: true,
            grace: TimeSpan.FromMilliseconds(300),
            restoreAction: _ => { Interlocked.Increment(ref cancelTestCalls); return true; });

        Assert.True(SecondScreenService.HasPendingInternalRestore);
        Assert.True(SecondScreenService.CancelPendingInternalRestore());
        Assert.False(SecondScreenService.HasPendingInternalRestore);

        var cancelResult = await cancelledTask;
        Assert.False(cancelResult);
        Assert.Equal(0, cancelTestCalls);

        // 2. No reconnect within grace -> restoreAction executes cleanly once with autoExtendedByStream flag
        bool? observedAutoExtend = null;
        int execCalls = 0;
        var execTask = SecondScreenService.ScheduleRestoreInternalWithGrace(
            autoExtendedByStream: true,
            grace: TimeSpan.FromMilliseconds(60),
            restoreAction: autoExt =>
            {
                observedAutoExtend = autoExt;
                Interlocked.Increment(ref execCalls);
                return true;
            });

        var execResult = await execTask;
        Assert.True(execResult);
        Assert.Equal(1, execCalls);
        Assert.True(observedAutoExtend);
        Assert.False(SecondScreenService.HasPendingInternalRestore);
    }

    [Fact]
    public void NaraLiveProxyService_PlayerControlLayer4_EscalatesToVisionWhenDomFindsNoPlayer()
    {
        using var noDomPlayer = System.Text.Json.JsonDocument.Parse("""{"acted":false,"layer":4,"needsVisionFallback":true,"rect":null}""");
        Assert.True(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("play", noDomPlayer.RootElement));
        Assert.True(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("toggle_play", noDomPlayer.RootElement));
        Assert.False(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("pause", noDomPlayer.RootElement));

        using var actedOk = System.Text.Json.JsonDocument.Parse("""{"acted":true,"layer":3,"kind":"geometric_play"}""");
        Assert.False(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("play", actedOk.RootElement));

        using var iframeRect = System.Text.Json.JsonDocument.Parse("""{"acted":false,"needsTrustedClick":true,"kind":"iframe","rect":{"nx":0.5,"ny":0.45}}""");
        Assert.False(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("play", iframeRect.RootElement));

        using var adCountdown = System.Text.Json.JsonDocument.Parse("""{"acted":false,"adCountdown":"5s"}""");
        Assert.False(NaraLiveProxyService.ShouldEscalatePlayerControlToVision("play", adCountdown.RootElement));
    }

    [Fact]
    public void BuildH264DdaVppQsvArgs_UsesHardwareVppWithOutRangeTv_Gop60_NoLowDelayBrc_AndStaysD3ColdSafe()
    {
        var usbQsv60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: false, targetWidth: 1920);
        Assert.Equal(60, usbQsv60.Gop);
        Assert.Equal(15000, usbQsv60.BufSizeKbps);
        Assert.Equal(16200, usbQsv60.MaxRateKbps);

        var args = IntelQsvStreamRunner.BuildH264DdaVppQsvArgs(
            intelAdapterIndex: 0,
            ddaOutputIndex: 0,
            monitorBounds: new Rectangle(0, 0, 1920, 1080),
            targetWidth: 1920,
            targetHeight: 1080,
            fps: usbQsv60.Fps,
            bitrateKbps: usbQsv60.BitrateKbps,
            maxRateKbps: usbQsv60.MaxRateKbps,
            bufSizeKbps: usbQsv60.BufSizeKbps,
            gop: usbQsv60.Gop,
            qvbrQuality: usbQsv60.QvbrQuality,
            transport: "usb");

        Assert.Contains("hwupload=extra_hw_frames=8,vpp_qsv=w=1920:h=1080:format=nv12:out_range=tv:out_color_matrix=bt709", args);
        Assert.Contains("-c:v h264_qsv", args);
        Assert.Contains("-g 60", args);
        Assert.DoesNotContain("-low_delay_brc", args, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("scale=", args, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("cuda", args, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("nvenc", args, StringComparison.OrdinalIgnoreCase);
    }
}
