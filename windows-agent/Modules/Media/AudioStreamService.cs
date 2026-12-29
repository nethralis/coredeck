using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Threading.Channels;
using Concentus;
using Concentus.Enums;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace CoreDeck.Agent.Modules.Media;

public enum AudioRoutingMode
{
    PcOnly,
    PhoneOnly,
    Both
}

public sealed record AudioRoutingStatus(
    string Mode,
    bool Streaming,
    int SampleRate,
    int Channels,
    int ActiveClients,
    bool PcMutedByRouting,
    string Encoding = AudioStreamService.CodecPcm16,
    int FrameMs = AudioStreamService.OpusFrameDurationMs,
    int BitrateKbps = AudioStreamService.DefaultOpusBitrateKbps);

/// <summary>
/// Low-latency Windows system audio loopback streamer using NAudio WasapiLoopbackCapture.
/// Supports both legacy raw PCM16 (48kHz stereo) and pure-managed Opus (96-128 kbps, 20ms frames via Concentus)
/// with automatic fallback to PCM16 if Opus initialization fails.
/// Zero background CPU and zero dGPU wake when idle (capture only runs while a phone is connected
/// in PhoneOnly or Both mode). Automatically unmutes the PC speaker on stop/disconnect if muted by PhoneOnly mode.
/// </summary>
public sealed class AudioStreamService : IDisposable
{
    public const int TargetSampleRate = 48000;
    public const int TargetChannels = 2;
    public const int UsbSubscriberQueueCapacity = 6;
    public const int LanSubscriberQueueCapacity = 18;
    public const int SubscriberQueueCapacity = UsbSubscriberQueueCapacity;

    public const string CodecPcm16 = "pcm16";
    public const string CodecOpus = "opus";

    public const int OpusFrameDurationMs = 20;
    public const int OpusFrameSamplesPerChannel = TargetSampleRate * OpusFrameDurationMs / 1000; // 960
    public const int OpusFramePcmBytes = OpusFrameSamplesPerChannel * TargetChannels * sizeof(short); // 3840
    public const int DefaultOpusBitrateKbps = 96;
    public const int MinOpusBitrateKbps = 64;
    public const int MaxOpusBitrateKbps = 128;
    public const int MaxOpusPacketBytes = 1275;

    private sealed class AudioSubscriber : IDisposable
    {
        public required Channel<byte[]> Channel { get; init; }
        public required string Encoding { get; init; }
        public required int BitrateKbps { get; init; }
        public OpusStreamEncoder? OpusEncoder { get; init; }
        private readonly object _encodeGate = new();

        public void PushPcm16(byte[] pcm16)
        {
            if (OpusEncoder is null)
            {
                Channel.Writer.TryWrite(pcm16);
                return;
            }

            List<byte[]> packets;
            lock (_encodeGate)
            {
                packets = OpusEncoder.EncodePcm16Chunk(pcm16);
            }

            for (int i = 0; i < packets.Count; i++)
            {
                Channel.Writer.TryWrite(packets[i]);
            }
        }

        public void Dispose()
        {
            Channel.Writer.TryComplete();
            lock (_encodeGate)
            {
                OpusEncoder?.Dispose();
            }
        }
    }

    /// <summary>
    /// Stateful 20ms PCM16 -> Opus frame accumulator and encoder (48kHz stereo, 960 samples/ch = 3,840B PCM16 -> 1 Opus packet).
    /// Pure managed C# via Concentus with zero native DLL dependencies.
    /// </summary>
    public sealed class OpusStreamEncoder : IDisposable
    {
        private readonly IOpusEncoder _encoder;
        private readonly byte[] _pcmAccumulator = new byte[OpusFramePcmBytes];
        private readonly short[] _pcmShorts = new short[OpusFrameSamplesPerChannel * TargetChannels];
        private readonly byte[] _encodedScratch = new byte[MaxOpusPacketBytes];
        private int _accumulatedBytes;
        private bool _disposed;

        public int BitrateKbps { get; }

        private OpusStreamEncoder(IOpusEncoder encoder, int bitrateKbps)
        {
            _encoder = encoder;
            BitrateKbps = bitrateKbps;
        }

