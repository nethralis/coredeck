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
            Assert.DoesNotContain("cuda", args);
            Assert.DoesNotContain("nvenc", args);
            Assert.DoesNotContain("out_range=full", args);
            Assert.DoesNotContain("color_range pc", args);
            Assert.Contains("in_range=full:out_color_matrix=bt709:out_range=tv", args);
            Assert.Contains("setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv", args);
            Assert.Contains("extra_hw_frames=8", args);
            Assert.Contains("-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv", args);
            Assert.Contains("-f flv pipe:1", args);
        }

        // Native 1:1 skips redundant luma scaling; downscale specifies explicit target dimensions and q=20 for <=10Mbps
        Assert.Contains("-thread_queue_size 2", gdiNative);
        Assert.Contains("-f lavfi -i \"ddagrab=output_idx=0:framerate=60:draw_mouse=1,hwdownload,format=bgra\"", dda);
        Assert.Contains("scale=in_range=full:out_color_matrix=bt709:out_range=tv,format=nv12", gdiNative);
        Assert.Contains("scale=1280:720:in_range=full:out_color_matrix=bt709:out_range=tv,format=nv12", gdiScaled);
        Assert.Contains("-global_quality 20", gdiScaled);

        // Turbo NVENC mode uses parallel ddagrab + CUDA h264_nvenc ULL zero-latency + BT.709 TV range + FLV framing
        var turbo = IntelQsvStreamRunner.BuildH264DdaNvencArgs(
            0, 1, new Rectangle(1920, 0, 1920, 1080), 1920, 1080, 60, 16000, 21280, 32000, 90);
        Assert.Contains("-init_hw_device cuda=cu:0", turbo);
        Assert.Contains("ddagrab=output_idx=1:framerate=60:draw_mouse=1", turbo);
        Assert.Contains("in_range=full:out_color_matrix=bt709:out_range=tv", turbo);
        Assert.Contains("setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv", turbo);
        Assert.Contains("-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv", turbo);
        Assert.Contains("hwupload_cuda", turbo);
        Assert.Contains("-c:v h264_nvenc -preset p3 -tune ull -profile:v high", turbo);
        Assert.Contains("-zerolatency 1", turbo);
        Assert.Contains("-f flv pipe:1", turbo);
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
    public async Task FlvAvcAccessUnitReader_EmitsKeyframeWithSpsPpsAndPFrameImmediatelyWithZeroHold()
    {
        using var ms = new MemoryStream();

        // FLV header (9 bytes) + PreviousTagSize0 (4 bytes)
        ms.Write(new byte[] { (byte)'F', (byte)'L', (byte)'V', 1, 1, 0, 0, 0, 9, 0, 0, 0, 0 });

        static void WriteFlvVideoTag(MemoryStream dst, byte[] payload)
        {
            int len = payload.Length;
            dst.WriteByte(9); // Video tag
            dst.WriteByte((byte)((len >> 16) & 0xFF));
            dst.WriteByte((byte)((len >> 8) & 0xFF));
            dst.WriteByte((byte)(len & 0xFF));
            dst.Write(new byte[7]); // timestamp(4) + streamId(3)
            dst.Write(payload);
            int prev = len + 11;
            dst.WriteByte((byte)((prev >> 24) & 0xFF));
            dst.WriteByte((byte)((prev >> 16) & 0xFF));
            dst.WriteByte((byte)((prev >> 8) & 0xFF));
            dst.WriteByte((byte)(prev & 0xFF));
        }

        // Tag 1: AVC Sequence Header (SPS = 67 64 00 2A, PPS = 68 EE 3C 80)
        var sps = new byte[] { 0x67, 0x64, 0x00, 0x2A };
        var pps = new byte[] { 0x68, 0xEE, 0x3C, 0x80 };
        var seqCfg = new byte[]
        {
            0x17, 0x00, 0x00, 0x00, 0x00, // keyframe + AVC + seq header + cts=0
            0x01, 0x64, 0x00, 0x2A, 0xFF, // version, profile, compat, level, lengthSizeMinusOne=3 (4 bytes)
            0xE1, 0x00, 0x04, 0x67, 0x64, 0x00, 0x2A, // 1 SPS
            0x01, 0x00, 0x04, 0x68, 0xEE, 0x3C, 0x80  // 1 PPS
        };
        WriteFlvVideoTag(ms, seqCfg);

        // Tag 2: Keyframe IDR (AVCC 4-byte length = 3, payload = 65 88 84)
        var idrTag = new byte[]
        {
            0x17, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x03, 0x65, 0x88, 0x84
        };
        WriteFlvVideoTag(ms, idrTag);

        // Tag 3: Inter P-frame (AVCC 4-byte length = 2, payload = 41 9A)
        var pTag = new byte[]
        {
            0x27, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x02, 0x41, 0x9A
        };
        WriteFlvVideoTag(ms, pTag);

        ms.Position = 0;
        var reader = new IntelQsvStreamRunner.FlvAvcAccessUnitReader(ms);
        Assert.True(await reader.ReadHeaderAsync(CancellationToken.None));

        var frame1 = await reader.ReadNextAccessUnitAsync(CancellationToken.None);
        Assert.NotNull(frame1);
        Assert.True(frame1!.Value.IsKeyFrame);
        // Expected: [00 00 00 01 SPS] [00 00 00 01 PPS] [00 00 00 01 IDR]
        var expectedKey = new byte[] { 0, 0, 0, 1 }.Concat(sps)
            .Concat(new byte[] { 0, 0, 0, 1 }).Concat(pps)
            .Concat(new byte[] { 0, 0, 0, 1, 0x65, 0x88, 0x84 }).ToArray();
        Assert.Equal(expectedKey, frame1.Value.AnnexB);

        var frame2 = await reader.ReadNextAccessUnitAsync(CancellationToken.None);
        Assert.NotNull(frame2);
        Assert.False(frame2!.Value.IsKeyFrame);
        Assert.Equal(new byte[] { 0, 0, 0, 1, 0x41, 0x9A }, frame2.Value.AnnexB);

        Assert.Null(await reader.ReadNextAccessUnitAsync(CancellationToken.None));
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

    [Fact]
    public void AudioStreamService_ParsesModesAndConvertsFloatToPcm16StereoCleanly()
    {
        Assert.Equal(AudioRoutingMode.PcOnly, AudioStreamService.ParseMode("pc"));
        Assert.Equal(AudioRoutingMode.PhoneOnly, AudioStreamService.ParseMode("phone"));
        Assert.Equal(AudioRoutingMode.PhoneOnly, AudioStreamService.ParseMode("hp"));
        Assert.Equal(AudioRoutingMode.Both, AudioStreamService.ParseMode("both"));
        Assert.Equal("phone", AudioStreamService.ToWireMode(AudioRoutingMode.PhoneOnly));
        Assert.Equal("both", AudioStreamService.ToWireMode(AudioRoutingMode.Both));

        // 48kHz IEEE Float stereo: 2 frames -> 8 bytes PCM16 stereo
        var fmt48 = NAudio.Wave.WaveFormat.CreateIeeeFloatWaveFormat(48000, 2);
        var src48 = new byte[16];
        System.Buffers.Binary.BinaryPrimitives.WriteSingleLittleEndian(src48.AsSpan(0, 4), 1.0f);
        System.Buffers.Binary.BinaryPrimitives.WriteSingleLittleEndian(src48.AsSpan(4, 4), -1.0f);
        System.Buffers.Binary.BinaryPrimitives.WriteSingleLittleEndian(src48.AsSpan(8, 4), 0.5f);
        System.Buffers.Binary.BinaryPrimitives.WriteSingleLittleEndian(src48.AsSpan(12, 4), 0.0f);

        var pcm48 = AudioStreamService.ConvertToPcm16Stereo(src48, src48.Length, fmt48, 48000);
        Assert.Equal(8, pcm48.Length);
        Assert.Equal((short)32767, System.Buffers.Binary.BinaryPrimitives.ReadInt16LittleEndian(pcm48.AsSpan(0, 2)));
        Assert.Equal((short)-32767, System.Buffers.Binary.BinaryPrimitives.ReadInt16LittleEndian(pcm48.AsSpan(2, 2)));

        // 44.1kHz -> 48kHz resampling produces non-empty 4-byte-aligned PCM16 stereo
        var fmt44 = NAudio.Wave.WaveFormat.CreateIeeeFloatWaveFormat(44100, 2);
        var src44 = new byte[441 * 8];
        var pcmResampled = AudioStreamService.ConvertToPcm16Stereo(src44, src44.Length, fmt44, 48000);
        Assert.True(pcmResampled.Length > src44.Length / 2);
        Assert.Equal(0, pcmResampled.Length % 4);

        // InputService PLUS / MINUS virtual keys for Ctrl + / - app zoom
        Assert.True(CoreDeck.Agent.Modules.Deck.InputService.TryResolveVirtualKey("PLUS", out var vkPlus));
        Assert.True(CoreDeck.Agent.Modules.Deck.InputService.TryResolveVirtualKey("MINUS", out var vkMinus));
        Assert.Equal((ushort)0xBB, vkPlus);
        Assert.Equal((ushort)0xBD, vkMinus);
    }
}
