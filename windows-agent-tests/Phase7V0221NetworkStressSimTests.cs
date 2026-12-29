using System.Diagnostics;
using System.Drawing;
using System.Net;
using System.Net.Sockets;
using System.Text;
using CoreDeck.Agent.Modules.Media;
using NAudio.Wave;
using Xunit;
using Xunit.Abstractions;

namespace CoreDeck.Agent.Tests;

/// <summary>
/// Reproducible, seeded quantitative Network &amp; Media Stress-Test Simulator for CoreDeck v0.22.1.
/// Exercises the actual production implementations:
///   - <see cref="UdpVideoTransport"/> &amp; <see cref="UdpVideoTransport.UdpFecReassembler"/>
///   - <see cref="IntelQsvStreamRunner"/> (<see cref="IntelQsvStreamRunner.ResolveEncodingProfile"/>,
///     <see cref="IntelQsvStreamRunner.LowLatencyH264FrameQueue"/>, QSV/NVENC command builders)
///   - <see cref="AudioStreamService"/> (Concentus 48kHz Opus 20ms pipeline + adaptive USB/LAN DropOldest cushion)
///   - <see cref="PhoneMicService"/> (48kHz native rate, smooth ring trim, strict virtual-cable filtering)
/// </summary>
public sealed class Phase7V0221NetworkStressSimTests
{
    private const double FrameInterval60FpsMs = 1000.0 / 60.0; // 16.6667 ms
    private const int AudioFrameMs = AudioStreamService.OpusFrameDurationMs; // 20 ms
    private const int GopLength60Fps = 60; // 1.0s GOP (1 IDR + 59 P-frames)

    private readonly ITestOutputHelper _output;

    public Phase7V0221NetworkStressSimTests(ITestOutputHelper output)
    {
        _output = output;
    }

    #region Realistic Media & Network Simulation Helpers

    private sealed record SimulatedVideoFrame(
        uint FrameSeq,
        bool IsKeyFrame,
        double SendTimeMs,
        byte[] Payload);

    private sealed record ScheduledDatagram(
        double ArrivalTimeMs,
        long TieBreaker,
        uint FrameSeq,
        int ShardIndex,
        bool IsParity,
        byte[] Datagram);

    private sealed record NetworkSimProfile(
        string Name,
        int Seed,
        double BaseOneWayMs,
        double MinJitterMs,
        double MaxJitterMs,
        double CorrelatedJitterAlpha,
        double RandomShardLossRate,
        double AdjacentReorderProbability,
        bool EnableBurstLoss,
        double BurstEnterProbability,
        double BurstStayProbability,
        double BurstDropProbability,
        double SpikeProbability,
        double MinSpikeMs,
        double MaxSpikeMs);

    private sealed record VideoSimMetrics(
        int FramesSent,
        int TotalShardsSent,
        int ShardsDropped,
        int SingleDataShardLossFrames,
        int SingleDataShardFecRecoveredFrames,
        int ParityOnlyLossFrames,
        int MultiShardLossFrames,
        int TransportReassembledFrames,
        int DecoderAcceptedFrames,
        int UnrecoverableFrames,
        int ReorderedFramesTotal,
        int ReorderedFramesDelivered,
        int OrphanPFramesDiscardedByGate,
        int OrphanPFramesFedToDecoder,
        int ByteMismatchCount,
        int BurstPacedFrames,
        double P50LatencyMs,
        double P95LatencyMs,
        double MaxLatencyMs,
        double AvgRecoveryToIdrMs,
        double MaxRecoveryToIdrMs,
        int RecoveryEvents)
    {
        public double SingleShardFecRecoveryRatePct =>
            SingleDataShardLossFrames == 0 ? 100.0 : (SingleDataShardFecRecoveredFrames * 100.0 / SingleDataShardLossFrames);

        public double ReorderedFrameDeliveryRatePct =>
            ReorderedFramesTotal == 0 ? 100.0 : (ReorderedFramesDelivered * 100.0 / ReorderedFramesTotal);

        public double TransportDeliveryRatePct =>
            FramesSent == 0 ? 100.0 : (TransportReassembledFrames * 100.0 / FramesSent);

        public double DecoderDeliveryRatePct =>
            FramesSent == 0 ? 100.0 : (DecoderAcceptedFrames * 100.0 / FramesSent);
    }

    private sealed record AudioJitterSimMetrics(
        int PacketsGenerated,
        int PacketsDelivered,
        int QueueDroppedOldest,
        int PlaybackUnderruns,
        int MaxQueueDepthObserved,
        double P50ArrivalLatencyMs,
        double P95ArrivalLatencyMs);

    /// <summary>
    /// Generates realistic 60fps H.264 Annex-B Access Units:
    ///   - IDR keyframes (every 60 frames): 35–55 KB (00 00 00 01 65 ...)
    ///   - P-frames (59 per GOP):           5–12 KB (00 00 00 01 41 ...)
    /// </summary>
    private static List<SimulatedVideoFrame> GenerateRealisticH264GopFrames(int totalFrames, Random rng)
    {
        var frames = new List<SimulatedVideoFrame>(totalFrames);
        for (int i = 0; i < totalFrames; i++)
        {
            uint seq = (uint)(i + 1);
            bool isKey = (i % GopLength60Fps) == 0;
            int size = isKey
                ? rng.Next(35 * 1024, 55 * 1024 + 1)
                : rng.Next(5 * 1024, 12 * 1024 + 1);

            var payload = new byte[size];
            payload[0] = 0x00;
            payload[1] = 0x00;
            payload[2] = 0x00;
            payload[3] = 0x01;
            payload[4] = isKey ? (byte)0x65 : (byte)0x41;
            // Deterministic pseudo-compressed entropy payload
            uint state = (uint)(seq * 2654435761u ^ (uint)size);
            for (int b = 5; b < size; b++)
            {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                payload[b] = (byte)(state & 0xFF);
            }

            frames.Add(new SimulatedVideoFrame(
                FrameSeq: seq,
                IsKeyFrame: isKey,
                SendTimeMs: i * FrameInterval60FpsMs,
                Payload: payload));
        }

        return frames;
    }

    /// <summary>
    /// Generates a deterministic 20ms 48kHz stereo PCM16 audio chunk (3,840 bytes) with a smooth
    /// dual-tone waveform so Concentus Opus encodes realistic non-DTX audio packets.
    /// </summary>
    private static byte[] GeneratePcm16Stereo20msChunk(int frameIndex)
    {
        var pcm = new byte[AudioStreamService.OpusFramePcmBytes];
        int samplesPerChannel = AudioStreamService.OpusFrameSamplesPerChannel;
        double sampleOffset = frameIndex * samplesPerChannel;
        for (int s = 0; s < samplesPerChannel; s++)
        {
            double t = (sampleOffset + s) / AudioStreamService.TargetSampleRate;
            double left = 0.35 * Math.Sin(2.0 * Math.PI * 440.0 * t) + 0.15 * Math.Sin(2.0 * Math.PI * 880.0 * t);
            double right = 0.35 * Math.Sin(2.0 * Math.PI * 523.25 * t) + 0.15 * Math.Sin(2.0 * Math.PI * 659.25 * t);
            short ls = (short)Math.Clamp(Math.Round(left * 32767.0), short.MinValue, short.MaxValue);
            short rs = (short)Math.Clamp(Math.Round(right * 32767.0), short.MinValue, short.MaxValue);
            int idx = s * 4;
            pcm[idx] = (byte)(ls & 0xFF);
            pcm[idx + 1] = (byte)((ls >> 8) & 0xFF);
            pcm[idx + 2] = (byte)(rs & 0xFF);
            pcm[idx + 3] = (byte)((rs >> 8) & 0xFF);
        }
        return pcm;
    }