        public static OpusStreamEncoder Create(int bitrateKbps = DefaultOpusBitrateKbps)
        {
            int clampedKbps = Math.Clamp(bitrateKbps, MinOpusBitrateKbps, MaxOpusBitrateKbps);
            var encoder = OpusCodecFactory.CreateEncoder(
                TargetSampleRate,
                TargetChannels,
                OpusApplication.OPUS_APPLICATION_AUDIO);
            encoder.Bitrate = clampedKbps * 1000;
            encoder.Complexity = 5;
            encoder.UseVBR = true;
            encoder.UseConstrainedVBR = true;
            return new OpusStreamEncoder(encoder, clampedKbps);
        }

        public List<byte[]> EncodePcm16Chunk(ReadOnlySpan<byte> pcm16Chunk)
        {
            var emitted = new List<byte[]>();
            if (_disposed || pcm16Chunk.IsEmpty) return emitted;

            int offset = 0;
            while (offset < pcm16Chunk.Length)
            {
                int needed = OpusFramePcmBytes - _accumulatedBytes;
                int toCopy = Math.Min(needed, pcm16Chunk.Length - offset);
                pcm16Chunk.Slice(offset, toCopy).CopyTo(_pcmAccumulator.AsSpan(_accumulatedBytes, toCopy));
                _accumulatedBytes += toCopy;
                offset += toCopy;

                if (_accumulatedBytes == OpusFramePcmBytes)
                {
                    for (int i = 0; i < _pcmShorts.Length; i++)
                    {
                        _pcmShorts[i] = BinaryPrimitives.ReadInt16LittleEndian(_pcmAccumulator.AsSpan(i * 2, 2));
                    }

                    int encodedLen = _encoder.Encode(
                        _pcmShorts.AsSpan(),
                        OpusFrameSamplesPerChannel,
                        _encodedScratch.AsSpan(),
                        _encodedScratch.Length);

                    _accumulatedBytes = 0;

                    if (encodedLen > 0)
                    {
                        var packet = new byte[encodedLen];
                        Buffer.BlockCopy(_encodedScratch, 0, packet, 0, encodedLen);
                        emitted.Add(packet);
                    }
                }
            }

            return emitted;
        }

        public void Dispose()
        {
            _disposed = true;
            _accumulatedBytes = 0;
        }
    }

    private readonly object _gate = new();
    private readonly Func<int, OpusStreamEncoder> _opusEncoderFactory;
    private readonly bool _enableHardwareAudio;
    private readonly ConcurrentDictionary<string, AudioSubscriber> _subscribers = new();
    private WasapiLoopbackCapture? _capture;
    private AudioRoutingMode _mode = AudioRoutingMode.PcOnly;
    private bool _pcMutedByRouting;
    private bool _disposed;

    public AudioStreamService(
        Func<int, OpusStreamEncoder>? opusEncoderFactory = null,
        bool enableHardwareAudio = true)
    {
        _opusEncoderFactory = opusEncoderFactory ?? OpusStreamEncoder.Create;
        _enableHardwareAudio = enableHardwareAudio;
    }

    public static AudioRoutingMode ParseMode(string? raw)
    {
        return (raw ?? string.Empty).Trim().ToLowerInvariant() switch
        {
            "phone" or "hp" or "phone_only" or "hponly" => AudioRoutingMode.PhoneOnly,
            "both" or "all" or "pc+hp" or "pc_and_phone" => AudioRoutingMode.Both,
            _ => AudioRoutingMode.PcOnly
        };
    }

    public static string ParseCodec(string? raw)
    {
        return (raw ?? string.Empty).Trim().ToLowerInvariant() switch
        {
            "opus" => CodecOpus,
            _ => CodecPcm16
        };
    }

    public static string ToWireMode(AudioRoutingMode mode) => mode switch
    {
        AudioRoutingMode.PhoneOnly => "phone",
        AudioRoutingMode.Both => "both",
        _ => "pc"
    };

