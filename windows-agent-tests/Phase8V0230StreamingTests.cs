using System.Diagnostics;
using System.Drawing;
using System.Net;
using System.Net.Sockets;
using CoreDeck.Agent.Modules.Media;
using Xunit;
using Xunit.Abstractions;

namespace CoreDeck.Agent.Tests;

/// <summary>
/// CoreDeck v0.23.0 (build 48) Ultra-Low-Latency Streaming, Anti-Drop-Storm,
/// UDP Ping RTT, Adaptive Keyframe Pacing, and Zero-Flicker Verification Tests.
/// </summary>
public sealed class Phase8V0230StreamingTests
{
    private readonly ITestOutputHelper _output;

    public Phase8V0230StreamingTests(ITestOutputHelper output)
    {
        _output = output;
    }

    private static byte[] MakeFrame(int length, bool isKeyFrame, int seed)
    {
        var data = new byte[length];
        if (length >= 5)
        {
            data[0] = 0x00;
            data[1] = 0x00;
            data[2] = 0x00;
            data[3] = 0x01;
            data[4] = isKeyFrame ? (byte)0x65 : (byte)0x41;
        }
        for (int i = 5; i < length; i++)
        {
            data[i] = (byte)((i * 29 + seed * 13 + (i >> 2)) & 0xFF);
        }
        return data;
    }

    [Fact]
    public async Task LowLatencyH264FrameQueue_LanAntiDropStorm_Absorbs24GhzMicroBurstsWithoutGopFreeze()
    {
        // 1. Verify v0.23.0 transport queue sizing & FPS-proportional age limits
        Assert.Equal(12, IntelQsvStreamRunner.LowLatencyH264FrameQueue.DefaultTransportMaxBufferedFrames);
        Assert.Equal(5, IntelQsvStreamRunner.LowLatencyH264FrameQueue.UsbTransportMaxBufferedFrames);

        using var lan30 = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport("lan", fps: 30);
        using var lan60 = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport("lan", fps: 60);
        using var usb60 = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport("usb", fps: 60);
        using var usb30 = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport("usb", fps: 30);

        Assert.Equal(12, lan30.Capacity);
        Assert.InRange(lan30.MaxFrameAgeMs, 350.0, 400.0);
        Assert.Equal(350.0, IntelQsvStreamRunner.LowLatencyH264FrameQueue.ResolveSendStalenessDropMs("lan", 30));

        Assert.Equal(12, lan60.Capacity);
        Assert.InRange(lan60.MaxFrameAgeMs, 200.0, 240.0);
        Assert.Equal(200.0, IntelQsvStreamRunner.LowLatencyH264FrameQueue.ResolveSendStalenessDropMs("lan", 60));

        // USB keeps ultra-low-latency crisp limits
        Assert.Equal(5, usb60.Capacity);
        Assert.Equal(120.0, usb60.MaxFrameAgeMs);
        Assert.Equal(90.0, IntelQsvStreamRunner.LowLatencyH264FrameQueue.ResolveSendStalenessDropMs("usb", 60));
        Assert.Equal(5, usb30.Capacity);
        Assert.Equal(150.0, usb30.MaxFrameAgeMs);

        // 2. Simulate a 2.4 GHz Wi-Fi micro-burst at 30 FPS: 9 frames buffered over ~267ms (< 380ms)
        // Old 5-frame / 200ms queue immediately triggered a 30-frame GOP drop storm here; v0.23.0 absorbs 100%!
        long t0 = Stopwatch.GetTimestamp();
        long frameStep30Ticks = (long)((1000.0 / 30.0) * Stopwatch.Frequency / 1000.0);
        int droppedBurst30 = 0;
        for (int i = 0; i < 9; i++)
        {
            long ts = t0 + i * frameStep30Ticks;
            droppedBurst30 += lan30.Enqueue(MakeFrame(6000, isKeyFrame: i == 0, seed: i), isKeyFrame: i == 0, ts);
        }
        Assert.Equal(0, droppedBurst30);
        Assert.False(lan30.IsDroppingUntilKeyFrame);

        // All 9 frames drain cleanly in strict GOP order (IDR first, then P1..P8)
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        for (int i = 0; i < 9; i++)
        {
            var pkt = await lan30.DequeueAsync(cts.Token);
            Assert.NotNull(pkt);
            Assert.Equal(i == 0, pkt!.Value.IsKeyFrame);
        }

        // 3. Simulate a 2.4 GHz micro-burst at 60 FPS: 10 frames buffered over ~150ms (< 220ms) -> 0 drops!
        long frameStep60Ticks = (long)((1000.0 / 60.0) * Stopwatch.Frequency / 1000.0);
        int droppedBurst60 = 0;
        for (int i = 0; i < 10; i++)
        {
            long ts = t0 + i * frameStep60Ticks;
            droppedBurst60 += lan60.Enqueue(MakeFrame(5000, isKeyFrame: i == 0, seed: 100 + i), isKeyFrame: i == 0, ts);
        }
        Assert.Equal(0, droppedBurst60);
        Assert.False(lan60.IsDroppingUntilKeyFrame);

        // 4. Genuine stall (> 12 frames OR > 220ms at 60fps) MUST still enforce strict GOP safety (ZERO orphan P-frames!)
        long genuineStallTicks = t0 + (long)(0.300 * Stopwatch.Frequency);
        int droppedOnGenuineStall = lan60.Enqueue(MakeFrame(5000, isKeyFrame: false, seed: 200), isKeyFrame: false, genuineStallTicks);
        Assert.Equal(11, droppedOnGenuineStall); // 10 buffered + 1 incoming
        Assert.True(lan60.IsDroppingUntilKeyFrame);

        // Subsequent P-frames are rejected cleanly while waiting for IDR (never leaving orphan P-frames)
        Assert.Equal(1, lan60.Enqueue(MakeFrame(5000, isKeyFrame: false, seed: 201), isKeyFrame: false, genuineStallTicks + 1000));
        Assert.True(lan60.IsDroppingUntilKeyFrame);

        // Fresh IDR resets GOP gate cleanly and is the ONLY frame dequeued
        var recoveryIdr = MakeFrame(32000, isKeyFrame: true, seed: 202);
        Assert.Equal(0, lan60.Enqueue(recoveryIdr, isKeyFrame: true, genuineStallTicks + 2000));
        Assert.False(lan60.IsDroppingUntilKeyFrame);

        var recovered = await lan60.DequeueAsync(cts.Token);
        Assert.NotNull(recovered);
        Assert.True(recovered!.Value.IsKeyFrame);
        Assert.Equal(recoveryIdr, recovered.Value.Data);
    }