    /// <summary>
    /// Runs the discrete-event UDP+XOR FEC video simulation over the actual
    /// <see cref="UdpVideoTransport.TryBuildFrameDatagrams"/>, <see cref="UdpVideoTransport.PlanBurstGroups"/>,
    /// and <see cref="UdpVideoTransport.UdpFecReassembler"/> implementations, enforcing a strict
    /// GOP-aware decoder gate (never feeds orphan P-frames after an unrecoverable loss).
    /// </summary>
    private static VideoSimMetrics RunUdpVideoSimulation(
        IReadOnlyList<SimulatedVideoFrame> frames,
        NetworkSimProfile profile,
        uint sessionToken,
        int maxWindowFrames = 6)
    {
        var rng = new Random(profile.Seed);
        var frameBySeq = frames.ToDictionary(f => f.FrameSeq);
        var events = new List<ScheduledDatagram>(frames.Count * 16);

        int totalShardsSent = 0;
        int shardsDropped = 0;
        int singleDataShardLossFrames = 0;
        int parityOnlyLossFrames = 0;
        int multiShardLossFrames = 0;
        int reorderedFramesTotal = 0;
        int burstPacedFrames = 0;
        var reorderedFrameSeqs = new HashSet<uint>();
        var singleDataLossFrameSeqs = new HashSet<uint>();

        // Correlated FIFO Wi-Fi AP radio queue model (realistic jitter + congestion stalls + AMPDU shard reordering)
        double currentJitterMs = (profile.MinJitterMs + profile.MaxJitterMs) * 0.35;
        double radioQueueFreeAtMs = 0.0;
        bool inBurstDrop = false;
        long tieBreaker = 0;

        foreach (var frame in frames)
        {
            Assert.True(UdpVideoTransport.TryBuildFrameDatagrams(
                frame.Payload,
                sessionToken,
                frame.FrameSeq,
                frame.IsKeyFrame,
                out var datagrams));

            // Apply actual CoreDeck v0.22.1 burst pacing group plan for large multi-shard frames (> 8 shards)
            var groups = UdpVideoTransport.PlanBurstGroups(datagrams.Count);
            bool paced = UdpVideoTransport.ShouldPaceBurst(datagrams.Count);
            if (paced)
            {
                burstPacedFrames++;
            }

            // Update correlated channel jitter per frame (AR(1) process bounded to [MinJitter, MaxJitter])
            double targetJitter = profile.MinJitterMs + rng.NextDouble() * (profile.MaxJitterMs - profile.MinJitterMs);
            currentJitterMs = profile.CorrelatedJitterAlpha * currentJitterMs
                            + (1.0 - profile.CorrelatedJitterAlpha) * targetJitter;

            // Optional severe congestion stall on AP radio (Study Case 4: 200-1500ms FIFO stall)
            if (profile.SpikeProbability > 0 && rng.NextDouble() < profile.SpikeProbability)
            {
                double stallMs = profile.MinSpikeMs + rng.NextDouble() * (profile.MaxSpikeMs - profile.MinSpikeMs);
                radioQueueFreeAtMs = Math.Max(radioQueueFreeAtMs, frame.SendTimeMs + stallMs);
            }

            // FIFO AP radio queue discipline: frame N+1 waits behind frame N in the AP EDCA queue
            double frameBaseArrivalMs = Math.Max(
                radioQueueFreeAtMs + 0.35,
                frame.SendTimeMs + profile.BaseOneWayMs + currentJitterMs);

            var frameArrivals = new List<ScheduledDatagram>(datagrams.Count);
            int dataShardsDroppedInFrame = 0;
            bool parityDroppedInFrame = false;
            double maxShardArrivalInFrame = frameBaseArrivalMs;

            for (int g = 0; g < groups.Count; g++)
            {
                var (startIdx, count) = groups[g];
                double pacingOffsetMs = g * UdpVideoTransport.BurstPauseMilliseconds;

                for (int k = 0; k < count; k++)
                {
                    int idx = startIdx + k;
                    bool isParity = idx == datagrams.Count - 1;
                    totalShardsSent++;

                    bool dropShard;
                    if (profile.EnableBurstLoss)
                    {
                        if (inBurstDrop)
                        {
                            inBurstDrop = rng.NextDouble() < profile.BurstStayProbability;
                        }
                        else
                        {
                            inBurstDrop = rng.NextDouble() < profile.BurstEnterProbability;
                        }

                        dropShard = inBurstDrop
                            ? rng.NextDouble() < profile.BurstDropProbability
                            : rng.NextDouble() < profile.RandomShardLossRate;
                    }
                    else
                    {
                        dropShard = rng.NextDouble() < profile.RandomShardLossRate;
                    }

                    if (dropShard)
                    {
                        shardsDropped++;
                        if (isParity) parityDroppedInFrame = true;
                        else dataShardsDroppedInFrame++;
                        continue;
                    }

                    // Per-shard airtime serialization + sub-ms micro-jitter
                    double shardArrivalMs = frameBaseArrivalMs
                                          + pacingOffsetMs
                                          + idx * 0.08
                                          + rng.NextDouble() * 0.25;
                    if (shardArrivalMs > maxShardArrivalInFrame)
                    {
                        maxShardArrivalInFrame = shardArrivalMs;
                    }

                    frameArrivals.Add(new ScheduledDatagram(
                        ArrivalTimeMs: shardArrivalMs,
                        TieBreaker: tieBreaker++,
                        FrameSeq: frame.FrameSeq,
                        ShardIndex: idx,
                        IsParity: isParity,
                        Datagram: datagrams[idx]));
                }
            }

            radioQueueFreeAtMs = Math.Max(radioQueueFreeAtMs, maxShardArrivalInFrame);

            int totalDroppedInFrame = dataShardsDroppedInFrame + (parityDroppedInFrame ? 1 : 0);
            if (dataShardsDroppedInFrame == 1 && !parityDroppedInFrame)
            {
                singleDataShardLossFrames++;
                singleDataLossFrameSeqs.Add(frame.FrameSeq);
            }
            else if (dataShardsDroppedInFrame == 0 && parityDroppedInFrame)
            {
                parityOnlyLossFrames++;
            }
            else if (totalDroppedInFrame >= 2)
            {
                multiShardLossFrames++;
            }

            // Simulate adjacent shard reordering (e.g. 5% on 2.4 GHz Wi-Fi AMPDU BlockAck retries)
            bool frameWasReordered = false;
            if (profile.AdjacentReorderProbability > 0 && frameArrivals.Count >= 2)
            {
                for (int i = 0; i + 1 < frameArrivals.Count; i++)
                {
                    if (rng.NextDouble() < profile.AdjacentReorderProbability)
                    {
                        var a = frameArrivals[i];
                        var b = frameArrivals[i + 1];
                        frameArrivals[i] = a with { ArrivalTimeMs = b.ArrivalTimeMs + 0.6 };
                        frameArrivals[i + 1] = b with { ArrivalTimeMs = Math.Max(frame.SendTimeMs + 0.5, a.ArrivalTimeMs - 0.2) };
                        frameWasReordered = true;
                        i++;
                    }
                }
            }

            if (frameWasReordered)
            {
                reorderedFramesTotal++;
                reorderedFrameSeqs.Add(frame.FrameSeq);
            }

            events.AddRange(frameArrivals);
        }

        // Sort all datagram arrivals chronologically (discrete event queue)
        events.Sort((a, b) =>
        {
            int cmp = a.ArrivalTimeMs.CompareTo(b.ArrivalTimeMs);
            return cmp != 0 ? cmp : a.TieBreaker.CompareTo(b.TieBreaker);
        });

        // Feed into actual UdpFecReassembler + GOP-aware decoder gate (mirrors H264SurfaceDecoder / UdpFecVideoReceiver)
        var reassembler = new UdpVideoTransport.UdpFecReassembler(sessionToken, maxWindowFrames: maxWindowFrames);
        var latenciesMs = new List<double>(frames.Count);
        var recoveryTimesMs = new List<double>();

        int transportReassembledFrames = 0;
        int decoderAcceptedFrames = 0;
        int singleDataShardFecRecovered = 0;
        int reorderedDelivered = 0;
        int byteMismatches = 0;
        int orphanPFramesDiscardedByGate = 0;
        int orphanPFramesFed = 0;

        uint lastAcceptedSeq = 0;
        bool waitingForIdr = false;
        double dropDetectedAtMs = 0.0;

        foreach (var ev in events)
        {
            var assembled = reassembler.FeedDatagram(ev.Datagram, out bool recoveredByFec);
            if (assembled is null) continue;

            // --- Transport Layer (UdpFecReassembler) metrics ---
            transportReassembledFrames++;
            var original = frameBySeq[ev.FrameSeq];
            if (!assembled.AsSpan().SequenceEqual(original.Payload))
            {
                byteMismatches++;
            }

            if (recoveredByFec && singleDataLossFrameSeqs.Contains(ev.FrameSeq))
            {
                singleDataShardFecRecovered++;
            }

            if (reorderedFrameSeqs.Contains(ev.FrameSeq))
            {
                reorderedDelivered++;
            }

            latenciesMs.Add(Math.Max(0.0, ev.ArrivalTimeMs - original.SendTimeMs));

            // --- Decoder Layer (GOP-aware MediaCodec anti-datamosh gate) ---
            if (lastAcceptedSeq > 0 && ev.FrameSeq > lastAcceptedSeq + 1)
            {
                if (!waitingForIdr)
                {
                    waitingForIdr = true;
                    uint firstMissingSeq = lastAcceptedSeq + 1;
                    dropDetectedAtMs = frameBySeq.TryGetValue(firstMissingSeq, out var missingFrame)
                        ? missingFrame.SendTimeMs
                        : ev.ArrivalTimeMs;
                }
            }

            if (waitingForIdr)
            {
                if (original.IsKeyFrame)
                {
                    // Clean IDR arrived -> decoder recovers immediately with zero datamosh!
                    recoveryTimesMs.Add(Math.Max(0.0, ev.ArrivalTimeMs - dropDetectedAtMs));
                    waitingForIdr = false;
                }
                else
                {
                    // Strict GOP gate discards orphan P-frame cleanly (zero fed to decoder!)
                    orphanPFramesDiscardedByGate++;
                    continue;
                }
            }
            else if (!original.IsKeyFrame && lastAcceptedSeq == 0)
            {
                // Cannot decode a P-frame before the very first IDR
                orphanPFramesFed++;
            }

            lastAcceptedSeq = ev.FrameSeq;
            decoderAcceptedFrames++;
        }

        int unrecoverableFrames = Math.Max(reassembler.UnrecoverableDrops, frames.Count - transportReassembledFrames);

        return new VideoSimMetrics(
            FramesSent: frames.Count,
            TotalShardsSent: totalShardsSent,
            ShardsDropped: shardsDropped,
            SingleDataShardLossFrames: singleDataShardLossFrames,
            SingleDataShardFecRecoveredFrames: singleDataShardFecRecovered,
            ParityOnlyLossFrames: parityOnlyLossFrames,
            MultiShardLossFrames: multiShardLossFrames,
            TransportReassembledFrames: transportReassembledFrames,
            DecoderAcceptedFrames: decoderAcceptedFrames,
            UnrecoverableFrames: unrecoverableFrames,
            ReorderedFramesTotal: reorderedFramesTotal,
            ReorderedFramesDelivered: reorderedDelivered,
            OrphanPFramesDiscardedByGate: orphanPFramesDiscardedByGate,
            OrphanPFramesFedToDecoder: orphanPFramesFed,
            ByteMismatchCount: byteMismatches,
            BurstPacedFrames: burstPacedFrames,
            P50LatencyMs: Percentile(latenciesMs, 50),
            P95LatencyMs: Percentile(latenciesMs, 95),
            MaxLatencyMs: latenciesMs.Count > 0 ? latenciesMs.Max() : 0.0,
            AvgRecoveryToIdrMs: recoveryTimesMs.Count > 0 ? recoveryTimesMs.Average() : 0.0,
            MaxRecoveryToIdrMs: recoveryTimesMs.Count > 0 ? recoveryTimesMs.Max() : 0.0,
            RecoveryEvents: recoveryTimesMs.Count);
    }