    /// <summary>
    /// Resolves adaptive per-subscriber bounded queue capacity by transport:
    /// - "usb": 6 chunks (~40ms ultra-low latency)
    /// - "lan" / Wi-Fi / default: 18 chunks (~140ms cushion against Wi-Fi jitter)
    /// </summary>
    public static int ResolveSubscriberQueueCapacity(string? transport)
    {
        var normalized = (transport ?? string.Empty).Trim().ToLowerInvariant();
        return normalized == "usb" ? UsbSubscriberQueueCapacity : LanSubscriberQueueCapacity;
    }

    public AudioRoutingStatus GetStatus()
    {
        lock (_gate)
        {
            return BuildStatusLocked();
        }
    }

    public AudioRoutingStatus SetMode(AudioRoutingMode mode)
    {
        lock (_gate)
        {
            _mode = mode;
            if (mode == AudioRoutingMode.PcOnly)
            {
                StopCaptureLocked();
                ApplyPcSpeakerMuteLocked(mute: false, forceUnmute: true);
                CloseAllSubscribers();
            }
            else if (mode == AudioRoutingMode.PhoneOnly)
            {
                if (_subscribers.Count > 0)
                {
                    EnsureCaptureStartedLocked();
                    ApplyPcSpeakerMuteLocked(mute: true, forceUnmute: false);
                }
            }
            else // Both
            {
                if (_subscribers.Count > 0)
                {
                    EnsureCaptureStartedLocked();
                }
                ApplyPcSpeakerMuteLocked(mute: false, forceUnmute: true);
            }

            return BuildStatusLocked();
        }
    }

    public (string SubscriberId, ChannelReader<byte[]> Reader, AudioRoutingStatus Status) Subscribe(AudioRoutingMode requestedMode)
        => Subscribe(requestedMode, codec: CodecPcm16, bitrateKbps: DefaultOpusBitrateKbps, transport: null);

    public (string SubscriberId, ChannelReader<byte[]> Reader, AudioRoutingStatus Status) Subscribe(
        AudioRoutingMode requestedMode,
        string? codec,
        int bitrateKbps = DefaultOpusBitrateKbps,
        string? transport = null)
    {
        var effectiveMode = requestedMode == AudioRoutingMode.PcOnly ? AudioRoutingMode.PhoneOnly : requestedMode;
        var requestedCodec = ParseCodec(codec);
        int clampedBitrate = Math.Clamp(bitrateKbps, MinOpusBitrateKbps, MaxOpusBitrateKbps);
        int queueCapacity = ResolveSubscriberQueueCapacity(transport);

        OpusStreamEncoder? opusEncoder = null;
        string negotiatedEncoding = CodecPcm16;

        if (requestedCodec == CodecOpus)
        {
            try
            {
                opusEncoder = _opusEncoderFactory(clampedBitrate);
                negotiatedEncoding = CodecOpus;
            }
            catch
            {
                opusEncoder = null;
                negotiatedEncoding = CodecPcm16;
            }
        }

        var id = Guid.NewGuid().ToString("N");
        var ch = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(queueCapacity)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

        var subscriber = new AudioSubscriber
        {
            Channel = ch,
            Encoding = negotiatedEncoding,
            BitrateKbps = clampedBitrate,
            OpusEncoder = opusEncoder
        };

        lock (_gate)
        {
            _subscribers[id] = subscriber;
            _mode = effectiveMode;
            EnsureCaptureStartedLocked();
            ApplyPcSpeakerMuteLocked(mute: effectiveMode == AudioRoutingMode.PhoneOnly, forceUnmute: effectiveMode == AudioRoutingMode.Both);

            var status = new AudioRoutingStatus(
                Mode: ToWireMode(_mode),
                Streaming: _capture is not null,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                ActiveClients: _subscribers.Count,
                PcMutedByRouting: _pcMutedByRouting,
                Encoding: negotiatedEncoding,
                FrameMs: OpusFrameDurationMs,
                BitrateKbps: clampedBitrate);
            return (id, ch.Reader, status);
        }
    }

    public void Unsubscribe(string subscriberId)
    {
        if (_subscribers.TryRemove(subscriberId, out var sub))
        {
            sub.Dispose();
        }

        lock (_gate)
        {
            if (_subscribers.IsEmpty)
            {
                StopCaptureLocked();
                _mode = AudioRoutingMode.PcOnly;
                if (_pcMutedByRouting)
                {
                    ApplyPcSpeakerMuteLocked(mute: false, forceUnmute: true);
                }
            }
        }
    }

