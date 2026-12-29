using CoreDeck.Agent.Modules.Deck;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace CoreDeck.Agent.Modules.Media;

public sealed record PhoneMicDeviceInfo(int DeviceNumber, string Name, bool IsVirtualCable);

public sealed record CaptureDeviceEndpoint(string Id, string FriendlyName);

public sealed record PhoneMicDiagnostic(
    bool Streaming,
    bool VbCableDetected,
    bool CableInputDetected,
    bool CableOutputDetected,
    bool AutoSwitchedDefaultMic,
    bool LoopbackEnabled,
    string SelectedDeviceName,
    string? ActiveDefaultCaptureDevice,
    string? PreviousDefaultCaptureDevice,
    string? StatusMessage,
    double LiveLevel,
    double LiveDb);

public interface IPhoneMicCaptureSwitch
{
    CaptureDeviceEndpoint? GetDefaultCaptureDevice();
    CaptureDeviceEndpoint? FindCableOutputCaptureDevice();
    bool SetDefaultCaptureDevice(string deviceId);
    double ReadDefaultCapturePeakLevel() => 0.0;
}

public sealed class WindowsCaptureDeviceSwitcher : IPhoneMicCaptureSwitch
{
    private readonly AudioOutputSwitcher? _switcher;

    public WindowsCaptureDeviceSwitcher(AudioOutputSwitcher? switcher)
    {
        _switcher = switcher;
    }

    public CaptureDeviceEndpoint? GetDefaultCaptureDevice()
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var dev = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Multimedia);
            return new CaptureDeviceEndpoint(dev.ID, dev.FriendlyName ?? "Default Mic");
        }
        catch
        {
            return null;
        }
    }

    public CaptureDeviceEndpoint? FindCableOutputCaptureDevice()
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            var devices = enumerator.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active);
            CaptureDeviceEndpoint? fallbackVb = null;
            foreach (var dev in devices)
            {
                using (dev)
                {
                    var name = dev.FriendlyName ?? string.Empty;
                    if (name.Contains("CABLE Output", StringComparison.OrdinalIgnoreCase))
                    {
                        return new CaptureDeviceEndpoint(dev.ID, name);
                    }
                    if (fallbackVb is null &&
                        (name.Contains("VB-Audio", StringComparison.OrdinalIgnoreCase) ||
                         name.Contains("Virtual Cable", StringComparison.OrdinalIgnoreCase)))
                    {
                        fallbackVb = new CaptureDeviceEndpoint(dev.ID, name);
                    }
                }
            }
            return fallbackVb;
        }
        catch
        {
            return null;
        }
    }

    public bool SetDefaultCaptureDevice(string deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId) || _switcher is null) return false;
        return _switcher.TrySetDefaultEndpointSync(deviceId, timeoutMs: 1500);
    }

    public double ReadDefaultCapturePeakLevel()
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var dev = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Multimedia);
            return Math.Clamp(dev.AudioMeterInformation.MasterPeakValue, 0.0, 1.0);
        }
        catch
        {
            return 0.0;
        }
    }
}

public sealed record PhoneMicStatus(
    bool Streaming,
    int SampleRate,
    int Channels,
    int SelectedDeviceNumber,
    string SelectedDeviceName,
    bool VbCableDetected,
    bool LoopbackEnabled,
    IReadOnlyList<PhoneMicDeviceInfo> OutputDevices,
    bool CableInputDetected = false,
    bool CableOutputDetected = false,
    bool AutoSwitchedDefaultMic = false,
    string? ActiveDefaultCaptureDevice = null,
    string? PreviousDefaultCaptureDevice = null,
    string? StatusMessage = null);