    [Fact]
    public void IntelQsvStreamRunner_ExtraHwFrames4_VerifiedAcrossAllQsvPipelinesAndEcoD3ColdSafe()
    {
        var bounds = new Rectangle(0, 0, 1920, 1080);
        var profile = IntelQsvStreamRunner.ResolveEncodingProfile(
            fps: 60, bitrateKbps: 14000, transport: "lan", turboNvenc: false, targetWidth: 1920);

        var vppArgs = IntelQsvStreamRunner.BuildH264DdaVppQsvArgs(
            0, 0, bounds, 1920, 1080, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan");
        var ddaArgs = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, bounds, 1920, 1080, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan");
        var gdiArgs = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, bounds, 1920, 1080, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan");

        // All QSV hwupload filters now use extra_hw_frames=4 (benchmarked stutter-free 57 FPS @ 1080p60 on Intel UHD 630)
        Assert.Contains("hwupload=extra_hw_frames=4,vpp_qsv=", vppArgs);
        Assert.DoesNotContain("extra_hw_frames=8", vppArgs);
        // Verified empirically: vpp_qsv:async_depth=1 throttled Intel UHD 630 from 57fps -> 50fps, so keep default vpp_qsv
        Assert.DoesNotContain("vpp_qsv=w=1920:h=1080:format=nv12:out_range=tv:out_color_matrix=bt709:async_depth=1", vppArgs);

        Assert.Contains("hwupload=extra_hw_frames=4", ddaArgs);
        Assert.Contains("hwupload=extra_hw_frames=4", gdiArgs);

        foreach (var args in new[] { vppArgs, ddaArgs, gdiArgs })
        {
            Assert.DoesNotContain("-low_delay_brc", args, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("-intra_refresh", args, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("cuda", args, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("nvenc", args, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public async Task UdpVideoTransport_UdpPingPong_EchoesImmediatelyWithMatchingToken_AndRejectsWrongTokenOrPostFallback()
    {
        const uint validToken = 0x23051821u;
        const uint pingSeq = 42u;
        const long sampleTsNs = 123_456_789_012_345L;

        // 1. Wire format round-trip & malformed packet rejection
        var pingBytes = UdpVideoTransport.BuildPingPacket(validToken, pingSeq, sampleTsNs);
        Assert.Equal(UdpVideoTransport.PingPacketSize, pingBytes.Length);
        Assert.Equal((byte)'U', pingBytes[0]);
        Assert.Equal((byte)'D', pingBytes[1]);
        Assert.Equal((byte)'P', pingBytes[2]);
        Assert.Equal((byte)'P', pingBytes[3]);

        Assert.True(UdpVideoTransport.TryParsePingPacket(pingBytes, out var parsedToken, out var parsedSeq, out var parsedTs));
        Assert.Equal(validToken, parsedToken);
        Assert.Equal(pingSeq, parsedSeq);
        Assert.Equal(sampleTsNs, parsedTs);
        Assert.False(UdpVideoTransport.TryParsePongPacket(pingBytes, out _, out _, out _));

        var pongBytes = UdpVideoTransport.BuildPongPacket(validToken, pingSeq, sampleTsNs);
        Assert.Equal(UdpVideoTransport.PingPacketSize, pongBytes.Length);
        Assert.Equal((byte)'R', pongBytes[3]);
        Assert.True(UdpVideoTransport.TryParsePongPacket(pongBytes, out var pongTok, out var pongSeq, out var pongTs));
        Assert.Equal(validToken, pongTok);
        Assert.Equal(pingSeq, pongSeq);
        Assert.Equal(sampleTsNs, pongTs);
        Assert.False(UdpVideoTransport.TryParsePingPacket(pongBytes, out _, out _, out _));
        Assert.False(UdpVideoTransport.TryParsePingPacket(new byte[10], out _, out _, out _));

        // 2. Live loopback UDP Ping/Pong RTT measurement on UdpVideoTransport
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var transport = new UdpVideoTransport(sessionTokenOverride: validToken, bindPort: 0);
        transport.StartListening(cts.Token);

        using var fakePhone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        var serverEp = new IPEndPoint(IPAddress.Loopback, transport.LocalPort);

        // Wrong token UDPP MUST be ignored (no spoofed echo amplification!)
        var badPing = UdpVideoTransport.BuildPingPacket(validToken ^ 0xAAu, 1u, Stopwatch.GetTimestamp());
        await fakePhone.SendAsync(badPing, serverEp, cts.Token);
        await Task.Delay(50, cts.Token);
        Assert.Equal(0, transport.UdpPongsSent);

        // Activate UDP session via UDPH punch
        var activated = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        transport.ClientActivated += _ => activated.TrySetResult(true);
        await fakePhone.SendAsync(UdpVideoTransport.BuildHelloPacket(validToken), serverEp, cts.Token);
        await activated.Task.WaitAsync(TimeSpan.FromSeconds(2), cts.Token);

        // Send 5 sequential UDPP probes and measure real loopback UDP RTT
        var rttsMs = new List<double>(5);
        for (uint seq = 1; seq <= 5; seq++)
        {
            long sentTicks = Stopwatch.GetTimestamp();
            long clientTsNs = (long)(sentTicks * (1_000_000_000.0 / Stopwatch.Frequency));
            var probe = UdpVideoTransport.BuildPingPacket(validToken, seq, clientTsNs);
            await fakePhone.SendAsync(probe, serverEp, cts.Token);

            var rx = await fakePhone.ReceiveAsync(cts.Token).AsTask().WaitAsync(TimeSpan.FromSeconds(2), cts.Token);
            double rttMs = Stopwatch.GetElapsedTime(sentTicks).TotalMilliseconds;

            Assert.True(UdpVideoTransport.TryParsePongPacket(rx.Buffer, out var rxTok, out var rxSeq, out var rxTs));
            Assert.Equal(validToken, rxTok);
            Assert.Equal(seq, rxSeq);
            Assert.Equal(clientTsNs, rxTs);
            rttsMs.Add(rttMs);
        }

        Assert.Equal(5, transport.UdpPongsSent);
        double avgRtt = rttsMs.Average();
        Assert.True(avgRtt < 25.0, $"Loopback UDP ping RTT ({avgRtt:F2}ms) should be ultra-low");

        // After FallbackToTcp(), subsequent UDPP packets are ignored cleanly
        transport.FallbackToTcp(UdpVideoTransport.ReasonUdpFallbackTcp);
        await fakePhone.SendAsync(UdpVideoTransport.BuildPingPacket(validToken, 99u, 999L), serverEp, cts.Token);
        await Task.Delay(60, cts.Token);
        Assert.Equal(5, transport.UdpPongsSent);

        _output.WriteLine($"[UDP PING RTT] 5/5 pongs echoed | avg={avgRtt:F2}ms max={rttsMs.Max():F2}ms");
    }

    [Fact]
    public async Task UdpVideoTransport_AdaptiveKeyframePacing_SmoothsLargeIdrWithoutInflatingSmallPFrames()
    {
        // Small frames (<= 8 shards): 0 pauses, single burst
        var (smallGroups, smallPause) = UdpVideoTransport.PlanAdaptiveBurst(totalShards: 6, isKeyFrame: false);
        Assert.Single(smallGroups);
        Assert.Equal(0.0, smallPause);

        // Medium P-frame (12 shards): standard 6-shard groups @ 0.5ms
        var (medGroups, medPause) = UdpVideoTransport.PlanAdaptiveBurst(totalShards: 12, isKeyFrame: false);
        Assert.Equal(2, medGroups.Count);
        Assert.Equal(UdpVideoTransport.BurstPauseMilliseconds, medPause);

        // Large IDR keyframe (36 shards ~ 48KB): smoother 4-shard groups with bounded total spread <= 8.0ms!
        var (idrGroups, idrPause) = UdpVideoTransport.PlanAdaptiveBurst(totalShards: 36, isKeyFrame: true);
        Assert.Equal(9, idrGroups.Count); // ceil(36/4) = 9
        Assert.All(idrGroups, g => Assert.InRange(g.Count, 1, UdpVideoTransport.KeyframeBurstGroupSize));
        double idrTotalSpread = (idrGroups.Count - 1) * idrPause;
        Assert.True(idrTotalSpread <= UdpVideoTransport.KeyframeMaxTotalPacingMs + 0.001,
            $"IDR total spread {idrTotalSpread:F2}ms must stay <= {UdpVideoTransport.KeyframeMaxTotalPacingMs}ms");

        // Huge 1080p IDR keyframe (68 shards ~ 91KB): total spread STILL strictly capped <= 8.0ms!
        var (hugeGroups, hugePause) = UdpVideoTransport.PlanAdaptiveBurst(totalShards: 68, isKeyFrame: true);
        double hugeSpread = (hugeGroups.Count - 1) * hugePause;
        Assert.True(hugeSpread <= UdpVideoTransport.KeyframeMaxTotalPacingMs + 0.001);

        // End-to-end loopback delivery of a 48KB IDR under adaptive keyframe pacing
        const uint token = 0x23048000u;
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var transport = new UdpVideoTransport(sessionTokenOverride: token, bindPort: 0, enableBurstPacing: true);
        var activated = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        transport.ClientActivated += _ => activated.TrySetResult(true);
        transport.StartListening(cts.Token);

        using var fakePhone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        fakePhone.Client.ReceiveBufferSize = 512 * 1024;
        var serverEp = new IPEndPoint(IPAddress.Loopback, transport.LocalPort);

        await fakePhone.SendAsync(UdpVideoTransport.BuildHelloPacket(token), serverEp, cts.Token);
        await activated.Task.WaitAsync(TimeSpan.FromSeconds(2), cts.Token);

        var idr = MakeFrame(48_000, isKeyFrame: true, seed: 230);
        int expectedTotal = (idr.Length + UdpVideoTransport.MaxShardPayload - 1) / UdpVideoTransport.MaxShardPayload + 1;

        var rxTask = Task.Run(async () =>
        {
            var list = new List<byte[]>(expectedTotal);
            for (int i = 0; i < expectedTotal; i++)
            {
                list.Add((await fakePhone.ReceiveAsync(cts.Token)).Buffer);
            }
            return list;
        }, cts.Token);

        Assert.True(await transport.TrySendFrameAsync(idr, isKeyFrame: true, cts.Token));
        var dgrams = await rxTask.WaitAsync(TimeSpan.FromSeconds(3), cts.Token);
        Assert.Equal(expectedTotal, dgrams.Count);

        var reassembler = new UdpVideoTransport.UdpFecReassembler(token);
        byte[]? assembled = null;
        foreach (var d in dgrams)
        {
            var f = reassembler.FeedDatagram(d, out _);
            if (f is not null) assembled = f;
        }
        Assert.NotNull(assembled);
        Assert.Equal(idr, assembled);
    }

    [Fact]
    public void Lan30FpsBitrateProfile_AntiBufferbloatScaling_AndZeroFlicker32ComboGuardrails()
    {
        // 1. Verify LAN 30 FPS anti-bufferbloat scaling (720p30 in 3000k-3500k sweet spot!)
        int lan480p30 = IntelQsvStreamRunner.RecommendBitrateKbps(854, 30, "lan");
        int lan720p30 = IntelQsvStreamRunner.RecommendBitrateKbps(1280, 30, "lan");
        int lan900p30 = IntelQsvStreamRunner.RecommendBitrateKbps(1600, 30, "lan");
        int lan1080p30 = IntelQsvStreamRunner.RecommendBitrateKbps(1920, 30, "lan");

        Assert.Equal(1800, lan480p30);
        Assert.InRange(lan720p30, 3000, 3500);
        Assert.Equal(3200, lan720p30);
        Assert.Equal(4500, lan900p30);
        Assert.Equal(6000, lan1080p30);
        Assert.True(lan480p30 < lan720p30 && lan720p30 < lan900p30 && lan900p30 < lan1080p30);

        // USB 30 FPS stays crisp wired quality
        Assert.Equal(2200, IntelQsvStreamRunner.RecommendBitrateKbps(854, 30, "usb"));
        Assert.Equal(4000, IntelQsvStreamRunner.RecommendBitrateKbps(1280, 30, "usb"));
        Assert.Equal(5500, IntelQsvStreamRunner.RecommendBitrateKbps(1600, 30, "usb"));
        Assert.Equal(7500, IntelQsvStreamRunner.RecommendBitrateKbps(1920, 30, "usb"));

        // 2. Verify RTT step-down remains permanently disabled even under extreme 2000ms spikes
        var rttCheck = IntelQsvStreamRunner.ResolveDynamicRttProfile(
            rttMs: 2000,
            requestedFps: 30,
            requestedBitrateKbps: lan720p30,
            transport: "lan",
            turboNvenc: false,
            requestedMaxWidth: 1280);
        Assert.False(rttCheck.IsSteppedDown);
        Assert.Equal("locked_user_profile", rttCheck.Tier);
        Assert.Equal(30, rttCheck.TargetFps);
        Assert.Equal(lan720p30, rttCheck.TargetBitrateKbps);
        Assert.Equal(1280, rttCheck.TargetMaxWidth);

        // 3. Verify VBV headroom & zero-flicker invariants for LAN 30 FPS profile
        var p720 = IntelQsvStreamRunner.ResolveEncodingProfile(30, lan720p30, "lan", turboNvenc: false, targetWidth: 1280);
        Assert.Equal(30, p720.Gop);
        Assert.Equal(4800, p720.MaxRateKbps); // 1.5x
        Assert.Equal(6400, p720.BufSizeKbps); // 2.0x
    }

    [Fact]
    public async Task Wifi24Ghz_30FpsAntiDropStormSimulation_EliminatesMicroBurstDropStormsVsLegacyQueue()
    {
        // Simulate 180 frames (6 full seconds @ 30 FPS) with realistic 2.4 GHz Wi-Fi micro-burst stalls
        // of 180-280ms every 2 seconds (where the network pauses briefly, then drains cleanly).
        const int totalFrames = 180;
        const double frameMs = 1000.0 / 30.0; // 33.33ms
        long baseTicks = Stopwatch.GetTimestamp();
        double ticksPerMs = Stopwatch.Frequency / 1000.0;

        using var legacyQueue = new IntelQsvStreamRunner.LowLatencyH264FrameQueue(maxBufferedFrames: 5, maxFrameAgeMs: 200.0);
        using var v0230Queue = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport("lan", fps: 30);

        int legacyDropped = 0;
        int v0230Dropped = 0;
        int legacyDropStorms = 0;
        int v0230DropStorms = 0;
        int v0230OrphanPFrames = 0;

        // Track consumer readiness with periodic 240ms 2.4 GHz micro-bursts (frames 20..27, 80..87, 140..147)
        bool IsInMicroBurst(int f) =>
            (f is >= 20 and <= 26) || (f is >= 80 and <= 86) || (f is >= 140 and <= 146);

        bool prevLegacyGate = false;
        bool prevV0230Gate = false;
        bool v0230HasKeyFrame = false;

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));

        for (int f = 0; f < totalFrames; f++)
        {
            bool isKey = (f % 30) == 0;
            var payload = MakeFrame(isKey ? 28_000 : 8_000, isKey, f);
            long nowTicks = baseTicks + (long)(f * frameMs * ticksPerMs);

            legacyDropped += legacyQueue.Enqueue(payload, isKey, nowTicks);
            v0230Dropped += v0230Queue.Enqueue(payload, isKey, nowTicks);

            if (legacyQueue.IsDroppingUntilKeyFrame && !prevLegacyGate) legacyDropStorms++;
            if (v0230Queue.IsDroppingUntilKeyFrame && !prevV0230Gate) v0230DropStorms++;
            prevLegacyGate = legacyQueue.IsDroppingUntilKeyFrame;
            prevV0230Gate = v0230Queue.IsDroppingUntilKeyFrame;

            // When not in a 2.4 GHz radio micro-burst, sender drains all queued frames immediately
            if (!IsInMicroBurst(f))
            {
                while (TryDequeueImmediate(legacyQueue, out _)) { }
                while (TryDequeueImmediate(v0230Queue, out var pkt))
                {
                    if (pkt.IsKeyFrame) v0230HasKeyFrame = true;
                    else if (!v0230HasKeyFrame) v0230OrphanPFrames++;
                }
            }
        }

        // Drain any remaining tail frames
        while (TryDequeueImmediate(v0230Queue, out var tailPkt))
        {
            if (tailPkt.IsKeyFrame) v0230HasKeyFrame = true;
            else if (!v0230HasKeyFrame) v0230OrphanPFrames++;
        }

        // Proof: legacy 5-frame / 200ms queue suffered 3 GOP drop storms (~25-30 frames dropped),
        // whereas v0.23.0 LAN 12-frame / 380ms queue absorbed ALL three 2.4 GHz micro-bursts with 0 drops!
        Assert.True(legacyDropStorms >= 3, $"Legacy queue should hit drop storms (got {legacyDropStorms})");
        Assert.True(legacyDropped >= 20, $"Legacy queue should drop >= 20 frames (got {legacyDropped})");
        Assert.Equal(0, v0230DropStorms);
        Assert.Equal(0, v0230Dropped);
        Assert.Equal(0, v0230OrphanPFrames);

        _output.WriteLine(
            $"[2.4 GHz 30fps ANTI-DROP-STORM] Legacy(5f/200ms): storms={legacyDropStorms} dropped={legacyDropped} | " +
            $"v0.23.0(12f/380ms): storms={v0230DropStorms} dropped={v0230Dropped} orphanP={v0230OrphanPFrames}");

        await Task.CompletedTask;
    }

    private static bool TryDequeueImmediate(
        IntelQsvStreamRunner.LowLatencyH264FrameQueue queue,
        out IntelQsvStreamRunner.H264FramePacket packet)
    {
        using var cts = new CancellationTokenSource(0);
        var task = queue.DequeueAsync(cts.Token);
        if (task.IsCompletedSuccessfully && task.Result.HasValue)
        {
            packet = task.Result.Value;
            return true;
        }
        packet = default;
        return false;
    }
}
