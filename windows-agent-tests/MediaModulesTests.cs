using System.Drawing;
using System.Text;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class MediaModulesTests
{
    [Fact]
    public async Task PhoneWebcamService_EnforcesEphemeralToken_ValidatesJpeg_AndCleansOnStop()
    {
        var svc = new PhoneWebcamService(51820);
        Assert.False(svc.GetStatus().IsStreaming);
        Assert.False(svc.ValidateLocalToken("any-token"));

        var token = svc.BeginStreamSession();
        Assert.True(svc.GetStatus().IsStreaming);
        Assert.True(svc.ValidateLocalToken(token));
        Assert.False(svc.ValidateLocalToken("wrong-token"));

        // Non-JPEG garbage is ignored
        svc.PushFrame(new byte[] { 0x00, 0x01, 0x02, 0x03 });
        Assert.Equal(0, svc.GetStatus().FrameCount);

        // Valid JPEG SOI frame is accepted and wakes waiting consumer
        var fakeJpeg = new byte[] { 0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0xFF, 0xD9 };
        svc.PushFrame(fakeJpeg);
        var (frame, seq) = await svc.WaitForNextFrameAsync(0, CancellationToken.None);
        Assert.NotNull(frame);
        Assert.Equal(1, seq);
        Assert.Equal(fakeJpeg.Length, frame!.Length);

        // Ending stream invalidates token and clears buffer immediately
        svc.EndStreamSession();
        Assert.False(svc.GetStatus().IsStreaming);
        Assert.False(svc.ValidateLocalToken(token));
        Assert.Equal(0, svc.GetStatus().LatestFrameBytes);
    }

    [Fact]
    public void TouchInputService_MapsMultiMonitorAndNegativeVirtualCoordinatesAccurately()
    {
        // 1. Single 1920x1080 display
        var single = new Rectangle(0, 0, 1920, 1080);
        var (cx, cy) = TouchInputService.MapNormalizedToVirtualDesktop(0.5, 0.5, single, single);
        Assert.InRange(cx, 32760, 32775);
        Assert.InRange(cy, 32760, 32775);

        // 2. Right-side 2nd monitor (1920,0,1920,1080) inside 3840x1080 virtual desktop
        var virtualRight = new Rectangle(0, 0, 3840, 1080);
        var secondRight = new Rectangle(1920, 0, 1920, 1080);
        var (rx1, ry1) = TouchInputService.MapNormalizedToVirtualDesktop(1.0, 1.0, secondRight, virtualRight);
        Assert.Equal(65535, rx1);
        Assert.Equal(65535, ry1);

        var (rx0, _) = TouchInputService.MapNormalizedToVirtualDesktop(0.0, 0.5, secondRight, virtualRight);
        Assert.InRange(rx0, 32760, 32785);

        // 3. Left-side negative-coordinate 2nd monitor (-1920,0,1920,1080)
        var virtualLeft = new Rectangle(-1920, 0, 3840, 1080);
        var secondLeft = new Rectangle(-1920, 0, 1920, 1080);
        var (lx0, ly0) = TouchInputService.MapNormalizedToVirtualDesktop(0.0, 0.0, secondLeft, virtualLeft);
        Assert.Equal(0, lx0);
        Assert.Equal(0, ly0);
    }

    [Fact]
    public void SecondScreenService_ChecksCursorBoundsStrictly()
    {
        var mon2 = new Rectangle(1920, 0, 1920, 1080);
        Assert.False(SecondScreenService.IsPointInsideBounds(500, 500, mon2));
        Assert.True(SecondScreenService.IsPointInsideBounds(1920, 0, mon2));
        Assert.True(SecondScreenService.IsPointInsideBounds(2500, 540, mon2));
        Assert.False(SecondScreenService.IsPointInsideBounds(3840, 540, mon2));
    }

    [Fact]
    public async Task IntelQsvStreamRunner_ParsesMpjpegContentLengthHeader()
    {
        var raw = Encoding.ASCII.GetBytes("--ffmpeg\r\nContent-type: image/jpeg\r\nContent-length: 12345\r\n\r\nPAYLOAD");
        await using var ms = new MemoryStream(raw);
        var len = await IntelQsvStreamRunner.ReadNextMpjpegFrameLengthAsync(ms, CancellationToken.None);
        Assert.Equal(12345, len);
    }

    [Fact]
    public void AnnexBAccessUnitSplitter_SplitsMultiChunkH264StreamByAud()
    {
        var splitter = new IntelQsvStreamRunner.AnnexBAccessUnitSplitter();
        var frame1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x09, 0x10, 0x00, 0x00, 0x00, 0x01, 0x67, 0xAA, 0xBB };
        var frame2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x09, 0x30, 0x00, 0x00, 0x00, 0x01, 0x41, 0xCC };
        var frame3 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x09, 0x30, 0x00, 0x00, 0x00, 0x01, 0x41, 0xDD, 0xEE };
        var frame4Start = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x09, 0x30 };

        var combined = frame1.Concat(frame2).Concat(frame3).Concat(frame4Start).ToArray();

        // Feed across arbitrary chunk boundaries including splitting right inside a 5-byte AUD start code
        var out1 = splitter.Feed(combined.AsSpan(0, 10));
        Assert.Empty(out1);

        var out2 = splitter.Feed(combined.AsSpan(10, frame1.Length + 2 - 10)); // splits frame2's AUD across chunks
        Assert.Empty(out2);

        var out3 = splitter.Feed(combined.AsSpan(frame1.Length + 2));
        Assert.Equal(3, out3.Count);
        Assert.Equal(frame1, out3[0]);
        Assert.Equal(frame2, out3[1]);
        Assert.Equal(frame3, out3[2]);
    }

    [Fact]
    public void IntelQsvStreamRunner_LowLatencyH264Args_UseQvbrHighProfileAndAccurateBt709Swscale()
    {
        var dda = IntelQsvStreamRunner.BuildH264DdaArgs(1, 0, 1920, 60, 12000, 16000, 24000, 90);
        var gdiNative = IntelQsvStreamRunner.BuildH264GdiArgs(1, new Rectangle(1920, 0, 1920, 1080), 1920, 60, 12000, 16000, 24000, 90);
        var gdiScaled = IntelQsvStreamRunner.BuildH264GdiArgs(1, new Rectangle(1920, 0, 1920, 1080), 1280, 30, 5500, 8500, 12000, 45);

        foreach (var args in new[] { dda, gdiNative })
        {
            Assert.Contains("-loglevel info -nostats", args);
            Assert.Contains("-preset fast", args);
            Assert.Contains("-profile:v high", args);
            Assert.Contains("-async_depth 1", args);
            Assert.Contains("-look_ahead 0", args);
            Assert.Contains("-mbbrc 1", args);
            Assert.Contains("-rdo 1", args);
            Assert.Contains("-g 90", args);
            Assert.Contains("-forced_idr 1", args);
            Assert.Contains("-aud 1", args);
            Assert.Contains("-global_quality 18", args);
            Assert.Contains("-b:v 12000k -maxrate 16000k -bufsize 24000k", args);
            Assert.Contains("-fps_mode passthrough", args);
            Assert.DoesNotContain("-low_delay_brc", args);
            Assert.DoesNotContain("-qmin", args);
            Assert.DoesNotContain("-qmax", args);
            Assert.DoesNotContain("vpp_qsv", args);
            Assert.Contains("out_color_matrix=bt709:out_range=full", args);
            Assert.Contains("extra_hw_frames=8", args);
            Assert.Contains("color_range pc", args);
            Assert.Contains("colorspace bt709", args);
        }

        // Native 1:1 skips redundant luma scaling; downscale specifies explicit target dimensions and q=20 for <=10Mbps
        Assert.Contains("scale=out_color_matrix=bt709:out_range=full,format=nv12", gdiNative);
        Assert.Contains("scale=1280:720:out_color_matrix=bt709:out_range=full,format=nv12", gdiScaled);
        Assert.Contains("-global_quality 20", gdiScaled);
    }

    [Fact]
    public async Task LowLatencyH264FrameQueue_ToleratesNormalBursts_DropsStalePFrames_AndResyncsCleanlyOnKeyframe()
    {
        // 1. Default queue absorbs a 6-frame pipe/network micro-burst without falsely dropping the GOP
        using (var defaultQ = new IntelQsvStreamRunner.LowLatencyH264FrameQueue())
        {
            var t0 = System.Diagnostics.Stopwatch.GetTimestamp();
            var idr = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x67, 0x01 };
            var p = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x02 };

            Assert.Equal(0, defaultQ.Enqueue(idr, true, t0));
            for (int i = 0; i < 5; i++)
            {
                Assert.Equal(0, defaultQ.Enqueue(p, false, t0));
            }
            // Fresh IDR arriving with <=2 fresh frames preserves order without dropping
            for (int i = 0; i < 5; i++)
            {
                Assert.NotNull(await defaultQ.DequeueAsync(CancellationToken.None));
            }
            Assert.Equal(0, defaultQ.Enqueue(idr, true, t0));
            var first = await defaultQ.DequeueAsync(CancellationToken.None);
            var second = await defaultQ.DequeueAsync(CancellationToken.None);
            Assert.NotNull(first);
            Assert.False(first!.Value.IsKeyFrame);
            Assert.NotNull(second);
            Assert.True(second!.Value.IsKeyFrame);
        }

        // 2. When buffer capacity is exceeded, drops stale P-frames and resyncs cleanly on next IDR
        using var q = new IntelQsvStreamRunner.LowLatencyH264FrameQueue(maxBufferedFrames: 2, maxFrameAgeMs: 120);
        var now = System.Diagnostics.Stopwatch.GetTimestamp();

        var key1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x67, 0x01 };
        var p1 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x02 };
        var p2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x41, 0x03 };
        var key2 = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x65, 0x04 };

        Assert.True(IntelQsvStreamRunner.AnnexBAccessUnitSplitter.ContainsSpsOrIdr(key1));
        Assert.False(IntelQsvStreamRunner.AnnexBAccessUnitSplitter.ContainsSpsOrIdr(p1));

        // Fill queue to capacity (2)
        Assert.Equal(0, q.Enqueue(key1, true, now));
        Assert.Equal(0, q.Enqueue(p1, false, now));

        // 3rd non-keyframe triggers drop-to-next-keyframe (drops key1 + p1 + p2 = 3)
        Assert.Equal(3, q.Enqueue(p2, false, now));

        // Subsequent P-frames are skipped until next IDR
        Assert.Equal(1, q.Enqueue(p1, false, now));

        // Fresh IDR immediately resumes clean delivery
        Assert.Equal(0, q.Enqueue(key2, true, now));
        var dequeued = await q.DequeueAsync(CancellationToken.None);
        Assert.NotNull(dequeued);
        Assert.True(dequeued!.Value.IsKeyFrame);
        Assert.Equal(key2, dequeued.Value.Data);
    }

    [Fact]
    public void IntelQsvStreamRunner_RuntimeLog_WritesAndCapsFileSafely()
    {
        var tempLog = Path.Combine(Path.GetTempPath(), $"coredeck_ffmpeg_test_{Guid.NewGuid():N}.log");
        try
        {
            IntelQsvStreamRunner.AppendFfmpegRuntimeLog("CMD: ffmpeg -c:v h264_qsv -global_quality 18\n", tempLog);
            Assert.True(File.Exists(tempLog));
            Assert.Contains("-global_quality 18", File.ReadAllText(tempLog));

            // Write > 256 KB to verify safe overwrite cap
            File.WriteAllText(tempLog, new string('x', 300 * 1024));
            IntelQsvStreamRunner.AppendFfmpegRuntimeLog("NEW_SESSION\n", tempLog);
            var after = File.ReadAllText(tempLog);
            Assert.Equal("NEW_SESSION\n", after);
        }
        finally
        {
            try { if (File.Exists(tempLog)) File.Delete(tempLog); } catch { }
        }
    }

    [Fact]
    public void TouchInputService_DetectsIBeamCursorHandleAccurately()
    {
        var iBeam = new IntPtr(0x10025);
        var arrow = new IntPtr(0x10003);

        // Matching handle + CURSOR_SHOWING -> true
        Assert.True(TouchInputService.IsIBeamCursorHandle(iBeam, iBeam, 0x00000001));

        // Different cursor shape -> false
        Assert.False(TouchInputService.IsIBeamCursorHandle(arrow, iBeam, 0x00000001));

        // Cursor hidden (flags = 0) -> false
        Assert.False(TouchInputService.IsIBeamCursorHandle(iBeam, iBeam, 0));

        // Null handles -> false
        Assert.False(TouchInputService.IsIBeamCursorHandle(IntPtr.Zero, IntPtr.Zero, 0x00000001));

        // Live Win32 GetCursorInfo call should execute safely without throwing
        _ = TouchInputService.IsCurrentCursorIBeam();
    }
}