    /// <summary>
    /// Dispatches a 48kHz stereo PCM16 buffer directly through all active subscribers (Opus or PCM16).
    /// Used by WASAPI capture callback and deterministic unit tests.
    /// </summary>
    public void DispatchPcm16ForTesting(byte[] pcm16)
    {
        if (pcm16.Length == 0 || _subscribers.IsEmpty) return;

        foreach (var kv in _subscribers)
        {
            kv.Value.PushPcm16(pcm16);
        }
    }

    private AudioRoutingStatus BuildStatusLocked()
    {
        string encoding = CodecPcm16;
        int bitrateKbps = DefaultOpusBitrateKbps;
        foreach (var kv in _subscribers)
        {
            if (kv.Value.Encoding == CodecOpus)
            {
                encoding = CodecOpus;
                bitrateKbps = kv.Value.BitrateKbps;
                break;
            }
        }

        return new AudioRoutingStatus(
            Mode: ToWireMode(_mode),
            Streaming: _capture is not null,
            SampleRate: TargetSampleRate,
            Channels: TargetChannels,
            ActiveClients: _subscribers.Count,
            PcMutedByRouting: _pcMutedByRouting,
            Encoding: encoding,
            FrameMs: OpusFrameDurationMs,
            BitrateKbps: bitrateKbps);
    }

    private void CloseAllSubscribers()
    {
        foreach (var kv in _subscribers)
        {
            if (_subscribers.TryRemove(kv.Key, out var sub))
            {
                sub.Dispose();
            }
        }
    }

    private void EnsureCaptureStartedLocked()
    {
        if (!_enableHardwareAudio || _disposed || _capture is not null) return;

        try
        {
            var capture = new WasapiLoopbackCapture();
            capture.DataAvailable += OnCaptureDataAvailable;
            capture.RecordingStopped += OnCaptureStopped;
            capture.StartRecording();
            _capture = capture;
        }
        catch
        {
            _capture = null;
        }
    }

    private void StopCaptureLocked()
    {
        var cap = _capture;
        _capture = null;
        if (cap is null) return;

        try
        {
            cap.DataAvailable -= OnCaptureDataAvailable;
            cap.RecordingStopped -= OnCaptureStopped;
            cap.StopRecording();
        }
        catch { }

        try { cap.Dispose(); } catch { }
    }

    private void OnCaptureStopped(object? sender, StoppedEventArgs e)
    {
        lock (_gate)
        {
            if (ReferenceEquals(_capture, sender))
            {
                _capture = null;
            }
        }
    }

    private void OnCaptureDataAvailable(object? sender, WaveInEventArgs e)
    {
        if (e.BytesRecorded <= 0 || _subscribers.IsEmpty) return;

        var format = (sender as WasapiLoopbackCapture)?.WaveFormat;
        if (format is null) return;

        var pcm16 = ConvertToPcm16Stereo(e.Buffer, e.BytesRecorded, format, TargetSampleRate);
        if (pcm16.Length == 0) return;

        DispatchPcm16ForTesting(pcm16);
    }

    private void ApplyPcSpeakerMuteLocked(bool mute, bool forceUnmute)
    {
        if (!_enableHardwareAudio)
        {
            if (mute)
            {
                _pcMutedByRouting = true;
            }
            else if (forceUnmute || _pcMutedByRouting)
            {
                _pcMutedByRouting = false;
            }
            return;
        }

        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);

