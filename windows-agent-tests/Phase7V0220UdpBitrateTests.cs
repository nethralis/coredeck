using System.Buffers.Binary;
using System.Drawing;
using System.Net;
using System.Net.Sockets;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase7V0220UdpBitrateTests
{
    private static byte[] MakeDeterministicFrame(int length, int seed)
    {
        var data = new byte[length];
        // Prefix with Annex-B start code so payloads resemble real H.264 Access Units
        if (length >= 5)
        {
            data[0] = 0x00;
            data[1] = 0x00;
            data[2] = 0x00;
            data[3] = 0x01;
            data[4] = (seed % 2 == 0) ? (byte)0x65 : (byte)0x41;
        }
        for (int i = 5; i < length; i++)
        {
            data[i] = (byte)((i * 31 + seed * 17 + (i >> 3)) & 0xFF);
        }
        return data;
    }

    [Fact]
    public void UdpVideoTransport_PacketSplitAndReassembly_ExactByteMatchForSingleMultiAndNonAlignedTailShards()
    {
        const uint token = 0xDEADBEEFu;
        var reassembler = new UdpVideoTransport.UdpFecReassembler(token);

        var testSizes = new[]
        {
            1,                                     // Tiny 1-byte edge case (1 shard)
            512,                                   // Single shard < 1360
            UdpVideoTransport.MaxShardPayload,     // Exact 1-shard boundary (1360)
            UdpVideoTransport.MaxShardPayload * 3, // Exact 3-shard boundary (4080)
            UdpVideoTransport.MaxShardPayload * 4 + 317, // Multi-shard with shorter non-aligned tail (5757)
            45_123                                 // Large keyframe (~34 shards + 1 parity)
        };

        uint seq = 1;
        foreach (var size in testSizes)
        {
            var original = MakeDeterministicFrame(size, (int)seq);
            bool isKey = seq % 2 == 1;

            Assert.True(UdpVideoTransport.TryBuildFrameDatagrams(original, token, seq, isKey, out var datagrams));

            int expectedDataShards = (size + UdpVideoTransport.MaxShardPayload - 1) / UdpVideoTransport.MaxShardPayload;
            Assert.Equal(expectedDataShards + 1, datagrams.Count); // K data shards + 1 XOR parity shard

            // Verify exact 20-byte Little-Endian wire header layout on first data shard and parity shard
            var first = datagrams[0];
            Assert.Equal((byte)'C', first[0]);
            Assert.Equal((byte)'D', first[1]);
            Assert.Equal(isKey ? UdpVideoTransport.FlagKeyFrame : (byte)0, first[2]);
            Assert.Equal(UdpVideoTransport.ProtocolVersion, first[3]);
            Assert.Equal(token, BinaryPrimitives.ReadUInt32LittleEndian(first.AsSpan(4, 4)));
            Assert.Equal(seq, BinaryPrimitives.ReadUInt32LittleEndian(first.AsSpan(8, 4)));
            Assert.Equal((byte)0, first[12]);
            Assert.Equal((byte)expectedDataShards, first[13]);
            Assert.Equal((ushort)Math.Min(UdpVideoTransport.MaxShardPayload, size), BinaryPrimitives.ReadUInt16LittleEndian(first.AsSpan(14, 2)));
            Assert.Equal((uint)size, BinaryPrimitives.ReadUInt32LittleEndian(first.AsSpan(16, 4)));

            var parity = datagrams[^1];
            Assert.True(UdpVideoTransport.TryParseDatagramHeader(parity, out var parityHeader));
            Assert.True(parityHeader.IsParity);
            Assert.Equal(isKey, parityHeader.IsKeyFrame);
            Assert.Equal((byte)expectedDataShards, parityHeader.ShardIndex);
            Assert.Equal((ushort)Math.Min(UdpVideoTransport.MaxShardPayload, size), parityHeader.PayloadLen);
            Assert.Equal((uint)size, parityHeader.FrameTotalBytes);

            // Feed only the K data shards (parity lost) -> exact byte-for-byte reassembly without FEC
            byte[]? reconstructed = null;
            bool usedFec = false;
            for (int i = 0; i < expectedDataShards; i++)
            {
                reconstructed = reassembler.FeedDatagram(datagrams[i], out usedFec);
            }

            Assert.NotNull(reconstructed);
            Assert.False(usedFec);
            Assert.Equal(original, reconstructed);
            seq++;
        }
    }

    [Fact]
    public void UdpVideoTransport_XorFecRecovery_RecoversAnySingleDroppedShardIncludingFirstMiddleAndShorterTail()
    {
        const uint token = 0x12345678u;

        // Test 1: Multi-shard frame with non-aligned shorter tail shard (5 data shards: 1360*4 + 419 = 5859 bytes)
        var multiFrame = MakeDeterministicFrame(UdpVideoTransport.MaxShardPayload * 4 + 419, seed: 42);
        Assert.True(UdpVideoTransport.TryBuildFrameDatagrams(multiFrame, token, frameSeq: 10, isKeyFrame: true, out var dgrams));
        Assert.Equal(6, dgrams.Count); // 5 data shards + 1 XOR parity shard

        // Drop EACH single shard position in turn (0=first, 1..3=middle, 4=shorter tail shard!)
        for (int dropIndex = 0; dropIndex < 5; dropIndex++)
        {
            var reassembler = new UdpVideoTransport.UdpFecReassembler(token);
            byte[]? recovered = null;
            bool usedFec = false;

            // Feed remaining K-1 data shards + parity shard (even out-of-order: parity first!)
            recovered = reassembler.FeedDatagram(dgrams[5], out usedFec);
            Assert.Null(recovered);

            for (int i = 0; i < 5; i++)
            {
                if (i == dropIndex) continue;
                recovered = reassembler.FeedDatagram(dgrams[i], out usedFec);
            }

            Assert.NotNull(recovered);
            Assert.True(usedFec);
            Assert.Equal(1, reassembler.FecRecoveries);
            Assert.Equal(multiFrame.Length, recovered!.Length);
            Assert.Equal(multiFrame, recovered);
        }

        // Test 2: Single-shard frame (K = 1, 777 bytes) losing data shard 0 -> recovered 100% from parity shard!
        var singleFrame = MakeDeterministicFrame(777, seed: 99);
        Assert.True(UdpVideoTransport.TryBuildFrameDatagrams(singleFrame, token, frameSeq: 20, isKeyFrame: false, out var singleDgrams));
        Assert.Equal(2, singleDgrams.Count);

        var singleReassembler = new UdpVideoTransport.UdpFecReassembler(token);
        var recoveredSingle = singleReassembler.FeedDatagram(singleDgrams[1], out var singleUsedFec);
        Assert.NotNull(recoveredSingle);
        Assert.True(singleUsedFec);
        Assert.Equal(singleFrame, recoveredSingle);

        // Test 3: Multi-shard loss (2 shards dropped) NEVER emits broken frame and evicts cleanly after 6-frame window
        var lossyReassembler = new UdpVideoTransport.UdpFecReassembler(token, maxWindowFrames: 6);
        for (int i = 2; i < dgrams.Count; i++) // Drop shards 0 AND 1 -> unrecoverable
        {
            Assert.Null(lossyReassembler.FeedDatagram(dgrams[i], out _));
        }
        Assert.Equal(1, lossyReassembler.ActiveBucketCount);

        // Feed 6 newer complete frames -> stale incomplete frame 10 must be evicted cleanly without leaking memory
        for (uint f = 11; f <= 16; f++)
        {
            var next = MakeDeterministicFrame(900, (int)f);
            Assert.True(UdpVideoTransport.TryBuildFrameDatagrams(next, token, f, isKeyFrame: f == 11, out var nextDgrams));
            var outFrame = lossyReassembler.FeedDatagram(nextDgrams[0], out _);
            Assert.NotNull(outFrame);
            Assert.Equal(next, outFrame);
        }
        Assert.Equal(0, lossyReassembler.ActiveBucketCount);
        Assert.Equal(1, lossyReassembler.UnrecoverableDrops);
    }

    [Fact]
    public async Task UdpVideoTransport_GiantFrameFallback_HelloTokenValidation_AndAutoFallbackToTcp()
    {
        // 1. Scope guard: ONLY LAN H.264 (never USB, never loopback IPv4/IPv6, never MJPEG)
        Assert.True(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: false, IPAddress.Parse("192.168.1.50")));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: false, isUsbTransport: false, IPAddress.Parse("192.168.1.50")));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: true, IPAddress.Parse("192.168.1.50")));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: false, IPAddress.Loopback));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: false, IPAddress.IPv6Loopback));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: false, IPAddress.Loopback.MapToIPv6()));

        // 2. Giant frame (> 240 * 1360 = 326,400 bytes) cleanly falls back to WS TCP (returns false, never drops!)
        var giantFrame = new byte[UdpVideoTransport.MaxUdpFrameBytes + 1];
        Assert.False(UdpVideoTransport.TryBuildFrameDatagrams(giantFrame, 0xCAFEBABEu, 1, true, out _));

        // 3. Hello punch format & parser validation
        const uint validToken = 0x99887766u;
        var hello = UdpVideoTransport.BuildHelloPacket(validToken);
        Assert.Equal(8, hello.Length);
        Assert.Equal((byte)'U', hello[0]);
        Assert.Equal((byte)'D', hello[1]);
        Assert.Equal((byte)'P', hello[2]);
        Assert.Equal((byte)'H', hello[3]);
        Assert.True(UdpVideoTransport.TryParseHelloPacket(hello, out var parsedToken));
        Assert.Equal(validToken, parsedToken);
        Assert.False(UdpVideoTransport.TryParseHelloPacket(new byte[] { 0x00, 0x01, 0x02, 0x03, 0, 0, 0, 0 }, out _));
        Assert.False(UdpVideoTransport.TryParseHelloPacket(new byte[] { 0x55, 0x44, 0x50 }, out _));

        // 4. End-to-end live loopback UDP handshake + frame delivery + FEC + TCP fallback
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var transport = new UdpVideoTransport(sessionTokenOverride: validToken);
        var activatedTcs = new TaskCompletionSource<IPEndPoint>(TaskCreationOptions.RunContinuationsAsynchronously);
        transport.ClientActivated += ep => activatedTcs.TrySetResult(ep);
        transport.StartListening(cts.Token);

        // Before hello punch, UDP is inactive -> TrySendFrameAsync returns false (caller sends over WS TCP immediately!)
        var initialFrame = MakeDeterministicFrame(2500, seed: 1);
        Assert.False(transport.IsActive);
        Assert.False(await transport.TrySendFrameAsync(initialFrame, isKeyFrame: true, cts.Token));

        using var fakePhone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        var serverEp = new IPEndPoint(IPAddress.Loopback, transport.LocalPort);

        // Wrong sessionToken punch MUST be ignored!
        var wrongHello = UdpVideoTransport.BuildHelloPacket(validToken ^ 0xFFu);
        await fakePhone.SendAsync(wrongHello, serverEp, cts.Token);
        await Task.Delay(60, cts.Token);
        Assert.False(transport.IsActive);
        Assert.False(activatedTcs.Task.IsCompleted);

        // Valid "UDPH" hello punch activates UDP seamlessly!
        await fakePhone.SendAsync(hello, serverEp, cts.Token);
        var activatedEp = await activatedTcs.Task.WaitAsync(TimeSpan.FromSeconds(2), cts.Token);
        Assert.True(transport.IsActive);
        Assert.Equal(((IPEndPoint)fakePhone.Client.LocalEndPoint!).Port, activatedEp.Port);

        // Giant frame while active STILL returns false so MediaModuleRouter sends it over WS TCP!
        Assert.False(await transport.TrySendFrameAsync(giantFrame, isKeyFrame: true, cts.Token));

        // Normal frame sends K data shards + 1 XOR parity shard over UDP and reassembles cleanly
        var liveFrame = MakeDeterministicFrame(UdpVideoTransport.MaxShardPayload * 2 + 200, seed: 7);
        Assert.True(await transport.TrySendFrameAsync(liveFrame, isKeyFrame: true, cts.Token));

        var receivedDgrams = new List<byte[]>();
        for (int i = 0; i < 4; i++) // 3 data shards + 1 parity shard
        {
            var rx = await fakePhone.ReceiveAsync(cts.Token);
            receivedDgrams.Add(rx.Buffer);
        }
        Assert.Equal(4, receivedDgrams.Count);

        // Simulate dropping the last shorter shard (index 2) and recovering via parity (index 3)
        var rxReassembler = new UdpVideoTransport.UdpFecReassembler(validToken);
        Assert.Null(rxReassembler.FeedDatagram(receivedDgrams[0], out _));
        Assert.Null(rxReassembler.FeedDatagram(receivedDgrams[1], out _));
        var recovered = rxReassembler.FeedDatagram(receivedDgrams[3], out var recoveredByFec);
        Assert.NotNull(recovered);
        Assert.True(recoveredByFec);
        Assert.Equal(liveFrame, recovered);

        // Explicit TCP fallback (e.g. phone sends udp_fallback_tcp) immediately deactivates UDP
        transport.FallbackToTcp();
        Assert.True(transport.IsFallbackToTcp);
        Assert.False(transport.IsActive);
        Assert.False(await transport.TrySendFrameAsync(liveFrame, isKeyFrame: false, cts.Token));

        // Re-sending hello after fallback MUST NOT re-activate UDP
        await fakePhone.SendAsync(hello, serverEp, cts.Token);
        await Task.Delay(50, cts.Token);
        Assert.False(transport.IsActive);
    }

    [Fact]
    public void ResolveEncodingProfile_FullZeroFlickerMatrixAcrossAllResolutionsFpsTransportsAndGpuModes()
    {
        var resolutions = new[]
        {
            (Width: 854, Height: 480, Min30: 1800, Max30: 2500, Min60: 3500, Max60: 4500),
            (Width: 1280, Height: 720, Min30: 3000, Max30: 4500, Min60: 6500, Max60: 8000),
            (Width: 1600, Height: 900, Min30: 4500, Max30: 6000, Min60: 9000, Max60: 11000),
            (Width: 1920, Height: 1080, Min30: 6000, Max30: 8500, Min60: 12000, Max60: 16000),
        };
        var fpsList = new[] { 30, 60 };
        var transports = new[] { IntelQsvStreamRunner.TransportLan, IntelQsvStreamRunner.TransportUsb };
        var gpuModes = new[] { false, true }; // false = Eco (QSV, D3cold-safe), true = Turbo (NVENC)
        var monitorBounds = new Rectangle(0, 0, 1920, 1080);

        int combinationsChecked = 0;

        foreach (var res in resolutions)
        {
            foreach (var fps in fpsList)
            {
                foreach (var transport in transports)
                {
                    var recommended = IntelQsvStreamRunner.RecommendBitrateKbps(res.Width, fps, transport);
                    if (fps == 30)
                    {
                        Assert.InRange(recommended, res.Min30, res.Max30);
                    }
                    else
                    {
                        Assert.InRange(recommended, res.Min60, res.Max60);
                    }

                    foreach (var turbo in gpuModes)
                    {
                        combinationsChecked++;
                        var profile = IntelQsvStreamRunner.ResolveEncodingProfile(
                            fps: fps,
                            bitrateKbps: recommended,
                            transport: transport,
                            turboNvenc: turbo,
                            targetWidth: res.Width);

                        // Stable 1.0s GOP across EVERY mode (eliminates 2Hz IDR QP pulsing!)
                        Assert.Equal(fps, profile.Fps);
                        Assert.Equal(fps, profile.Gop);
                        Assert.Equal(recommended, profile.BitrateKbps);
                        Assert.True(profile.MaxRateKbps > profile.BitrateKbps,
                            $"MaxRate ({profile.MaxRateKbps}) must exceed Bitrate ({profile.BitrateKbps}) for {res.Width}@{fps}/{transport}/turbo={turbo}");
                        Assert.True(profile.BufSizeKbps >= profile.BitrateKbps,
                            $"BufSize ({profile.BufSizeKbps}) must be >= Bitrate ({profile.BitrateKbps}) for {res.Width}@{fps}/{transport}/turbo={turbo}");

                        // Verify exact VBV headroom tiers
                        if (transport == IntelQsvStreamRunner.TransportLan)
                        {
                            Assert.True(profile.MaxRateKbps >= (int)Math.Round(profile.BitrateKbps * 1.4));
                            Assert.True(profile.BufSizeKbps >= (int)Math.Round(profile.BitrateKbps * 1.5));
                        }
                        else if (!turbo)
                        {
                            // USB Eco QSV: >= 1.35x maxrate (+1000k floor at low bitrate), 1.25x-1.5x bufsize
                            Assert.Equal(Math.Max(profile.BitrateKbps + 1000, (int)Math.Round(profile.BitrateKbps * 1.35)), profile.MaxRateKbps);
                            Assert.InRange(profile.BufSizeKbps,
                                (int)Math.Round(profile.BitrateKbps * 1.25),
                                (int)Math.Round(profile.BitrateKbps * 1.50));
                        }
                        else
                        {
                            // USB Turbo NVENC: >= 1.25x maxrate (+1000k floor at low bitrate), 1.0x bufsize
                            Assert.Equal(Math.Max(profile.BitrateKbps + 1000, (int)Math.Round(profile.BitrateKbps * 1.25)), profile.MaxRateKbps);
                            Assert.Equal(profile.BitrateKbps, profile.BufSizeKbps);
                        }

                        if (!turbo)
                        {
                            // Eco mode: strictly D3cold-safe (NO cuda/nvenc) & ZERO -low_delay_brc across ALL QSV builders!
                            var vppArgs = IntelQsvStreamRunner.BuildH264DdaVppQsvArgs(
                                0, 0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport);
                            var zcArgs = IntelQsvStreamRunner.BuildH264DdaZeroCopyQsvArgs(
                                0, 0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport);
                            var ddaArgs = IntelQsvStreamRunner.BuildH264DdaArgs(
                                0, 0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport);
                            var gdiArgs = IntelQsvStreamRunner.BuildH264GdiArgs(
                                0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport);

                            foreach (var args in new[] { vppArgs, zcArgs, ddaArgs, gdiArgs })
                            {
                                Assert.Contains($"-g {fps}", args);
                                Assert.Contains($"-b:v {profile.BitrateKbps}k -maxrate {profile.MaxRateKbps}k -bufsize {profile.BufSizeKbps}k", args);
                                Assert.DoesNotContain("-low_delay_brc", args, StringComparison.OrdinalIgnoreCase);
                                Assert.DoesNotContain("cuda", args, StringComparison.OrdinalIgnoreCase);
                                Assert.DoesNotContain("nvenc", args, StringComparison.OrdinalIgnoreCase);
                            }
                        }
                        else
                        {
                            var nvencArgs = IntelQsvStreamRunner.BuildH264DdaNvencArgs(
                                0, 0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, transport);
                            Assert.Contains($"-g {fps}", nvencArgs);
                            Assert.Contains("-rc vbr -cq 19", nvencArgs);
                            Assert.Contains($"-b:v {profile.BitrateKbps}k -maxrate {profile.MaxRateKbps}k -bufsize {profile.BufSizeKbps}k", nvencArgs);
                        }
                    }
                }
            }
        }

        Assert.Equal(32, combinationsChecked);

        // Verify safe anti-flicker clamping when caller passes extreme/zero bitrates
        var zeroBitrate480pLan = IntelQsvStreamRunner.ResolveEncodingProfile(30, 0, "lan", false, targetWidth: 854);
        Assert.Equal(1800, zeroBitrate480pLan.BitrateKbps);
        var zeroBitrate480pUsb = IntelQsvStreamRunner.ResolveEncodingProfile(30, 0, "usb", false, targetWidth: 854);
        Assert.Equal(2200, zeroBitrate480pUsb.BitrateKbps);

        var starved1080p60 = IntelQsvStreamRunner.ResolveEncodingProfile(60, 500, "lan", false, targetWidth: 1920);
        Assert.True(starved1080p60.BitrateKbps >= 9000);

        var oversized480p30 = IntelQsvStreamRunner.ResolveEncodingProfile(30, 50000, "lan", false, targetWidth: 854);
        Assert.True(oversized480p30.BitrateKbps <= 4500);
    }

    [Fact]
    public void UdpVideoTransport_DefaultPort51821_ConcurrentFallbackTo51822_AndExplicitEphemeralBindZero()
    {
        Assert.Equal(51821, UdpVideoTransport.DefaultUdpPort);

        using var primary = new UdpVideoTransport();
        Assert.Equal(UdpVideoTransport.DefaultUdpPort, primary.LocalPort);
        Assert.Equal(UdpVideoTransport.DefaultUdpPort, primary.RequestedPort);
        Assert.False(primary.UsedPortFallback);

        // Second concurrent instance must NOT throw SocketException — falls back cleanly to 51822!
        using var secondary = new UdpVideoTransport();
        Assert.Equal(UdpVideoTransport.DefaultUdpPort + 1, secondary.LocalPort);
        Assert.True(secondary.UsedPortFallback);

        // Explicit bindPort: 0 continues to bind an OS ephemeral port cleanly.
        using var ephemeral = new UdpVideoTransport(bindPort: 0);
        Assert.Equal(0, ephemeral.RequestedPort);
        Assert.True(ephemeral.LocalPort > 0);
        Assert.NotEqual(primary.LocalPort, ephemeral.LocalPort);
        Assert.NotEqual(secondary.LocalPort, ephemeral.LocalPort);
    }

    [Fact]
    public async Task UdpVideoTransport_BurstPacing_TriggersOnlyAbove8Shards_AndPreservesAllShardsInOrder()
    {
        Assert.Equal(8, UdpVideoTransport.BurstPacingThresholdShards);
        Assert.Equal(6, UdpVideoTransport.BurstGroupSize);

        // Small frames (<= 8 shards): unpaced single group, 0 pauses
        foreach (var smallCount in new[] { 1, 4, 8 })
        {
            Assert.False(UdpVideoTransport.ShouldPaceBurst(smallCount));
            var groups = UdpVideoTransport.PlanBurstGroups(smallCount);
            Assert.Single(groups);
            Assert.Equal((0, smallCount), groups[0]);
        }

        // Large multi-shard frames (> 8 shards): grouped into chunks of 6 preserving 100% contiguous order
        foreach (var largeCount in new[] { 9, 12, 35, 61 })
        {
            Assert.True(UdpVideoTransport.ShouldPaceBurst(largeCount));
            var groups = UdpVideoTransport.PlanBurstGroups(largeCount);
            Assert.True(groups.Count >= 2);

            int cursor = 0;
            foreach (var (start, count) in groups)
            {
                Assert.Equal(cursor, start);
                Assert.InRange(count, 1, UdpVideoTransport.BurstGroupSize);
                cursor += count;
            }
            Assert.Equal(largeCount, cursor);
        }

        // End-to-end live loopback send of a large 47KB IDR (~35 data shards + 1 parity = 36 shards > 8)
        const uint token = 0x51821001u;
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var transport = new UdpVideoTransport(sessionTokenOverride: token, bindPort: 0, enableBurstPacing: true);
        Assert.True(transport.EnableBurstPacing);

        var activatedTcs = new TaskCompletionSource<IPEndPoint>(TaskCreationOptions.RunContinuationsAsynchronously);
        transport.ClientActivated += ep => activatedTcs.TrySetResult(ep);
        transport.StartListening(cts.Token);

        using var fakePhone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        fakePhone.Client.ReceiveBufferSize = 512 * 1024;
        var serverEp = new IPEndPoint(IPAddress.Loopback, transport.LocalPort);

        await fakePhone.SendAsync(UdpVideoTransport.BuildHelloPacket(token), serverEp, cts.Token);
        await activatedTcs.Task.WaitAsync(TimeSpan.FromSeconds(2), cts.Token);

        var largeIdr = MakeDeterministicFrame(47_000, seed: 221);
        int expectedDataShards = (largeIdr.Length + UdpVideoTransport.MaxShardPayload - 1) / UdpVideoTransport.MaxShardPayload;
        int expectedTotalShards = expectedDataShards + 1;
        Assert.True(expectedTotalShards > UdpVideoTransport.BurstPacingThresholdShards);

        var receiveTask = Task.Run(async () =>
        {
            var rx = new List<byte[]>(expectedTotalShards);
            for (int i = 0; i < expectedTotalShards; i++)
            {
                var pkt = await fakePhone.ReceiveAsync(cts.Token);
                rx.Add(pkt.Buffer);
            }
            return rx;
        }, cts.Token);

        Assert.True(await transport.TrySendFrameAsync(largeIdr, isKeyFrame: true, cts.Token));
        var receivedDgrams = await receiveTask.WaitAsync(TimeSpan.FromSeconds(3), cts.Token);
        Assert.Equal(expectedTotalShards, receivedDgrams.Count);

        // Verify 100% of shards arrived in exact order and reassemble byte-for-byte
        var reassembler = new UdpVideoTransport.UdpFecReassembler(token);
        byte[]? assembled = null;
        for (int i = 0; i < receivedDgrams.Count; i++)
        {
            Assert.True(UdpVideoTransport.TryParseDatagramHeader(receivedDgrams[i], out var hdr));
            Assert.Equal((byte)i, hdr.ShardIndex);
            var maybeFrame = reassembler.FeedDatagram(receivedDgrams[i], out _);
            if (maybeFrame is not null) assembled = maybeFrame;
        }
        Assert.NotNull(assembled);
        Assert.Equal(largeIdr, assembled);
    }

    [Fact]
    public void UdpVideoTransport_ExplicitTransportLogFormatting_AndFallbackEventReasons()
    {
        Assert.Equal(
            "videoTransport=udp_fec port=51821",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportUdpFec, udpPort: 51821));

        Assert.Equal(
            "videoTransport=ws_tcp reason=usb_or_loopback",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUsbOrLoopback));

        Assert.Equal(
            "videoTransport=ws_tcp reason=udp_offer_disabled",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUdpOfferDisabled));

        Assert.Equal(
            "videoTransport=ws_tcp reason=udp_bind_failed",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUdpBindFailed));

        Assert.Equal(
            "videoTransport=ws_tcp reason=udp_timeout",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUdpTimeout));

        Assert.Equal(
            "videoTransport=ws_tcp reason=udp_fallback_tcp",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUdpFallbackTcp));

        // Verify ResolveUdpNotOfferedReason helper
        Assert.Equal(UdpVideoTransport.ReasonUsbOrLoopback,
            UdpVideoTransport.ResolveUdpNotOfferedReason(wantH264: true, isUsbTransport: true, IPAddress.Parse("192.168.1.50")));
        Assert.Equal(UdpVideoTransport.ReasonUsbOrLoopback,
            UdpVideoTransport.ResolveUdpNotOfferedReason(wantH264: true, isUsbTransport: false, IPAddress.Loopback));
        Assert.Equal(UdpVideoTransport.ReasonUsbOrLoopback,
            UdpVideoTransport.ResolveUdpNotOfferedReason(wantH264: true, isUsbTransport: false, IPAddress.IPv6Loopback));
        Assert.Equal(UdpVideoTransport.ReasonNonH264Codec,
            UdpVideoTransport.ResolveUdpNotOfferedReason(wantH264: false, isUsbTransport: false, IPAddress.Parse("192.168.1.50")));

        // Verify FallbackTriggered fires once with explicit reason and updates ActiveVideoTransport
        using var transport = new UdpVideoTransport(bindPort: 0);
        var reasons = new List<string>();
        transport.FallbackTriggered += r => reasons.Add(r);

        Assert.Equal(UdpVideoTransport.TransportWsTcp, transport.ActiveVideoTransport);
        transport.FallbackToTcp(UdpVideoTransport.ReasonUdpTimeout);
        transport.FallbackToTcp(UdpVideoTransport.ReasonUdpFallbackTcp); // Idempotent: second call ignored

        Assert.Single(reasons);
        Assert.Equal(UdpVideoTransport.ReasonUdpTimeout, reasons[0]);
        Assert.Equal(UdpVideoTransport.ReasonUdpTimeout, transport.FallbackReason);
    }

    [Fact]
    public async Task UdpVideoTransport_UdpTimeoutFallback_LatchesOnce_AndIgnoresLateUdphPackets()
    {
        const uint token = 0x51821999u;
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var transport = new UdpVideoTransport(sessionTokenOverride: token, bindPort: 0);

        var fallbackReasons = new List<string>();
        int activatedCount = 0;
        transport.FallbackTriggered += r => fallbackReasons.Add(r);
        transport.ClientActivated += _ => Interlocked.Increment(ref activatedCount);
        transport.StartListening(cts.Token);

        // Simulate server-side 2.5s udp_timeout watchdog latching fallback before any UDPH arrives
        Assert.True(transport.TryFallbackToTcpIfInactive(UdpVideoTransport.ReasonUdpTimeout));
        // Second watchdog/client call must be idempotent (no duplicate event or notification)
        Assert.False(transport.TryFallbackToTcpIfInactive(UdpVideoTransport.ReasonUdpTimeout));
        transport.FallbackToTcp(UdpVideoTransport.ReasonUdpFallbackTcp);

        Assert.Single(fallbackReasons);
        Assert.Equal(UdpVideoTransport.ReasonUdpTimeout, fallbackReasons[0]);
        Assert.True(transport.IsFallbackToTcp);
        Assert.False(transport.IsActive);
        Assert.Equal(UdpVideoTransport.TransportWsTcp, transport.ActiveVideoTransport);
        Assert.Equal(UdpVideoTransport.ReasonUdpTimeout, transport.FallbackReason);

        // Send a late/stray valid UDPH hello punch after timeout fallback latched -> MUST be ignored!
        using var lateClient = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        var serverEp = new IPEndPoint(IPAddress.Loopback, transport.LocalPort);
        await lateClient.SendAsync(UdpVideoTransport.BuildHelloPacket(token), serverEp, cts.Token);
        await Task.Delay(80, cts.Token);

        Assert.False(transport.IsActive);
        Assert.Equal(0, Volatile.Read(ref activatedCount));
        Assert.Null(transport.RemoteEndPoint);
        Assert.False(await transport.TrySendFrameAsync(MakeDeterministicFrame(1500, 1), isKeyFrame: true, cts.Token));
    }
}
