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
    bool LoopbackEnabled,
    IReadOnlyList<PhoneMicDeviceInfo> OutputDevices);

/// <summary>
/// Receives low-latency PCM16 16kHz mono microphone audio from Android ("Phone-as-Mic").
/// Primary routing writes STRICTLY to a detected Virtual Cable (CABLE Input / VB-Audio / Virtual Mic)
/// and NEVER falls back to PC speakers so there is zero unintended loopback/echo.
/// An independent opt-in LoopbackEnabled toggle (default OFF) uses a separate low-latency direct
/// NAudio WaveOutEvent (DeviceNumber = -1, DesiredLatency = 45ms) for clean mic-check / intercom.
/// </summary>
public sealed class PhoneMicService : IDisposable
{
    public const int TargetSampleRate = 16000;
    public const int TargetChannels = 1;
    public const int LoopbackDesiredLatencyMs = 45;
    public const int PrimaryDesiredLatencyMs = 60;

    private readonly object _gate = new();
    private WaveOutEvent? _primaryWaveOut;
    private BufferedWaveProvider? _primaryBuffer;
    private WaveOutEvent? _loopbackWaveOut;
    private BufferedWaveProvider? _loopbackBuffer;
    private int _selectedDeviceNumber = -1;
    private bool _streaming;
    private bool _loopbackEnabled;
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