            if (mute)
            {
                device.AudioEndpointVolume.Mute = true;
                _pcMutedByRouting = true;
            }
            else if (forceUnmute || _pcMutedByRouting)
            {
                device.AudioEndpointVolume.Mute = false;
                _pcMutedByRouting = false;
            }
        }
        catch
        {
            // Ignore when no default playback device is present (e.g., headless CI test).
        }
    }

    /// <summary>
    /// Converts arbitrary WASAPI loopback buffers (typically 32-bit IEEE float stereo/multi-channel
    /// at 44.1kHz or 48kHz) into compact 16-bit signed little-endian stereo PCM at [targetSampleRate].
    /// </summary>
    public static byte[] ConvertToPcm16Stereo(
        byte[] src,
        int bytesRecorded,
        WaveFormat format,
        int targetSampleRate = TargetSampleRate)
    {
        if (bytesRecorded <= 0 || format.Channels <= 0 || format.SampleRate <= 0)
        {
            return Array.Empty<byte>();
        }

        int channels = format.Channels;
        bool isFloat = format.Encoding == WaveFormatEncoding.IeeeFloat ||
                       (format.Encoding == WaveFormatEncoding.Extensible && format.BitsPerSample == 32);
        int bytesPerSample = Math.Max(1, format.BitsPerSample / 8);
        int frameBytes = bytesPerSample * channels;
        if (frameBytes <= 0) return Array.Empty<byte>();

        int srcFrames = bytesRecorded / frameBytes;
        if (srcFrames <= 0) return Array.Empty<byte>();

        // Decode source frames into interleaved float stereo [L0, R0, L1, R1, ...]
        var stereoFloat = new float[srcFrames * 2];
        for (int f = 0; f < srcFrames; f++)
        {
            int frameOffset = f * frameBytes;
            float left = ReadSampleNormalized(src, frameOffset, isFloat, bytesPerSample);
            float right = channels >= 2
                ? ReadSampleNormalized(src, frameOffset + bytesPerSample, isFloat, bytesPerSample)
                : left;
            stereoFloat[f * 2] = left;
            stereoFloat[f * 2 + 1] = right;
        }

        // Fast path: sample rate already matches target (typical 48kHz -> 48kHz)
        if (format.SampleRate == targetSampleRate)
        {
            return PackFloatStereoToPcm16(stereoFloat, srcFrames);
        }

        // Linear interpolation resampler for 44.1kHz / 96kHz devices -> 48kHz target
        double ratio = (double)targetSampleRate / format.SampleRate;
        int dstFrames = Math.Max(1, (int)Math.Round(srcFrames * ratio));
        var resampled = new float[dstFrames * 2];
        double step = (double)(srcFrames - 1) / Math.Max(1, dstFrames - 1);

        for (int i = 0; i < dstFrames; i++)
        {
            double pos = i * step;
            int idx0 = Math.Clamp((int)pos, 0, srcFrames - 1);
            int idx1 = Math.Min(idx0 + 1, srcFrames - 1);
            float frac = (float)(pos - idx0);

            resampled[i * 2] = stereoFloat[idx0 * 2] * (1f - frac) + stereoFloat[idx1 * 2] * frac;
            resampled[i * 2 + 1] = stereoFloat[idx0 * 2 + 1] * (1f - frac) + stereoFloat[idx1 * 2 + 1] * frac;
        }

        return PackFloatStereoToPcm16(resampled, dstFrames);
    }

    private static float ReadSampleNormalized(byte[] buffer, int offset, bool isFloat, int bytesPerSample)
    {
        if (offset + bytesPerSample > buffer.Length) return 0f;
        if (isFloat && bytesPerSample == 4)
        {
            return BinaryPrimitives.ReadSingleLittleEndian(buffer.AsSpan(offset, 4));
        }
        if (bytesPerSample == 2)
        {
            return BinaryPrimitives.ReadInt16LittleEndian(buffer.AsSpan(offset, 2)) / 32768f;
        }
        if (bytesPerSample == 4)
        {
            return BinaryPrimitives.ReadInt32LittleEndian(buffer.AsSpan(offset, 4)) / 2147483648f;
        }
        return 0f;
    }

    private static byte[] PackFloatStereoToPcm16(float[] stereoFloat, int frameCount)
    {
        var output = new byte[frameCount * 4];
        for (int i = 0; i < frameCount * 2; i++)
        {
            float clamped = Math.Clamp(stereoFloat[i], -1.0f, 1.0f);
            short sample = (short)Math.Round(clamped * 32767f);
            BinaryPrimitives.WriteInt16LittleEndian(output.AsSpan(i * 2, 2), sample);
        }
        return output;
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            StopCaptureLocked();
            CloseAllSubscribers();
            if (_pcMutedByRouting)
            {
                ApplyPcSpeakerMuteLocked(mute: false, forceUnmute: true);
            }
        }
    }
}