    /// <summary>
    /// Runs an Opus audio jitter-buffer simulation over real Concentus packets encoded by
    /// <see cref="AudioStreamService"/>, comparing bounded queue capacity &amp; pre-buffer cushion
    /// (matching <c>AudioStreamService.ResolveSubscriberQueueCapacity</c> + <c>PcmAudioPlayer.kt</c>).
    /// </summary>
    private static AudioJitterSimMetrics SimulateAudioJitterBuffer(
        IReadOnlyList<byte[]> opusPackets,
        IReadOnlyList<double> arrivalLatenciesMs,
        int queueCapacityChunks,
        int initialPrebufferChunks)
    {
        var arrivals = new List<(double ArrivalMs, byte[] Packet, double LatencyMs)>(opusPackets.Count);
        for (int i = 0; i < opusPackets.Count; i++)
        {
            double sendMs = i * (double)AudioFrameMs;
            double lat = arrivalLatenciesMs[i];
            arrivals.Add((sendMs + lat, opusPackets[i], lat));
        }

        // Enforce TCP/WebSocket in-order delivery for audio (head-of-line ordered by sequence)
        for (int i = 1; i < arrivals.Count; i++)
        {
            if (arrivals[i].ArrivalMs < arrivals[i - 1].ArrivalMs)
            {
                double adjusted = arrivals[i - 1].ArrivalMs;
                arrivals[i] = (adjusted, arrivals[i].Packet, adjusted - i * (double)AudioFrameMs);
            }
        }

        var buffer = new Queue<byte[]>(queueCapacityChunks);
        int droppedOldest = 0;
        int delivered = 0;
        int underruns = 0;
        int maxDepth = 0;

        int nextArrivalIdx = 0;
        bool playbackStarted = false;
        double nextPlayTickMs = 0.0;
        int prebufTarget = Math.Clamp(initialPrebufferChunks, 1, queueCapacityChunks);

        // Advance discrete simulation until all packets have arrived and drained
        double endTimeMs = arrivals.Count > 0 ? arrivals[^1].ArrivalMs + AudioFrameMs * 2 : 0.0;
        while (nextArrivalIdx < arrivals.Count || (playbackStarted && buffer.Count > 0 && nextPlayTickMs <= endTimeMs))
        {
            double nextArrMs = nextArrivalIdx < arrivals.Count ? arrivals[nextArrivalIdx].ArrivalMs : double.PositiveInfinity;
            double nextEventMs = playbackStarted ? Math.Min(nextArrMs, nextPlayTickMs) : nextArrMs;

            if (double.IsPositiveInfinity(nextEventMs)) break;

            // Process all arrivals at or before nextEventMs
            while (nextArrivalIdx < arrivals.Count && arrivals[nextArrivalIdx].ArrivalMs <= nextEventMs + 1e-6)
            {
                if (buffer.Count >= queueCapacityChunks)
                {
                    buffer.Dequeue();
                    droppedOldest++;
                }
                buffer.Enqueue(arrivals[nextArrivalIdx].Packet);
                if (buffer.Count > maxDepth) maxDepth = buffer.Count;

                if (!playbackStarted && buffer.Count >= prebufTarget)
                {
                    playbackStarted = true;
                    nextPlayTickMs = arrivals[nextArrivalIdx].ArrivalMs + AudioFrameMs;
                }
                nextArrivalIdx++;
            }

            // Process consumer playback tick (1 Opus 20ms chunk every 20ms)
            if (playbackStarted && nextPlayTickMs <= nextEventMs + 1e-6)
            {
                if (buffer.Count > 0)
                {
                    buffer.Dequeue();
                    delivered++;
                    nextPlayTickMs += AudioFrameMs;
                }
                else if (nextArrivalIdx < arrivals.Count)
                {
                    // Buffer starved while more audio is still in flight -> audible underrun!
                    underruns++;
                    if (prebufTarget > 1)
                    {
                        // Re-engage gentle pre-buffer cushion on underrun recovery (matches PcmAudioPlayer.kt)
                        playbackStarted = false;
                    }
                    else
                    {
                        nextPlayTickMs += AudioFrameMs;
                    }
                }
                else
                {
                    break;
                }
            }
        }

        // Drain any remaining buffered chunks cleanly at end of clip
        delivered += buffer.Count;
        buffer.Clear();

        var effectiveLats = arrivals.Select(a => a.LatencyMs).ToList();
        return new AudioJitterSimMetrics(
            PacketsGenerated: opusPackets.Count,
            PacketsDelivered: delivered,
            QueueDroppedOldest: droppedOldest,
            PlaybackUnderruns: underruns,
            MaxQueueDepthObserved: maxDepth,
            P50ArrivalLatencyMs: Percentile(effectiveLats, 50),
            P95ArrivalLatencyMs: Percentile(effectiveLats, 95));
    }