/// <summary>
/// Receives low-latency PCM16 16kHz mono microphone audio from Android ("Phone-as-Mic").
/// Primary routing writes STRICTLY to a detected Virtual Cable (`CABLE Input` / VB-Audio)
/// and automatically switches Windows' default recording microphone to `CABLE Output` while
/// streaming (saving the previous default mic, e.g. Realtek, and restoring it cleanly on Stop).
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
    private readonly IPhoneMicCaptureSwitch? _captureSwitch;
    private readonly Func<IReadOnlyList<PhoneMicDeviceInfo>> _outputDeviceLister;
    private WaveOutEvent? _primaryWaveOut;
    private BufferedWaveProvider? _primaryBuffer;
    private WaveOutEvent? _loopbackWaveOut;
    private BufferedWaveProvider? _loopbackBuffer;
    private int _selectedDeviceNumber = -1;
    private bool _streaming;
    private bool _loopbackEnabled;
    private bool _autoSwitchedDefaultMic;
    private string? _previousCaptureDeviceId;
    private string? _previousCaptureDeviceName;
    private double _lastInputPeakLevel;
    private DateTimeOffset _lastInputPeakAtUtc = DateTimeOffset.MinValue;
    private bool _disposed;

    public PhoneMicService(
        AudioOutputSwitcher? audioSwitcher = null,
        IPhoneMicCaptureSwitch? captureSwitch = null,
        Func<IReadOnlyList<PhoneMicDeviceInfo>>? outputDeviceLister = null)
    {
        _captureSwitch = captureSwitch ?? (audioSwitcher is not null ? new WindowsCaptureDeviceSwitcher(audioSwitcher) : new WindowsCaptureDeviceSwitcher(null));
        _outputDeviceLister = outputDeviceLister ?? ListOutputDevices;

        var devices = _outputDeviceLister();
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

    public static bool IsCableOutputCaptureName(string? name)
    {
        if (string.IsNullOrWhiteSpace(name)) return false;
        return name.Contains("CABLE Output", StringComparison.OrdinalIgnoreCase) ||
               name.Contains("VB-Audio", StringComparison.OrdinalIgnoreCase);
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
        var devices = _outputDeviceLister();
        var activeCap = _captureSwitch?.GetDefaultCaptureDevice();
        var cableOut = _captureSwitch?.FindCableOutputCaptureDevice();

        lock (_gate)
        {
            var sel = devices.FirstOrDefault(d => d.DeviceNumber == _selectedDeviceNumber && d.IsVirtualCable);
            var cableInputDetected = devices.Any(d => d.IsVirtualCable);
            var cableOutputDetected = cableOut is not null;
            var vbDetected = cableInputDetected && cableOutputDetected;
            var effectiveDeviceNumber = sel?.DeviceNumber ?? -1;
            var effectiveName = sel?.Name ?? (cableInputDetected ? "VB-Audio CABLE Input" : "VB-Cable belum terpasang");

            string statusMsg;
            if (!cableInputDetected && !cableOutputDetected)
            {
                statusMsg = "VB-Cable belum terpasang. Install VB-Audio Virtual Cable agar Phone Mic muncul sebagai mikrofon Windows (Discord/Antigravity/Game).";
            }
            else if (!cableInputDetected)
            {
                statusMsg = "CABLE Input belum aktif di Sound Output Windows. Aktifkan CABLE Input di Sound Settings.";
            }
            else if (!cableOutputDetected)
            {
                statusMsg = "CABLE Output belum aktif di Recording Devices Windows. Aktifkan CABLE Output agar auto-switch mic bekerja.";
            }
            else if (_streaming && _autoSwitchedDefaultMic)
            {
                statusMsg = $"Aktif · Default mic Windows dipindah ke {cableOut!.FriendlyName}" +
                            (!string.IsNullOrWhiteSpace(_previousCaptureDeviceName)
                                ? $" (kembali ke {_previousCaptureDeviceName} saat OFF)."
                                : ".");
            }
            else if (_streaming)
            {
                statusMsg = $"Aktif di {effectiveName}.";
            }
            else
            {
                statusMsg = "VB-Cable siap. Saat Phone Mic ON, default mic Windows otomatis pindah ke CABLE Output.";
            }

            return new PhoneMicStatus(
                Streaming: _streaming,
                SampleRate: TargetSampleRate,
                Channels: TargetChannels,
                SelectedDeviceNumber: effectiveDeviceNumber,
                SelectedDeviceName: effectiveName,
                VbCableDetected: vbDetected,
                LoopbackEnabled: _loopbackEnabled,
                OutputDevices: devices,
                CableInputDetected: cableInputDetected,
                CableOutputDetected: cableOutputDetected,
                AutoSwitchedDefaultMic: _autoSwitchedDefaultMic,
                ActiveDefaultCaptureDevice: activeCap?.FriendlyName,
                PreviousDefaultCaptureDevice: _previousCaptureDeviceName,
                StatusMessage: statusMsg);
        }
    }

    public PhoneMicStatus SelectDevice(int deviceNumber)
    {
        var devices = _outputDeviceLister();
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
        var devices = _outputDeviceLister();
        var currentDefaultCap = _captureSwitch?.GetDefaultCaptureDevice();
        var cableOut = _captureSwitch?.FindCableOutputCaptureDevice();
        string? switchTargetId = null;

        lock (_gate)
        {
            if (_disposed) return GetStatus();
            _streaming = true;

            // Auto-pick virtual cable (`CABLE Input`) if one became available since startup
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

            // Prepare auto-switch default Windows recording device -> CABLE Output
            if (cableOut is not null && !string.IsNullOrWhiteSpace(cableOut.Id))
            {
                if (_previousCaptureDeviceId is null &&
                    currentDefaultCap is not null &&
                    !string.Equals(currentDefaultCap.Id, cableOut.Id, StringComparison.OrdinalIgnoreCase) &&
                    !IsCableOutputCaptureName(currentDefaultCap.FriendlyName))
                {
                    _previousCaptureDeviceId = currentDefaultCap.Id;
                    _previousCaptureDeviceName = currentDefaultCap.FriendlyName;
                }
                switchTargetId = cableOut.Id;
            }
        }

        if (switchTargetId is not null && _captureSwitch is not null)
        {
            var switched = _captureSwitch.SetDefaultCaptureDevice(switchTargetId);
            lock (_gate)
            {
                if (_streaming && switched)
                {
                    _autoSwitchedDefaultMic = true;
                }
            }
        }

        return GetStatus();
    }

    public static double LevelToDbfs(double level)
    {
        var clamped = Math.Clamp(level, 0.0, 1.0);
        if (clamped <= 0.001) return -60.0;
        return Math.Round(Math.Clamp(20.0 * Math.Log10(clamped), -60.0, 0.0), 1);
    }

    /// <summary>
    /// On-demand Live Mic Diagnostic for Settings (0% idle CPU, zero dGPU wake):
    /// reports VB-Cable status, active Windows default capture device, and real-time peak level + dBFS.
    /// </summary>
    public PhoneMicDiagnostic GetLiveDiagnostic()
    {
        var status = GetStatus();
        double osPeak = 0.0;
        try { osPeak = _captureSwitch?.ReadDefaultCapturePeakLevel() ?? 0.0; } catch { }

        double streamPeak = 0.0;
        lock (_gate)
        {
            if (_streaming && (DateTimeOffset.UtcNow - _lastInputPeakAtUtc).TotalMilliseconds <= 750)
            {
                streamPeak = _lastInputPeakLevel;
            }
        }

        var liveLevel = Math.Round(Math.Clamp(Math.Max(osPeak, streamPeak), 0.0, 1.0), 3);
        var liveDb = LevelToDbfs(liveLevel);

        return new PhoneMicDiagnostic(
            Streaming: status.Streaming,
            VbCableDetected: status.VbCableDetected,
            CableInputDetected: status.CableInputDetected,
            CableOutputDetected: status.CableOutputDetected,
            AutoSwitchedDefaultMic: status.AutoSwitchedDefaultMic,
            LoopbackEnabled: status.LoopbackEnabled,
            SelectedDeviceName: status.SelectedDeviceName,
            ActiveDefaultCaptureDevice: status.ActiveDefaultCaptureDevice,
            PreviousDefaultCaptureDevice: status.PreviousDefaultCaptureDevice,
            StatusMessage: status.StatusMessage,
            LiveLevel: liveLevel,
            LiveDb: liveDb);
    }

    public void FeedPcm16(byte[] pcmBytes, int count)
    {
        if (count <= 0) return;

        // Compute normalized RMS/peak level from incoming PCM16 mono samples for Live Mic Diagnostic
        double peak = 0.0;
        int samples = count / 2;
        if (samples > 0)
        {
            double sumSq = 0.0;
            for (int i = 0; i + 1 < count; i += 2)
            {
                short s = (short)(pcmBytes[i] | (pcmBytes[i + 1] << 8));
                double norm = s / 32768.0;
                sumSq += norm * norm;
            }
            peak = Math.Clamp(Math.Sqrt(sumSq / samples) * 2.2, 0.0, 1.0);
        }

        lock (_gate)
        {
            if (!_streaming) return;
            _lastInputPeakLevel = peak;
            _lastInputPeakAtUtc = DateTimeOffset.UtcNow;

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
        string? restoreId = null;
        lock (_gate)
        {
            _streaming = false;
            StopPrimaryLocked();
            StopLoopbackLocked();

            if (_autoSwitchedDefaultMic && !string.IsNullOrWhiteSpace(_previousCaptureDeviceId))
            {
                restoreId = _previousCaptureDeviceId;
            }
            _autoSwitchedDefaultMic = false;
            _previousCaptureDeviceId = null;
            _previousCaptureDeviceName = null;
        }

        if (restoreId is not null && _captureSwitch is not null)
        {
            try { _captureSwitch.SetDefaultCaptureDevice(restoreId); } catch { }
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