    public static bool IsVirtualCableDeviceName(string? name)
    {
        if (string.IsNullOrWhiteSpace(name)) return false;
        return name.Contains("CABLE Input", StringComparison.OrdinalIgnoreCase) ||
               name.Contains("VB-Audio", StringComparison.OrdinalIgnoreCase) ||
               name.Contains("Virtual", StringComparison.OrdinalIgnoreCase);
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
                list.Add(new PhoneMicDeviceInfo(i, name, IsVirtualCableDeviceName(name)));
            }
        }
        catch { }
        return list;
    }

    public bool LoopbackEnabled
    {
        get
        {
            lock (_gate) return _loopbackEnabled;
        }
    }

    public PhoneMicStatus GetStatus()
    {
        var devices = ListOutputDevices();
        lock (_gate)
        {
            var sel = devices.FirstOrDefault(d => d.DeviceNumber == _selectedDeviceNumber && d.IsVirtualCable);
            var vbDetected = devices.Any(d => d.IsVirtualCable);
            var effectiveDeviceNumber = sel?.DeviceNumber ?? -1;
            var effectiveName = sel?.Name ?? (vbDetected ? "Virtual Cable Available" : "No Virtual Cable (Silent)");
            return new PhoneMicStatus(
                Streaming: _streaming,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                SelectedDeviceNumber: effectiveDeviceNumber,
                SelectedDeviceName: effectiveName,
                VbCableDetected: vbDetected,
                LoopbackEnabled: _loopbackEnabled,
                OutputDevices: devices);
        }
    }

    public PhoneMicStatus SelectDevice(int deviceNumber)
    {
        var devices = ListOutputDevices();
        lock (_gate)
        {
            // Strict no-loopback rule: primary mic sink ONLY accepts a virtual cable device, NEVER PC speakers.
            var match = devices.FirstOrDefault(d => d.DeviceNumber == deviceNumber && d.IsVirtualCable);
            _selectedDeviceNumber = match?.DeviceNumber ?? -1;
            if (_streaming)
            {
                StopPrimaryLocked();
                StartPrimaryLocked(devices);
            }
        }
        return GetStatus();
    }

    public PhoneMicStatus SetLoopback(bool enabled)
    {
        lock (_gate)
        {
            if (_disposed) return GetStatus();
            _loopbackEnabled = enabled;
            if (_streaming)
            {
                if (enabled)
                {
                    StartLoopbackLocked();
                }
                else
                {
                    StopLoopbackLocked();
                }
            }
            else if (!enabled)
            {
                StopLoopbackLocked();
            }
        }
        return GetStatus();
    }

    public PhoneMicStatus Start()
    {
        var devices = ListOutputDevices();
        lock (_gate)
        {
            if (_disposed) return GetStatus();
            _streaming = true;

            // Auto-pick virtual cable if one became available since startup
            if (_selectedDeviceNumber < 0 || !devices.Any(d => d.DeviceNumber == _selectedDeviceNumber && d.IsVirtualCable))
            {
                var vb = devices.FirstOrDefault(d => d.IsVirtualCable);
                _selectedDeviceNumber = vb?.DeviceNumber ?? -1;
            }

            StartPrimaryLocked(devices);
            if (_loopbackEnabled)
            {
                StartLoopbackLocked();
            }
            else
            {
                StopLoopbackLocked();
            }
        }
        return GetStatus();
    }

    public void FeedPcm16(byte[] pcmBytes, int count)
    {
        if (count <= 0) return;
        lock (_gate)
        {
            if (!_streaming) return;

            if (_primaryBuffer is not null)
            {
                if (_primaryBuffer.BufferedDuration.TotalMilliseconds > 180)
                {
                    _primaryBuffer.ClearBuffer();
                }
                _primaryBuffer.AddSamples(pcmBytes, 0, count);
            }

            if (_loopbackEnabled && _loopbackBuffer is not null)
            {
                if (_loopbackBuffer.BufferedDuration.TotalMilliseconds > 120)
                {
                    _loopbackBuffer.ClearBuffer();
                }
                _loopbackBuffer.AddSamples(pcmBytes, 0, count);
            }
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _streaming = false;
            StopPrimaryLocked();
            StopLoopbackLocked();
        }
    }

    private void StartPrimaryLocked(IReadOnlyList<PhoneMicDeviceInfo> devices)
    {
        if (_primaryWaveOut is not null) return;
        // Strict guard: never open default PC speakers (-1) or non-virtual device as primary mic sink!
        var target = devices.FirstOrDefault(d => d.DeviceNumber == _selectedDeviceNumber && d.IsVirtualCable);
        if (target is null)
        {
            return;
        }

        try
        {
            var format = new WaveFormat(TargetSampleRate, 16, TargetChannels);
            _primaryBuffer = new BufferedWaveProvider(format)
            {
                DiscardOnBufferOverflow = true,
                BufferDuration = TimeSpan.FromMilliseconds(400)
            };
            _primaryWaveOut = new WaveOutEvent
            {
                DeviceNumber = target.DeviceNumber,
                DesiredLatency = PrimaryDesiredLatencyMs
            };
            _primaryWaveOut.Init(_primaryBuffer);
            _primaryWaveOut.Play();
        }
        catch
        {
            StopPrimaryLocked();
        }
    }

    private void StartLoopbackLocked()
    {
        if (_loopbackWaveOut is not null) return;
        try
        {
            var format = new WaveFormat(TargetSampleRate, 16, TargetChannels);
            _loopbackBuffer = new BufferedWaveProvider(format)
            {
                DiscardOnBufferOverflow = true,
                BufferDuration = TimeSpan.FromMilliseconds(300)
            };
            _loopbackWaveOut = new WaveOutEvent
            {
                DeviceNumber = -1,
                DesiredLatency = LoopbackDesiredLatencyMs
            };
            _loopbackWaveOut.Init(_loopbackBuffer);
            _loopbackWaveOut.Play();
        }
        catch
        {
            StopLoopbackLocked();
        }
    }

    private void StopPrimaryLocked()
    {
        try { _primaryWaveOut?.Stop(); } catch { }
        try { _primaryWaveOut?.Dispose(); } catch { }
        _primaryWaveOut = null;
        _primaryBuffer = null;
    }

    private void StopLoopbackLocked()
    {
        try { _loopbackWaveOut?.Stop(); } catch { }
        try { _loopbackWaveOut?.Dispose(); } catch { }
        _loopbackWaveOut = null;
        _loopbackBuffer = null;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Stop();
    }
}
