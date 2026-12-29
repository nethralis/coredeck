using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Threading.Channels;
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
    bool PcMutedByRouting);

/// <summary>
/// Low-latency Windows system audio loopback streamer using NAudio WasapiLoopbackCapture.
/// Zero background CPU and zero dGPU wake when idle (capture only runs while a phone is connected
/// in PhoneOnly or Both mode). Automatically unmutes the PC speaker on stop/disconnect if muted by PhoneOnly mode.
/// </summary>
public sealed class AudioStreamService : IDisposable
{
    public const int TargetSampleRate = 48000;
    public const int TargetChannels = 2;
    public const int SubscriberQueueCapacity = 4;

    private readonly object _gate = new();
    private readonly ConcurrentDictionary<string, Channel<byte[]>> _subscribers = new();
    private WasapiLoopbackCapture? _capture;
    private AudioRoutingMode _mode = AudioRoutingMode.PcOnly;
    private bool _pcMutedByRouting;
    private bool _disposed;

    public static AudioRoutingMode ParseMode(string? raw)
    {
        return (raw ?? string.Empty).Trim().ToLowerInvariant() switch
        {
            "phone" or "hp" or "phone_only" or "hponly" => AudioRoutingMode.PhoneOnly,
            "both" or "all" or "pc+hp" or "pc_and_phone" => AudioRoutingMode.Both,
            _ => AudioRoutingMode.PcOnly
        };
    }

    public static string ToWireMode(AudioRoutingMode mode) => mode switch
    {
        AudioRoutingMode.PhoneOnly => "phone",
        AudioRoutingMode.Both => "both",
        _ => "pc"
    };

    public AudioRoutingStatus GetStatus()
    {
        lock (_gate)
        {
            return new AudioRoutingStatus(
                Mode: ToWireMode(_mode),
                Streaming: _capture is not null,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                ActiveClients: _subscribers.Count,
                PcMutedByRouting: _pcMutedByRouting);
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

            return new AudioRoutingStatus(
                Mode: ToWireMode(_mode),
                Streaming: _capture is not null,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                ActiveClients: _subscribers.Count,
                PcMutedByRouting: _pcMutedByRouting);
        }
    }

    public (string SubscriberId, ChannelReader<byte[]> Reader, AudioRoutingStatus Status) Subscribe(AudioRoutingMode requestedMode)
    {
        var effectiveMode = requestedMode == AudioRoutingMode.PcOnly ? AudioRoutingMode.PhoneOnly : requestedMode;
        var id = Guid.NewGuid().ToString("N");
        var ch = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(SubscriberQueueCapacity)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

        lock (_gate)
        {
            _subscribers[id] = ch;
            _mode = effectiveMode;
            EnsureCaptureStartedLocked();
            ApplyPcSpeakerMuteLocked(mute: effectiveMode == AudioRoutingMode.PhoneOnly, forceUnmute: effectiveMode == AudioRoutingMode.Both);

            var status = new AudioRoutingStatus(
                Mode: ToWireMode(_mode),
                Streaming: _capture is not null,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                ActiveClients: _subscribers.Count,
                PcMutedByRouting: _pcMutedByRouting);
            return (id, ch.Reader, status);
        }
    }

    public void Unsubscribe(string subscriberId)
    {
        if (_subscribers.TryRemove(subscriberId, out var ch))
        {
            ch.Writer.TryComplete();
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

    private void CloseAllSubscribers()
    {
        foreach (var kv in _subscribers)
        {
            if (_subscribers.TryRemove(kv.Key, out var ch))
            {
                ch.Writer.TryComplete();
            }
        }
    }

    private void EnsureCaptureStartedLocked()
    {
        if (_disposed || _capture is not null) return;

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

        foreach (var kv in _subscribers)
        {
            kv.Value.Writer.TryWrite(pcm16);
        }
    }

    private void ApplyPcSpeakerMuteLocked(bool mute, bool forceUnmute)
    {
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