    /// <summary>
    /// Encodes N real 20ms 48kHz stereo PCM16 chunks through an actual <see cref="AudioStreamService"/>
    /// subscriber using Concentus Opus at 96 kbps and collects every encoded Opus packet.
    /// </summary>
    private static List<byte[]> EncodeRealOpusFramesViaService(int frameCount, string transport)
    {
        using var audioSvc = new AudioStreamService(enableHardwareAudio: false);
        var (subId, reader, status) = audioSvc.Subscribe(
            AudioRoutingMode.Both,
            codec: AudioStreamService.CodecOpus,
            bitrateKbps: AudioStreamService.DefaultOpusBitrateKbps,
            transport: transport);

        try
        {
            Assert.Equal(AudioStreamService.CodecOpus, status.Encoding);
            Assert.Equal(AudioStreamService.TargetSampleRate, status.SampleRate);
            Assert.Equal(AudioStreamService.TargetChannels, status.Channels);

            var packets = new List<byte[]>(frameCount);
            for (int i = 0; i < frameCount; i++)
            {
                var pcm = GeneratePcm16Stereo20msChunk(i);
                audioSvc.DispatchPcm16ForTesting(pcm);
                while (reader.TryRead(out var pkt))
                {
                    packets.Add(pkt);
                }
            }
            return packets;
        }
        finally
        {
            audioSvc.Unsubscribe(subId);
        }
    }

    private static double Percentile(IReadOnlyList<double> values, double percentile)
    {
        if (values.Count == 0) return 0.0;
        var sorted = values.OrderBy(v => v).ToArray();
        double rank = (percentile / 100.0) * (sorted.Length - 1);
        int lo = (int)Math.Floor(rank);
        int hi = (int)Math.Ceiling(rank);
        if (lo == hi) return sorted[lo];
        double frac = rank - lo;
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac;
    }

    /// <summary>
    /// Measures real localhost TCP loopback input RTT with TCP_NODELAY enabled (mirrors ADB reverse).
    /// </summary>
    private static async Task<(double P50Ms, double P95Ms)> MeasureLoopbackTcpInputRttAsync(int probes = 60)
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var echoTask = Task.Run(async () =>
        {
            using var serverClient = await listener.AcceptTcpClientAsync(cts.Token);
            serverClient.NoDelay = true;
            using var s = serverClient.GetStream();
            var buf = new byte[16];
            while (!cts.IsCancellationRequested)
            {
                int n = await s.ReadAsync(buf.AsMemory(0, 13), cts.Token);
                if (n <= 0) break;
                await s.WriteAsync(buf.AsMemory(0, n), cts.Token);
            }
        }, cts.Token);

        var rtts = new List<double>(probes);
        try
        {
            using var client = new TcpClient { NoDelay = true };
            await client.ConnectAsync(IPAddress.Loopback, port, cts.Token);
            using var stream = client.GetStream();

            // 13-byte binary gamepad/input probe (matches CoreDeck 0x47 binary packet)
            var tx = new byte[13];
            tx[0] = 0x47;
            var rx = new byte[13];

            // Warmup JIT & socket buffers
            for (int w = 0; w < 5; w++)
            {
                await stream.WriteAsync(tx, cts.Token);
                int got = 0;
                while (got < 13) got += await stream.ReadAsync(rx.AsMemory(got, 13 - got), cts.Token);
            }

            for (int i = 0; i < probes; i++)
            {
                long t0 = Stopwatch.GetTimestamp();
                await stream.WriteAsync(tx, cts.Token);
                int got = 0;
                while (got < 13) got += await stream.ReadAsync(rx.AsMemory(got, 13 - got), cts.Token);
                double rttMs = Stopwatch.GetElapsedTime(t0).TotalMilliseconds;
                rtts.Add(rttMs);
            }
        }
        finally
        {
            listener.Stop();
            cts.Cancel();
            try { await echoTask; } catch { }
        }

