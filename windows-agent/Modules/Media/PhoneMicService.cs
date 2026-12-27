using NAudio.Wave;

namespace CoreDeck.Agent.Modules.Media;

public sealed record PhoneMicDeviceInfo(int DeviceNumber, string Name, bool IsVirtualCable);

public sealed record PhoneMicStatus(
    bool Streaming,
    int SampleRate,
    int Channels,
    int SelectedDeviceNumber,
    string SelectedDeviceName,
    bool VbCableDetected,
    IReadOnlyList<PhoneMicDeviceInfo> OutputDevices);

/// <summary>
/// Receives low-latency PCM16 16kHz mono microphone audio from Android ("Phone-as-Mic")
/// and plays it into VB-Cable Input (if installed, exposing the phone as a real Windows microphone
/// in Discord/Zoom/OBS) or the selected output device. Zero idle CPU when stopped.
/// </summary>
public sealed class PhoneMicService : IDisposable
{
    public const int TargetSampleRate = 16000;
    public const int TargetChannels = 1;

    private readonly object _gate = new();
    private WaveOutEvent? _waveOut;
    private BufferedWaveProvider? _buffer;
    private int _selectedDeviceNumber = -1;
    private bool _disposed;

    public PhoneMicService()
    {
        var devices = ListOutputDevices();
        var vb = devices.FirstOrDefault(d => d.IsVirtualCable);
        if (vb is not null)
        {
            _selectedDeviceNumber = vb.DeviceNumber;
        }
    }

    public static IReadOnlyList<PhoneMicDeviceInfo> ListOutputDevices()
    {
        var list = new List<PhoneMicDeviceInfo>();
        try
        {
            int count = WaveOut.DeviceCount;
            for (int i = 0; i < count; i++)
            {
                var caps = WaveOut.GetCapabilities(i);
                var name = caps.ProductName ?? $"Audio Out {i}";
                bool isCable = name.Contains("CABLE Input", StringComparison.OrdinalIgnoreCase) ||
                               name.Contains("VB-Audio", StringComparison.OrdinalIgnoreCase) ||
                               name.Contains("Virtual", StringComparison.OrdinalIgnoreCase);
                list.Add(new PhoneMicDeviceInfo(i, name, isCable));
            }
        }
        catch { }
        return list;
    }

    public PhoneMicStatus GetStatus()
    {
        var devices = ListOutputDevices();
        lock (_gate)
        {
            var sel = devices.FirstOrDefault(d => d.DeviceNumber == _selectedDeviceNumber);
            return new PhoneMicStatus(
                Streaming: _waveOut is not null,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                SelectedDeviceNumber: _selectedDeviceNumber,
                SelectedDeviceName: sel?.Name ?? "Default Speaker / Virtual Cable",
                VbCableDetected: devices.Any(d => d.IsVirtualCable),
                OutputDevices: devices);
        }
    }

    public PhoneMicStatus SelectDevice(int deviceNumber)
    {
        lock (_gate)
        {
            _selectedDeviceNumber = deviceNumber;
            if (_waveOut is not null)
            {
                StopLocked();
                StartLocked();
            }
        }
        return GetStatus();
    }

    public PhoneMicStatus Start()
    {
        lock (_gate)
        {
            if (_disposed) return GetStatus();
            StartLocked();
        }
        return GetStatus();
    }

    public void FeedPcm16(byte[] pcmBytes, int count)
    {
        if (count <= 0) return;
        lock (_gate)
        {
            if (_buffer is null) return;
            // Drop stale buffered audio if latency exceeds ~180ms to stay real-time
            if (_buffer.BufferedDuration.TotalMilliseconds > 180)
            {
                _buffer.ClearBuffer();
            }
            _buffer.AddSamples(pcmBytes, 0, count);
        }
    }

    public void Stop()
    {
        lock (_gate) StopLocked();
    }

    private void StartLocked()
    {
        if (_waveOut is not null) return;
        try
        {
            var format = new WaveFormat(TargetSampleRate, 16, TargetChannels);
            _buffer = new BufferedWaveProvider(format)
            {
                DiscardOnBufferOverflow = true,
                BufferDuration = TimeSpan.FromMilliseconds(400)
            };
            _waveOut = new WaveOutEvent
            {
                DeviceNumber = _selectedDeviceNumber,
                DesiredLatency = 60
            };
            _waveOut.Init(_buffer);
            _waveOut.Play();
        }
        catch
        {
            StopLocked();
        }
    }

    private void StopLocked()
    {
        try { _waveOut?.Stop(); } catch { }
        try { _waveOut?.Dispose(); } catch { }
        _waveOut = null;
        _buffer = null;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Stop();
    }
}
