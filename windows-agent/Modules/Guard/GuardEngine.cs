using System.Windows.Forms;
using Microsoft.Win32;

namespace CoreDeck.Agent.Modules.Guard;

public sealed record GuardConfig(
    bool Enabled,
    bool AlertOnUnlock,
    bool AlertOnUsbArrival,
    bool AlertOnChargerUnplug,
    bool AutoCaptureWebcam);

public sealed record GuardAlertItem(
    string Id,
    string EventType,
    string Title,
    string Detail,
    DateTimeOffset TimestampUtc,
    bool HasSnapshot);

public sealed record GuardStatusSnapshot(
    GuardConfig Config,
    bool AlarmRinging,
    bool HasLatestSnapshot,
    IReadOnlyList<GuardAlertItem> Alerts);

/// <summary>
/// Event-driven Guard Mode engine.
/// Listens strictly to Windows OS events (SessionSwitch, WM_DEVICECHANGE, PowerModeChanged) — zero polling loops.
/// </summary>
public sealed class GuardEngine : IDisposable
{
    private const int MaxAlerts = 25;
    private static readonly TimeSpan UsbDebounceWindow = TimeSpan.FromSeconds(2);

    private readonly AlarmService _alarm;
    private readonly WebcamCaptureService _webcam;
    private readonly TimeProvider _timeProvider;
    private readonly object _gate = new();
    private readonly LinkedList<GuardAlertItem> _alerts = new();

    private GuardConfig _config = new(
        Enabled: false,
        AlertOnUnlock: true,
        AlertOnUsbArrival: true,
        AlertOnChargerUnplug: true,
        AutoCaptureWebcam: false);

    private byte[]? _latestSnapshotJpeg;
    private DateTimeOffset _lastUsbAlertUtc = DateTimeOffset.MinValue;
    private bool _wasAcOnline;
    private UsbArrivalWindow? _usbWindow;
    private bool _osEventsSubscribed;
    private bool _disposed;

    public event Action<GuardAlertItem>? AlertRaised;

    public GuardEngine(
        AlarmService alarm,
        WebcamCaptureService webcam,
        TimeProvider? timeProvider = null)
    {
        _alarm = alarm;
        _webcam = webcam;
        _timeProvider = timeProvider ?? TimeProvider.System;
        _wasAcOnline = SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Online;
    }

    public void StartEventListeners()
    {
        if (_osEventsSubscribed) return;
        _osEventsSubscribed = true;
        SystemEvents.SessionSwitch += OnSessionSwitch;
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        _usbWindow = new UsbArrivalWindow(() => HandleOsEvent("usb_inserted", "Perangkat USB Baru", "Terdeteksi perangkat USB baru dicolokkan ke laptop."));
    }

    public GuardStatusSnapshot GetStatus()
    {
        lock (_gate)
        {
            return new GuardStatusSnapshot(
                _config,
                _alarm.IsRinging,
                _latestSnapshotJpeg is not null,
                _alerts.ToList());
        }
    }

    public GuardStatusSnapshot UpdateConfig(GuardConfig next)
    {
        lock (_gate)
        {
            _config = next;
            if (!next.Enabled)
            {
                _alarm.Stop();
            }
        }
        return GetStatus();
    }

    public void ClearAlerts()
    {
        lock (_gate)
        {
            _alerts.Clear();
        }
    }

    public byte[]? GetLatestSnapshotJpeg()
    {
        lock (_gate)
        {
            return _latestSnapshotJpeg;
        }
    }

    public async Task<WebcamCaptureResult> CaptureManualSnapshotAsync(CancellationToken ct = default)
    {
        var result = await _webcam.CaptureSingleFrameJpegAsync(ct);
        if (result.Success && result.JpegBytes is not null)
        {
            lock (_gate)
            {
                _latestSnapshotJpeg = result.JpegBytes;
            }
        }
        return result;
    }

    /// <summary>
    /// Processes a Guard trigger event cleanly (also callable from unit tests).
    /// </summary>
    public GuardAlertItem? HandleOsEvent(string eventType, string title, string detail)
    {
        bool shouldCaptureWebcam;
        lock (_gate)
        {
            if (!_config.Enabled) return null;

            if (eventType == "unlock" && !_config.AlertOnUnlock) return null;
            if (eventType == "charger_unplugged" && !_config.AlertOnChargerUnplug) return null;
            if (eventType == "usb_inserted")
            {
                if (!_config.AlertOnUsbArrival) return null;
                var now = _timeProvider.GetUtcNow();
                if (now - _lastUsbAlertUtc < UsbDebounceWindow) return null;
                _lastUsbAlertUtc = now;
            }

            shouldCaptureWebcam = _config.AutoCaptureWebcam;
        }

        var alert = new GuardAlertItem(
            Guid.NewGuid().ToString("N")[..12],
            eventType,
            title,
            detail,
            _timeProvider.GetUtcNow(),
            HasSnapshot: false);

        lock (_gate)
        {
            _alerts.AddFirst(alert);
            while (_alerts.Count > MaxAlerts)
            {
                _alerts.RemoveLast();
            }
        }

        AlertRaised?.Invoke(alert);

        if (shouldCaptureWebcam)
        {
            _ = Task.Run(async () =>
            {
                var snap = await CaptureManualSnapshotAsync();
                if (snap.Success)
                {
                    var updated = alert with { HasSnapshot = true };
                    AlertRaised?.Invoke(updated);
                }
            });
        }

        return alert;
    }

    private void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
    {
        if (e.Reason == SessionSwitchReason.SessionUnlock)
        {
            HandleOsEvent("unlock", "Laptop Di-Unlock", $"Windows di-unlock pada {DateTime.Now:HH:mm:ss}.");
        }
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode != PowerModes.StatusChange) return;
        var isNowOnline = SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Online;
        if (_wasAcOnline && !isNowOnline)
        {
            HandleOsEvent("charger_unplugged", "Charger Dicabut", $"Adapter listrik dicabut pada {DateTime.Now:HH:mm:ss}.");
        }
        _wasAcOnline = isNowOnline;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_osEventsSubscribed)
        {
            SystemEvents.SessionSwitch -= OnSessionSwitch;
            SystemEvents.PowerModeChanged -= OnPowerModeChanged;
            _osEventsSubscribed = false;
        }
        _usbWindow?.Dispose();
        _usbWindow = null;
        _alarm.Dispose();
    }

    private sealed class UsbArrivalWindow : NativeWindow, IDisposable
    {
        private const int WmDeviceChange = 0x0219;
        private const int DbtDeviceArrival = 0x8000;
        private static readonly IntPtr HwndMessage = new(-3);

        private readonly Action _onUsbInserted;

        public UsbArrivalWindow(Action onUsbInserted)
        {
            _onUsbInserted = onUsbInserted;
            CreateHandle(new CreateParams
            {
                Caption = "CoreDeck.UsbArrivalListener",
                Parent = HwndMessage
            });
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WmDeviceChange && m.WParam.ToInt32() == DbtDeviceArrival)
            {
                _onUsbInserted();
            }
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (Handle != IntPtr.Zero)
            {
                DestroyHandle();
            }
        }
    }
}