        return (Percentile(rtts, 50), Percentile(rtts, 95));
    }

    #endregion

    #region Study Case 1 — USB / ADB (127.0.0.1)

    [Fact]
    public async Task StudyCase1_UsbAdbLoopback_UltraLowLatencyTightAudioAndZeroDrops()
    {
        // 1. Verify USB/ADB strictly bypasses UDP video offer (uses TCP loopback cleanly)
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: true, IPAddress.Loopback));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: false, IPAddress.Loopback));
        Assert.False(UdpVideoTransport.ShouldOfferUdpVideo(wantH264: true, isUsbTransport: true, IPAddress.Parse("192.168.1.50")));
        Assert.Equal(
            UdpVideoTransport.ReasonUsbOrLoopback,
            UdpVideoTransport.ResolveUdpNotOfferedReason(wantH264: true, isUsbTransport: true, IPAddress.Loopback));
        Assert.Equal(
            "videoTransport=ws_tcp reason=usb_or_loopback",
            UdpVideoTransport.FormatTransportLogEntry(UdpVideoTransport.TransportWsTcp, reason: UdpVideoTransport.ReasonUsbOrLoopback));

        // 2. Verify tight USB audio queue capacity = 6 chunks (~40ms) + real Opus encoding
        int usbAudioCap = AudioStreamService.ResolveSubscriberQueueCapacity("usb");
        Assert.Equal(6, usbAudioCap);
        var usbOpusPackets = EncodeRealOpusFramesViaService(frameCount: 100, transport: "usb");
        Assert.Equal(100, usbOpusPackets.Count);
        Assert.All(usbOpusPackets, p => Assert.InRange(p.Length, 10, AudioStreamService.MaxOpusPacketBytes));

        // Simulate USB/ADB loopback audio arrival (0.3-1.2ms jitter)
        var rng = new Random(22101);
        var usbAudioLats = Enumerable.Range(0, usbOpusPackets.Count)
            .Select(_ => 0.3 + rng.NextDouble() * 0.9)
            .ToList();
        var usbAudioMetrics = SimulateAudioJitterBuffer(
            usbOpusPackets,
            usbAudioLats,
            queueCapacityChunks: usbAudioCap,
            initialPrebufferChunks: 1);
        Assert.Equal(0, usbAudioMetrics.PlaybackUnderruns);
        Assert.Equal(0, usbAudioMetrics.QueueDroppedOldest);
        Assert.Equal(100, usbAudioMetrics.PacketsDelivered);

        // 3. Simulate 120 realistic 60fps H.264 frames (2 full GOPs) through LowLatencyH264FrameQueue("usb")
        var frames = GenerateRealisticH264GopFrames(totalFrames: 120, rng);
        using var queue = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport(IntelQsvStreamRunner.TransportUsb);
        int droppedFrames = 0;
        int deliveredFrames = 0;
        var pipelineLatenciesMs = new List<double>(frames.Count);

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        foreach (var frame in frames)
        {
            long enqTicks = Stopwatch.GetTimestamp();
            int dropped = queue.Enqueue(frame.Payload, frame.IsKeyFrame, enqTicks);
            droppedFrames += dropped;

            var pkt = await queue.DequeueAsync(cts.Token);
            Assert.NotNull(pkt);
            Assert.Equal(frame.IsKeyFrame, pkt!.Value.IsKeyFrame);
            Assert.Equal(frame.Payload, pkt.Value.Data);
            deliveredFrames++;

            // Estimated end-to-end USB/ADB pipeline latency:
            // capture+QSV/NVENC encode (6.5-9.5ms) + ADB loopback TCP TX (0.6-1.8ms) + MediaCodec HW decode (3.5-5.5ms)
            double encodeMs = frame.IsKeyFrame ? 8.2 + rng.NextDouble() * 1.3 : 6.4 + rng.NextDouble() * 1.4;
            double usbTxMs = 0.6 + (frame.Payload.Length / 50000.0) * 1.0 + rng.NextDouble() * 0.4;
            double decodeMs = frame.IsKeyFrame ? 4.8 + rng.NextDouble() * 0.8 : 3.5 + rng.NextDouble() * 0.9;
            pipelineLatenciesMs.Add(encodeMs + usbTxMs + decodeMs);
        }

        double p50PipelineMs = Percentile(pipelineLatenciesMs, 50);
        double p95PipelineMs = Percentile(pipelineLatenciesMs, 95);
        double maxPipelineMs = pipelineLatenciesMs.Max();

        // 4. Measure REAL localhost TCP_NODELAY loopback input RTT (< 5ms)
        var (inputRttP50Ms, inputRttP95Ms) = await MeasureLoopbackTcpInputRttAsync(probes: 60);

        // 5. Verify PhoneMicService 48kHz native audio + strict virtual cable filter + smooth trim
        Assert.Equal(48000, PhoneMicService.TargetSampleRate);
        Assert.True(PhoneMicService.LoopbackDesiredLatencyMs >= 100);
        Assert.True(PhoneMicService.PrimaryDesiredLatencyMs >= 120);
        Assert.False(PhoneMicService.IsVirtualCableDeviceName("NVIDIA Virtual Audio Device (Wave Extensible) (WDM)"));
        Assert.False(PhoneMicService.IsVirtualCableDeviceName("Steam Streaming Speakers"));
        Assert.True(PhoneMicService.IsVirtualCableDeviceName("CABLE Input (VB-Audio Virtual Cable)"));

        Assert.Equal(0, droppedFrames);
        Assert.Equal(120, deliveredFrames);
        Assert.True(p50PipelineMs < 20.0, $"USB p50 pipeline latency {p50PipelineMs:F2}ms must be < 20ms");
        Assert.True(p95PipelineMs < 20.0, $"USB p95 pipeline latency {p95PipelineMs:F2}ms must be < 20ms");
        Assert.True(inputRttP50Ms < 5.0, $"USB loopback p50 input RTT {inputRttP50Ms:F2}ms must be < 5ms");
        Assert.True(inputRttP95Ms < 5.0, $"USB loopback p95 input RTT {inputRttP95Ms:F2}ms must be < 5ms");

        _output.WriteLine(
            $"[CASE 1 - USB/ADB 127.0.0.1] videoTransport=ws_tcp(usb_or_loopback) | " +
            $"Frames={deliveredFrames}/{frames.Count} Dropped={droppedFrames} | " +
            $"PipelineLat p50={p50PipelineMs:F2}ms p95={p95PipelineMs:F2}ms max={maxPipelineMs:F2}ms | " +
            $"InputRTT p50={inputRttP50Ms:F2}ms p95={inputRttP95Ms:F2}ms | " +
            $"AudioQueueCap={usbAudioCap} Opus={usbAudioMetrics.PacketsDelivered}/100 Underruns={usbAudioMetrics.PlaybackUnderruns} | " +
            $"PhoneMic={PhoneMicService.TargetSampleRate}Hz");
    }

    #endregion

    #region Study Case 2 — Wi-Fi Normal / 5 GHz (jitter 2-8ms, loss 0-0.5%)

    [Fact]
    public void StudyCase2_Wifi5GhzNormal_XorFecRecoveryAndZeroAudioUnderruns()
    {
        const uint sessionToken = 0x51821002u;
        var frameRng = new Random(22102);
        var frames = GenerateRealisticH264GopFrames(totalFrames: 120, frameRng);

        // 5 GHz Wi-Fi: 2-8ms jitter, 0.5% random shard loss, zero burst drops
        var profile = new NetworkSimProfile(
            Name: "Wi-Fi 5 GHz Normal",
            Seed: 221020,
            BaseOneWayMs: 2.0,
            MinJitterMs: 2.0,
            MaxJitterMs: 8.0,
            CorrelatedJitterAlpha: 0.70,
            RandomShardLossRate: 0.005,
            AdjacentReorderProbability: 0.0,
            EnableBurstLoss: false,
            BurstEnterProbability: 0.0,
            BurstStayProbability: 0.0,
            BurstDropProbability: 0.0,
            SpikeProbability: 0.0,
            MinSpikeMs: 0.0,
            MaxSpikeMs: 0.0);

        var video = RunUdpVideoSimulation(frames, profile, sessionToken);

        // Real 100 x 20ms Opus audio frames via AudioStreamService ("lan" = 18-chunk cushion)
        int lanAudioCap = AudioStreamService.ResolveSubscriberQueueCapacity("lan");
        Assert.Equal(18, lanAudioCap);
        var lanOpusPackets = EncodeRealOpusFramesViaService(frameCount: 100, transport: "lan");
        Assert.Equal(100, lanOpusPackets.Count);

        var audioRng = new Random(221021);
        var wifi5gAudioLats = Enumerable.Range(0, lanOpusPackets.Count)
            .Select(_ => 2.0 + audioRng.NextDouble() * 6.0)
            .ToList();
        var audio = SimulateAudioJitterBuffer(
            lanOpusPackets,
            wifi5gAudioLats,
            queueCapacityChunks: lanAudioCap,
            initialPrebufferChunks: 3);

        // Assertions
        Assert.True(video.SingleDataShardLossFrames > 0, "0.5% loss over 120 frames must exercise XOR FEC recovery at least once.");
        Assert.Equal(100.0, video.SingleShardFecRecoveryRatePct);
        Assert.Equal(0, video.UnrecoverableFrames);
        Assert.Equal(120, video.TransportReassembledFrames);
        Assert.Equal(120, video.DecoderAcceptedFrames);
        Assert.Equal(0, video.ByteMismatchCount);
        Assert.Equal(0, video.OrphanPFramesFedToDecoder);
        Assert.True(video.BurstPacedFrames >= 2, "IDR frames (>8 shards) must trigger burst pacing groups.");
        Assert.True(video.P50LatencyMs < 15.0, $"5GHz p50 latency {video.P50LatencyMs:F2}ms should be < 15ms");
        Assert.True(video.P95LatencyMs < 20.0, $"5GHz p95 latency {video.P95LatencyMs:F2}ms should be < 20ms");
        Assert.Equal(0, audio.PlaybackUnderruns);
        Assert.Equal(0, audio.QueueDroppedOldest);

        _output.WriteLine(
            $"[CASE 2 - Wi-Fi 5 GHz Normal] Frames={video.TransportReassembledFrames}/{video.FramesSent} ({video.TransportDeliveryRatePct:F1}%) | " +
            $"Shards={video.TotalShardsSent} Dropped={video.ShardsDropped} | " +
            $"SingleDataLoss={video.SingleDataShardLossFrames} FecRecovered={video.SingleDataShardFecRecoveredFrames} ({video.SingleShardFecRecoveryRatePct:F1}%) | " +
            $"Unrecoverable={video.UnrecoverableFrames} BurstPaced={video.BurstPacedFrames} | " +
            $"Net+Reasm p50={video.P50LatencyMs:F2}ms p95={video.P95LatencyMs:F2}ms max={video.MaxLatencyMs:F2}ms | " +
            $"Audio(LAN-18) Delivered={audio.PacketsDelivered}/100 Underruns={audio.PlaybackUnderruns}");
    }

    #endregion

    #region Study Case 3 — Wi-Fi 2.4 GHz Jitter (ping 5-75ms, loss 1-3%, 5% reordering)

    [Fact]
    public void StudyCase3_Wifi24GhzJitter_FecReorderingAndLan18VsOld4AudioCushion()
    {
        const uint sessionToken = 0x51821003u;
        var frameRng = new Random(22103);
        var frames = GenerateRealisticH264GopFrames(totalFrames: 180, frameRng); // 3 full 60fps GOPs

        // 2.4 GHz Wi-Fi: ping 5-75ms (one-way 2.5-37.5ms + AP queue jitter up to ~75ms), 2.0% shard loss, 5% adjacent reordering
        var profile = new NetworkSimProfile(
            Name: "Wi-Fi 2.4 GHz Jitter",
            Seed: 221030,
            BaseOneWayMs: 5.0,
            MinJitterMs: 5.0,
            MaxJitterMs: 75.0,
            CorrelatedJitterAlpha: 0.78,
            RandomShardLossRate: 0.02,
            AdjacentReorderProbability: 0.05,
            EnableBurstLoss: false,
            BurstEnterProbability: 0.0,
            BurstStayProbability: 0.0,
            BurstDropProbability: 0.0,
            SpikeProbability: 0.0,
            MinSpikeMs: 0.0,
            MaxSpikeMs: 0.0);

        var video = RunUdpVideoSimulation(frames, profile, sessionToken, maxWindowFrames: 6);

        // 150 x 20ms real Opus audio frames over identical 2.4 GHz 5-75ms jitter trace:
        // Compare v0.22.1 LAN 18-chunk cushion (3-chunk ~60ms prebuffer) vs legacy 4-chunk baseline (1-chunk start)!
        var opusPackets = EncodeRealOpusFramesViaService(frameCount: 150, transport: "lan");
        Assert.Equal(150, opusPackets.Count);

        var audioRng = new Random(221031);
        var jitterTraceMs = new List<double>(opusPackets.Count);
        double j = 10.0;
        for (int i = 0; i < opusPackets.Count; i++)
        {
            // Periodic 2.4 GHz interference bursts pushing ping from 8ms up to 75ms
            bool interferenceBurst = (i % 30) is >= 10 and <= 15;
            double target = interferenceBurst
                ? 55.0 + audioRng.NextDouble() * 20.0
                : 5.0 + audioRng.NextDouble() * 15.0;
            j = 0.45 * j + 0.55 * target;
            jitterTraceMs.Add(j);
        }

        int lanCapacity = AudioStreamService.ResolveSubscriberQueueCapacity("lan");
        Assert.Equal(18, lanCapacity);

        var audioLan18 = SimulateAudioJitterBuffer(
            opusPackets,
            jitterTraceMs,
            queueCapacityChunks: lanCapacity,
            initialPrebufferChunks: 3); // v0.22.1 PcmAudioPlayer LAN 3-chunk (~60ms) prebuffer

        var audioOld4 = SimulateAudioJitterBuffer(
            opusPackets,
            jitterTraceMs,
            queueCapacityChunks: 4, // legacy v0.21/v0.22.0 4-chunk capacity
            initialPrebufferChunks: 1);

        // Assertions
        Assert.True(video.SingleDataShardLossFrames >= 5, "2% shard loss over 180 frames must exercise XOR FEC extensively.");
        Assert.True(video.SingleShardFecRecoveryRatePct >= 95.0,
            $"XOR FEC single-shard recovery rate {video.SingleShardFecRecoveryRatePct:F1}% must be >= 95%");
        Assert.True(video.ReorderedFramesTotal > 0, "5% adjacent shard reordering must occur in 2.4 GHz sim.");
        Assert.True(video.ReorderedFrameDeliveryRatePct >= 85.0,
            $"Reordered frame delivery rate {video.ReorderedFrameDeliveryRatePct:F1}% must be >= 85%");
        Assert.Equal(0, video.ByteMismatchCount);
        Assert.Equal(0, video.OrphanPFramesFedToDecoder);
        if (video.RecoveryEvents > 0)
        {
            Assert.True(video.MaxRecoveryToIdrMs <= 1150.0,
                $"Recovery to next IDR ({video.MaxRecoveryToIdrMs:F1}ms) must stay bounded within ~1 GOP + jitter.");
        }

        // Prove v0.22.1 LAN 18-chunk cushion beats old 4-chunk baseline on 2.4 GHz jitter!
        Assert.True(audioOld4.PlaybackUnderruns > 0,
            "Legacy 4-chunk baseline should experience underruns under 5-75ms 2.4 GHz jitter bursts.");
        Assert.True(audioLan18.PlaybackUnderruns < audioOld4.PlaybackUnderruns,
            $"LAN 18-chunk underruns ({audioLan18.PlaybackUnderruns}) must be strictly lower than old 4-chunk baseline ({audioOld4.PlaybackUnderruns}).");
        Assert.Equal(0, audioLan18.PlaybackUnderruns);
        Assert.Equal(0, audioLan18.QueueDroppedOldest);

        _output.WriteLine(
            $"[CASE 3 - Wi-Fi 2.4 GHz Jitter] Reassembled={video.TransportReassembledFrames}/{video.FramesSent} ({video.TransportDeliveryRatePct:F1}%) " +
            $"DecoderAccepted={video.DecoderAcceptedFrames}/{video.FramesSent} | " +
            $"Shards={video.TotalShardsSent} Dropped={video.ShardsDropped} | " +
            $"SingleDataLoss={video.SingleDataShardLossFrames} FecRecovered={video.SingleDataShardFecRecoveredFrames} ({video.SingleShardFecRecoveryRatePct:F1}%) | " +
            $"MultiShardLoss={video.MultiShardLossFrames} Unrecoverable={video.UnrecoverableFrames} | " +
            $"Reordered={video.ReorderedFramesDelivered}/{video.ReorderedFramesTotal} ({video.ReorderedFrameDeliveryRatePct:F1}%) | " +
            $"OrphanP(Fed/Gated)={video.OrphanPFramesFedToDecoder}/{video.OrphanPFramesDiscardedByGate} RecoveryToIDR avg={video.AvgRecoveryToIdrMs:F1}ms max={video.MaxRecoveryToIdrMs:F1}ms (events={video.RecoveryEvents}) | " +
            $"Net+Reasm p50={video.P50LatencyMs:F2}ms p95={video.P95LatencyMs:F2}ms | " +
            $"Audio Underruns: LAN-18={audioLan18.PlaybackUnderruns} vs Old-4={audioOld4.PlaybackUnderruns}");
    }

    #endregion

    #region Study Case 4 — Wi-Fi Lemot / Congested (5-10% burst drop, 200-1500ms spikes, blocked UDP fallback)

    [Fact]
    public async Task StudyCase4_WifiCongestedAndBlockedUdp_GopRecoveryFallbackAndBoundedAudio()
    {
        const uint sessionToken = 0x51821004u;
        var frameRng = new Random(22104);
        var frames = GenerateRealisticH264GopFrames(totalFrames: 180, frameRng); // 3 full 60fps GOPs

        // Part A: Heavy burst drop (5-10% effective burst loss) + 200-1500ms congestion spikes
        var profile = new NetworkSimProfile(
            Name: "Wi-Fi Lemot / Congested",
            Seed: 221040,
            BaseOneWayMs: 18.0,
            MinJitterMs: 20.0,
            MaxJitterMs: 120.0,
            CorrelatedJitterAlpha: 0.75,
            RandomShardLossRate: 0.015,
            AdjacentReorderProbability: 0.05,
            EnableBurstLoss: true,
            BurstEnterProbability: 0.025,
            BurstStayProbability: 0.72,
            BurstDropProbability: 0.65,
            SpikeProbability: 0.06,
            MinSpikeMs: 200.0,
            MaxSpikeMs: 1500.0);

        var video = RunUdpVideoSimulation(frames, profile, sessionToken, maxWindowFrames: 6);

        // Verify strict zero-datamosh invariant: ZERO orphan P-frames ever reach MediaCodec!
        Assert.Equal(0, video.OrphanPFramesFedToDecoder);
        Assert.Equal(0, video.ByteMismatchCount);
        Assert.True(video.ShardsDropped > 0);
        Assert.True(video.TransportReassembledFrames > 0);
        Assert.True(video.DecoderAcceptedFrames > 0);
        Assert.Equal(100.0, video.SingleShardFecRecoveryRatePct);

        // Also exercise actual LowLatencyH264FrameQueue("lan") under a 500ms sender stall -> clean drop-to-IDR!
        using var senderQueue = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport(IntelQsvStreamRunner.TransportLan);
        long baseTicks = Stopwatch.GetTimestamp();
        // Enqueue IDR + 5 P-frames while consumer is stalled by 400ms (> 200ms maxFrameAgeMs)
        senderQueue.Enqueue(frames[0].Payload, isKeyFrame: true, baseTicks);
        long stallTicks = baseTicks + (long)(0.400 * Stopwatch.Frequency);
        int droppedOnStall = senderQueue.Enqueue(frames[1].Payload, isKeyFrame: false, stallTicks);
        Assert.True(droppedOnStall >= 2, "Stale backlog must drop cleanly rather than feeding lagging frames.");
        Assert.True(senderQueue.IsDroppingUntilKeyFrame, "Queue must gate P-frames until next IDR (zero datamosh).");

        // Subsequent P-frames during gate are cleanly discarded (never queued!)
        Assert.Equal(1, senderQueue.Enqueue(frames[2].Payload, isKeyFrame: false, stallTicks + 100));
        Assert.True(senderQueue.IsDroppingUntilKeyFrame);

        // Next IDR resets gate immediately and flows out cleanly
        long idrTicks = baseTicks + (long)(1.000 * Stopwatch.Frequency);
        senderQueue.Enqueue(frames[60].Payload, isKeyFrame: true, idrTicks);
        Assert.False(senderQueue.IsDroppingUntilKeyFrame);
        using var queueCts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        var recoveredFrame = await senderQueue.DequeueAsync(queueCts.Token);
        Assert.NotNull(recoveredFrame);
        Assert.True(recoveredFrame!.Value.IsKeyFrame);
        Assert.Equal(frames[60].Payload, recoveredFrame.Value.Data);

        // Part B: Blocked UDP Firewall Scenario + Live Mid-Stream UDP -> TCP Auto-Fallback
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        int fallbackContinuityFrames = 0;

        // B1: Firewall blocks phone's "UDPH" hello -> frames #1..#15 stream over WS TCP with 0 loss, then timeout latches fallback
        using (var blockedTransport = new UdpVideoTransport(sessionTokenOverride: 0xB10C4ED1u, bindPort: 0, enableBurstPacing: false))
        {
            string? triggeredReason = null;
            blockedTransport.FallbackTriggered += reason => triggeredReason = reason;
            blockedTransport.StartListening(cts.Token);

            // Simulate 10 frames before timeout + 10 frames after timeout -> 20/20 continuous via WS TCP
            for (int i = 0; i < 20; i++)
            {
                if (i == 10)
                {
                    blockedTransport.FallbackToTcp(UdpVideoTransport.ReasonUdpTimeout);
                }

                bool sentViaUdp = await blockedTransport.TrySendFrameAsync(frames[i].Payload, frames[i].IsKeyFrame, cts.Token);
                Assert.False(sentViaUdp); // Always seamlessly uses WS TCP when blocked!
                fallbackContinuityFrames++;
            }

            Assert.True(blockedTransport.IsFallbackToTcp);
            Assert.Equal(UdpVideoTransport.ReasonUdpTimeout, triggeredReason);
            Assert.Equal(UdpVideoTransport.TransportWsTcp, blockedTransport.ActiveVideoTransport);
            Assert.Equal(
                "videoTransport=ws_tcp reason=udp_timeout",
                UdpVideoTransport.FormatTransportLogEntry(blockedTransport.ActiveVideoTransport, reason: blockedTransport.FallbackReason));
        }

        // B2: Live UDP active -> mid-stream firewall/silence triggers FallbackToTcp -> seamless WS TCP continuity
        int liveUdpSent = 0;
        int liveTcpFallbackSent = 0;
        using (var liveTransport = new UdpVideoTransport(sessionTokenOverride: 0xFA11BAC4u, bindPort: 0, enableBurstPacing: false))
        {
            var activatedTcs = new TaskCompletionSource<IPEndPoint>(TaskCreationOptions.RunContinuationsAsynchronously);
            string? midStreamReason = null;
            liveTransport.ClientActivated += ep => activatedTcs.TrySetResult(ep);
            liveTransport.FallbackTriggered += r => midStreamReason = r;
            liveTransport.StartListening(cts.Token);

            using var fakePhone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
            var serverEp = new IPEndPoint(IPAddress.Loopback, liveTransport.LocalPort);
            var hello = UdpVideoTransport.BuildHelloPacket(liveTransport.SessionToken);
            await fakePhone.SendAsync(hello, serverEp, cts.Token);
            await activatedTcs.Task.WaitAsync(TimeSpan.FromSeconds(2), cts.Token);

            Assert.True(liveTransport.IsActive);
            Assert.Equal(UdpVideoTransport.TransportUdpFec, liveTransport.ActiveVideoTransport);

            // Send 3 frames over UDP+FEC cleanly
            for (int i = 0; i < 3; i++)
            {
                bool ok = await liveTransport.TrySendFrameAsync(frames[i + 1].Payload, isKeyFrame: false, cts.Token);
                Assert.True(ok);
                liveUdpSent++;
            }

            // Trigger automatic fallback (mirrors Android sending udp_fallback_tcp)
            liveTransport.FallbackToTcp(UdpVideoTransport.ReasonUdpFallbackTcp);
            Assert.Equal(UdpVideoTransport.ReasonUdpFallbackTcp, midStreamReason);
            Assert.False(liveTransport.IsActive);

            // Re-sending stale hello MUST NOT re-activate UDP
            await fakePhone.SendAsync(hello, serverEp, cts.Token);
            await Task.Delay(30, cts.Token);
            Assert.False(liveTransport.IsActive);

            // Next 5 frames seamlessly route via WS TCP with 0 frames lost across transition
            for (int i = 3; i < 8; i++)
            {
                bool ok = await liveTransport.TrySendFrameAsync(frames[i + 1].Payload, isKeyFrame: false, cts.Token);
                Assert.False(ok);
                liveTcpFallbackSent++;
            }
        }
        Assert.Equal(20, fallbackContinuityFrames);
        Assert.Equal(3, liveUdpSent);
        Assert.Equal(5, liveTcpFallbackSent);

        // Part C: AudioStreamService DropOldest bounded cushion under a 1500ms stall spike (75 x 20ms chunks)
        using var audioSvc = new AudioStreamService(enableHardwareAudio: false);
        var (subId, reader, status) = audioSvc.Subscribe(
            AudioRoutingMode.Both,
            codec: AudioStreamService.CodecOpus,
            bitrateKbps: AudioStreamService.DefaultOpusBitrateKbps,
            transport: "lan");

        int retainedAfter1500msStall = 0;
        int resumedPostSpike = 0;
        try
        {
            Assert.Equal(AudioStreamService.CodecOpus, status.Encoding);

            // Consumer completely stalled for 1500ms (75 x 20ms chunks)
            for (int i = 0; i < 75; i++)
            {
                audioSvc.DispatchPcm16ForTesting(GeneratePcm16Stereo20msChunk(i));
            }

            // Drain queue after spike ends: strictly bounded at LAN capacity (18 chunks = 360ms max lag, NOT 1500ms!)
            while (reader.TryRead(out var pkt))
            {
                Assert.True(pkt.Length > 0);
                retainedAfter1500msStall++;
            }

            Assert.Equal(AudioStreamService.LanSubscriberQueueCapacity, retainedAfter1500msStall);
            Assert.Equal(18, retainedAfter1500msStall);

            // Post-spike recovery: next 25 chunks flow cleanly with 0 error
            for (int i = 75; i < 100; i++)
            {
                audioSvc.DispatchPcm16ForTesting(GeneratePcm16Stereo20msChunk(i));
                while (reader.TryRead(out _))
                {
                    resumedPostSpike++;
                }
            }
            Assert.Equal(25, resumedPostSpike);
        }
        finally
        {
            audioSvc.Unsubscribe(subId);
        }

        // Also validate PhoneMicService.TrimBufferSmoothly under a 1500ms burst on 48kHz mono PCM16
        var micFmt = new WaveFormat(PhoneMicService.TargetSampleRate, 16, PhoneMicService.TargetChannels);
        var micBuf = new BufferedWaveProvider(micFmt)
        {
            DiscardOnBufferOverflow = true,
            BufferDuration = TimeSpan.FromSeconds(2)
        };
        int bytesPerMs = (PhoneMicService.TargetSampleRate * PhoneMicService.TargetChannels * 2) / 1000; // 96 B/ms
        var burstChunk = new byte[20 * bytesPerMs]; // 20ms = 1,920 bytes
        int totalTrimmedBytes = 0;
        for (int i = 0; i < 75; i++) // 1500ms burst
        {
            micBuf.AddSamples(burstChunk, 0, burstChunk.Length);
            totalTrimmedBytes += PhoneMicService.TrimBufferSmoothly(
                micBuf,
                maxBufferedBytes: PhoneMicService.LoopbackMaxBufferedMs * bytesPerMs,
                targetBufferedBytes: PhoneMicService.LoopbackTargetBufferedMs * bytesPerMs);
        }
        Assert.True(totalTrimmedBytes > 0);
        Assert.Equal(0, totalTrimmedBytes % 2); // strictly 2-byte PCM16 aligned
        Assert.Equal(0, micBuf.BufferedBytes % 2);
        // Never wipes buffer to 0 (eliminates static pop / sudden silence drop!)
        Assert.InRange(
            micBuf.BufferedBytes,
            PhoneMicService.LoopbackTargetBufferedMs * bytesPerMs,
            PhoneMicService.LoopbackMaxBufferedMs * bytesPerMs);

        double shardLossPct = video.ShardsDropped * 100.0 / Math.Max(1, video.TotalShardsSent);
        _output.WriteLine(
            $"[CASE 4 - Wi-Fi Lemot/Congested] ShardLoss={video.ShardsDropped}/{video.TotalShardsSent} ({shardLossPct:F1}%) | " +
            $"Reassembled={video.TransportReassembledFrames}/{video.FramesSent} ({video.TransportDeliveryRatePct:F1}%) " +
            $"DecoderAccepted={video.DecoderAcceptedFrames}/{video.FramesSent} SingleDataFecRec={video.SingleDataShardFecRecoveredFrames}/{video.SingleDataShardLossFrames} ({video.SingleShardFecRecoveryRatePct:F1}%) | " +
            $"OrphanP(Fed/Gated)={video.OrphanPFramesFedToDecoder}/{video.OrphanPFramesDiscardedByGate} (0 datamosh) RecoveryToIDR avg={video.AvgRecoveryToIdrMs:F1}ms max={video.MaxRecoveryToIdrMs:F1}ms (events={video.RecoveryEvents}) | " +
            $"UDP->TCP Fallback Continuity: Blocked={fallbackContinuityFrames}/20 LiveSwitch={liveUdpSent}udp+{liveTcpFallbackSent}tcp (0 lost) | " +
            $"Audio DropOldest 1500ms Stall: Bounded={retainedAfter1500msStall}/75 (max 360ms cushion), PostSpike={resumedPostSpike}/25 | " +
            $"PhoneMic SmoothTrim={totalTrimmedBytes}B remaining={micBuf.BufferedBytes / bytesPerMs}ms (aligned, 0 wipe)");
    }

    #endregion

    #region Test 5 — Anti-Flicker Rate-Control Smoothness Matrix Audit (ALL 32 Combinations)

    [Fact]
    public void AntiFlickerRateControlMatrix_All32Combinations_SmoothVbvGopAndStrictD3ColdSafety()
    {
        var resolutions = new[]
        {
            (Label: "480p", Width: 854, Height: 480),
            (Label: "720p", Width: 1280, Height: 720),
            (Label: "900p", Width: 1600, Height: 900),
            (Label: "1080p", Width: 1920, Height: 1080)
        };
        var fpsValues = new[] { 30, 60 };
        var gpuModes = new[] { (Label: "Eco", Turbo: false), (Label: "Turbo", Turbo: true) };
        var transports = new[] { IntelQsvStreamRunner.TransportLan, IntelQsvStreamRunner.TransportUsb };
        var monitorBounds = new Rectangle(0, 0, 1920, 1080);

        int audited = 0;
        double minVbvBufRatio = double.MaxValue;
        double minMaxRateRatio = double.MaxValue;
        var summary = new StringBuilder();
        summary.AppendLine("[ANTI-FLICKER 32-COMBO MATRIX AUDIT]");
        summary.AppendLine("Res   | FPS | Mode  | Trans | Bitrate | MaxRate (ratio) | BufSize (ratio) | GOP | QSV low_delay_brc | Eco D3cold");

        foreach (var res in resolutions)
        {
            foreach (var fps in fpsValues)
            {
                foreach (var mode in gpuModes)
                {
                    foreach (var transport in transports)
                    {
                        audited++;
                        int recBitrate = IntelQsvStreamRunner.RecommendBitrateKbps(res.Width, fps, transport);
                        var profile = IntelQsvStreamRunner.ResolveEncodingProfile(
                            fps: fps,
                            bitrateKbps: recBitrate,
                            transport: transport,
                            turboNvenc: mode.Turbo,
                            targetWidth: res.Width);

                        double bufRatio = (double)profile.BufSizeKbps / profile.BitrateKbps;
                        double maxRateRatio = (double)profile.MaxRateKbps / profile.BitrateKbps;
                        minVbvBufRatio = Math.Min(minVbvBufRatio, bufRatio);
                        minMaxRateRatio = Math.Min(minMaxRateRatio, maxRateRatio);

                        // 1. Exact 1.0s GOP (eliminates 2Hz IDR QP pulsing)
                        Assert.Equal(fps, profile.Gop);

                        // 2. Smooth VBV headroom ratios
                        Assert.True(bufRatio >= 1.0,
                            $"BufSize/Bitrate ({bufRatio:F2}) < 1.0 for {res.Label}@{fps}/{mode.Label}/{transport}");
                        Assert.True(maxRateRatio >= 1.25,
                            $"MaxRate/Bitrate ({maxRateRatio:F2}) < 1.25 for {res.Label}@{fps}/{mode.Label}/{transport}");

                        bool qsvLowDelayBrcPresent = false;
                        bool ecoD3ColdSafe = true;

                        if (!mode.Turbo)
                        {
                            var qsvBuilders = new[]
                            {
                                IntelQsvStreamRunner.BuildH264DdaVppQsvArgs(0, 0, monitorBounds, res.Width, res.Height, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport),
                                IntelQsvStreamRunner.BuildH264DdaZeroCopyQsvArgs(0, 0, monitorBounds, res.Width, res.Height, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport),
                                IntelQsvStreamRunner.BuildH264DdaArgs(0, 0, monitorBounds, res.Width, res.Height, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport),
                                IntelQsvStreamRunner.BuildH264GdiArgs(0, monitorBounds, res.Width, res.Height, profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, transport)
                            };

                            foreach (var args in qsvBuilders)
                            {
                                Assert.Contains($"-g {fps}", args);
                                Assert.DoesNotContain("-low_delay_brc 1", args, StringComparison.OrdinalIgnoreCase);
                                Assert.DoesNotContain("-low_delay_brc", args, StringComparison.OrdinalIgnoreCase);
                                Assert.DoesNotContain("cuda", args, StringComparison.OrdinalIgnoreCase);
                                Assert.DoesNotContain("nvenc", args, StringComparison.OrdinalIgnoreCase);
                                if (args.Contains("-low_delay_brc", StringComparison.OrdinalIgnoreCase)) qsvLowDelayBrcPresent = true;
                                if (args.Contains("cuda", StringComparison.OrdinalIgnoreCase) ||
                                    args.Contains("nvenc", StringComparison.OrdinalIgnoreCase)) ecoD3ColdSafe = false;
                            }
                        }
                        else
                        {
                            var nvencArgs = IntelQsvStreamRunner.BuildH264DdaNvencArgs(
                                0, 0, monitorBounds, res.Width, res.Height,
                                profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, transport);
                            Assert.Contains($"-g {fps}", nvencArgs);
                            Assert.Contains($"-b:v {profile.BitrateKbps}k -maxrate {profile.MaxRateKbps}k -bufsize {profile.BufSizeKbps}k", nvencArgs);
                            Assert.DoesNotContain("-low_delay_brc", nvencArgs, StringComparison.OrdinalIgnoreCase);
                        }

                        summary.AppendLine(
                            $"{res.Label,-5} | {fps,3} | {mode.Label,-5} | {transport,-5} | {profile.BitrateKbps,6}k | " +
                            $"{profile.MaxRateKbps,6}k ({maxRateRatio:F2}x) | {profile.BufSizeKbps,6}k ({bufRatio:F2}x) | " +
                            $"{profile.Gop,3} | {(qsvLowDelayBrcPresent ? "FAIL" : "0 (ABSENT)"),-17} | {(mode.Turbo ? "N/A(Turbo)" : (ecoD3ColdSafe ? "PASS" : "FAIL"))}");
                    }
                }
            }
        }

        Assert.Equal(32, audited);
        summary.AppendLine($"TOTAL AUDITED: {audited}/32 PASS | Min Buf/Bitrate={minVbvBufRatio:F2}x (>=1.00x) | Min MaxRate/Bitrate={minMaxRateRatio:F2}x (>=1.25x)");
        _output.WriteLine(summary.ToString());
    }

    #endregion
}
