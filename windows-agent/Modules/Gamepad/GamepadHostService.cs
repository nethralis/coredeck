using System.Security.Principal;
using Nefarius.ViGEm.Client;
using Nefarius.ViGEm.Client.Targets;
using Nefarius.ViGEm.Client.Targets.Xbox360;

namespace CoreDeck.Agent.Modules.Gamepad;

public sealed record GamepadHostStatus(
    bool VigemInstalled,
    string ActiveMode,
    string EffectiveMode,
    bool IsElevated,
    bool Connected,
    bool RumbleSupported);

/// <summary>
/// Abstraction over ViGEm IXbox360Controller so unit tests verify report submission,
/// rumble feedback passthrough, and disconnect cleanup without requiring ViGEmBus driver.
/// </summary>
public interface IVirtualXboxControllerBackend : IDisposable
{
    bool IsConnected { get; }
    bool AutoSubmitReport { get; set; }
    event Action<byte, byte>? FeedbackReceived;

    void Connect();
    void Disconnect();
    void SetState(in GamepadState state);
    void ResetReport();
    void SubmitReport();
}

/// <summary>
/// Production ViGEmBus Xbox 360 virtual controller backend using Nefarius.ViGEm.Client.
/// Uses AutoSubmitReport = false so each incoming 13-byte packet produces exactly one SubmitReport() call.
/// </summary>
internal sealed class ViGEmXboxControllerBackend : IVirtualXboxControllerBackend
{
    private readonly ViGEmClient _client;
    private readonly IXbox360Controller _controller;
    private bool _connected;
    private bool _disposed;

    public bool IsConnected => _connected;

    public bool AutoSubmitReport
    {
        get => _controller.AutoSubmitReport;
        set => _controller.AutoSubmitReport = value;
    }

    public event Action<byte, byte>? FeedbackReceived;

    public ViGEmXboxControllerBackend()
    {
        _client = new ViGEmClient();
        _controller = _client.CreateXbox360Controller();
        _controller.AutoSubmitReport = false;
        _controller.FeedbackReceived += OnFeedbackReceived;
    }

    public void Connect()
    {
        if (_disposed || _connected) return;
        _controller.Connect();
        _connected = true;
    }

    public void Disconnect()
    {
        if (!_connected) return;
        _connected = false;
        try
        {
            _controller.ResetReport();
            _controller.SubmitReport();
        }
        catch { }

        try
        {
            _controller.Disconnect();
        }
        catch { }
    }

    public void SetState(in GamepadState state)
    {
        if (_disposed) return;

        _controller.SetButtonState(Xbox360Button.A, state.HasButton(GamepadButtons.A));
        _controller.SetButtonState(Xbox360Button.B, state.HasButton(GamepadButtons.B));
        _controller.SetButtonState(Xbox360Button.X, state.HasButton(GamepadButtons.X));
        _controller.SetButtonState(Xbox360Button.Y, state.HasButton(GamepadButtons.Y));
        _controller.SetButtonState(Xbox360Button.LeftShoulder, state.HasButton(GamepadButtons.LB));
        _controller.SetButtonState(Xbox360Button.RightShoulder, state.HasButton(GamepadButtons.RB));
        _controller.SetButtonState(Xbox360Button.Back, state.HasButton(GamepadButtons.Back));
        _controller.SetButtonState(Xbox360Button.Start, state.HasButton(GamepadButtons.Start));
        _controller.SetButtonState(Xbox360Button.LeftThumb, state.HasButton(GamepadButtons.L3));
        _controller.SetButtonState(Xbox360Button.RightThumb, state.HasButton(GamepadButtons.R3));
        _controller.SetButtonState(Xbox360Button.Up, state.HasButton(GamepadButtons.DPadUp));
        _controller.SetButtonState(Xbox360Button.Down, state.HasButton(GamepadButtons.DPadDown));
        _controller.SetButtonState(Xbox360Button.Left, state.HasButton(GamepadButtons.DPadLeft));
        _controller.SetButtonState(Xbox360Button.Right, state.HasButton(GamepadButtons.DPadRight));
        _controller.SetButtonState(Xbox360Button.Guide, state.HasButton(GamepadButtons.Guide));

        _controller.SetAxisValue(Xbox360Axis.LeftThumbX, state.LeftX);
        _controller.SetAxisValue(Xbox360Axis.LeftThumbY, state.LeftY);
        _controller.SetAxisValue(Xbox360Axis.RightThumbX, state.RightX);
        _controller.SetAxisValue(Xbox360Axis.RightThumbY, state.RightY);

        _controller.SetSliderValue(Xbox360Slider.LeftTrigger, state.LeftTrigger);
        _controller.SetSliderValue(Xbox360Slider.RightTrigger, state.RightTrigger);
    }

    public void ResetReport()
    {
        if (_disposed) return;
        _controller.ResetReport();
    }

    public void SubmitReport()
    {
        if (_disposed || !_connected) return;
        _controller.SubmitReport();
    }

    private void OnFeedbackReceived(object sender, Xbox360FeedbackReceivedEventArgs e)
    {
        FeedbackReceived?.Invoke(e.LargeMotor, e.SmallMotor);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try { _controller.FeedbackReceived -= OnFeedbackReceived; } catch { }
        Disconnect();
        try { _client.Dispose(); } catch { }
    }
}

/// <summary>
/// Dual-mode Windows Gamepad Host:
/// - Mode 1 ("xinput" / "auto" when ViGEmBus installed): Native virtual Xbox 360 XInput + Dual-Motor Rumble passthrough
/// - Mode 2 ("wasd" / "auto" when ViGEmBus absent): Zero-driver hardware scancode WASD + 120Hz smooth mouse + hotkeys
/// Strictly 0% idle CPU and zero dGPU wake when no controller is active.
/// </summary>
public sealed class GamepadHostService : IDisposable
{
    public const int RumbleThrottleIntervalMs = 25; // ~40Hz (within 30-50Hz target)
    public const int StalenessWatchdogMs = ScancodeFallbackMapper.StalenessWatchdogMs; // 1500ms
    public static readonly TimeSpan DefaultReconnectGrace = TimeSpan.FromSeconds(5);

    private readonly object _gate = new();
    private readonly Func<bool> _vigemProbe;
    private readonly Func<IVirtualXboxControllerBackend> _xboxBackendFactory;
    private readonly Func<long> _clockMs;
    private readonly bool _isElevated;
    private readonly ScancodeFallbackMapper _wasdMapper;

    private bool _vigemInstalled;
    private string _activeMode = "auto";
    private bool _connected;
    private IVirtualXboxControllerBackend? _xboxController;
    private long _lastRumbleSentTickMs = long.MinValue;
    private byte _lastRumbleLarge;
    private byte _lastRumbleSmall;

    private long _lastXInputPacketTickMs;
    private bool _xinputHasNonNeutralInput;
    private CancellationTokenSource? _xinputWatchdogCts;
    private Task? _xinputWatchdogTask;
    private CancellationTokenSource? _disconnectGraceCts;
    private long? _disconnectGraceDeadlineMs;
    private bool _disposed;

    public event Action<byte[]>? RumblePacketReady;

    public GamepadHostService(
        Func<bool>? vigemProbe = null,
        Func<IVirtualXboxControllerBackend>? xboxBackendFactory = null,
        IHardwareInputDispatcher? fallbackDispatcher = null,
        Func<long>? clockMs = null,
        Func<bool>? elevationCheck = null)
    {
        _vigemProbe = vigemProbe ?? TryProbeVigem;
        _xboxBackendFactory = xboxBackendFactory ?? (() => new ViGEmXboxControllerBackend());
        _clockMs = clockMs ?? (() => Environment.TickCount64);
        _isElevated = (elevationCheck ?? CheckIsElevated)();
        _vigemInstalled = SafeProbeVigem();
        _wasdMapper = new ScancodeFallbackMapper(
            dispatcher: fallbackDispatcher,
            clockMs: _clockMs,
            startBackgroundTimer: fallbackDispatcher is null);
    }

    public static bool TryProbeVigem()
    {
        try
        {
            using var client = new ViGEmClient();
            return true;
        }
        catch
        {
            // Catches VigemBusNotFoundException, DllNotFoundException, BadImageFormatException, etc.
            return false;
        }
    }

    public static bool CheckIsElevated()
    {
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            var principal = new WindowsPrincipal(identity);
            return principal.IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch
        {
            return false;
        }
    }

    public static string NormalizeMode(string? mode) => (mode ?? string.Empty).Trim().ToLowerInvariant() switch
    {
        "xinput" or "xbox" or "vigem" => "xinput",
        "wasd" or "kbm" or "keyboard" or "fallback" => "wasd",
        "off" or "disabled" or "none" => "off",
        _ => "auto"
    };

    public static byte[] BuildRumblePacket(byte large, byte small) =>
        GamepadState.BuildRumblePacket(large, small);

    public GamepadHostStatus GetStatus()
    {
        lock (_gate)
        {
            return BuildStatusLocked();
        }
    }

    public GamepadHostStatus RefreshVigemProbe()
    {
        lock (_gate)
        {
            _vigemInstalled = SafeProbeVigem();
            return BuildStatusLocked();
        }
    }

    public GamepadHostStatus SetMode(string? mode)
    {
        byte[]? stopRumble = null;
        GamepadHostStatus status;

        lock (_gate)
        {
            if (_disposed) return BuildStatusLocked();

            string normalized = NormalizeMode(mode);
            string prevEffective = ResolveEffectiveModeLocked();
            _activeMode = normalized;
            string nextEffective = ResolveEffectiveModeLocked();

            if (!string.Equals(prevEffective, nextEffective, StringComparison.Ordinal))
            {
                CancelPendingDisconnectGraceLocked();

                if (prevEffective == "wasd" || nextEffective == "off")
                {
                    _wasdMapper.ReleaseAll();
                }

                if (prevEffective == "xinput")
                {
                    stopRumble = DisconnectXboxLocked();
                }

                if (nextEffective == "off")
                {
                    _connected = false;
                }
            }

            status = BuildStatusLocked();
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }

        return status;
    }

    public bool IsDisconnectGracePending
    {
        get
        {
            lock (_gate)
            {
                return _disconnectGraceDeadlineMs.HasValue;
            }
        }
    }

    /// <summary>
    /// Eagerly connects the virtual Xbox 360 controller as soon as Monitor Mode opens
    /// when effective mode is "xinput" (ViGEm installed in "auto" or "xinput" mode),
    /// canceling any pending reconnect grace timer.
    /// </summary>
    public bool EnsureConnectedIfXInput()
    {
        lock (_gate)
        {
            if (_disposed) return false;
            CancelPendingDisconnectGraceLocked();

            if (ResolveEffectiveModeLocked() != "xinput")
            {
                return false;
            }

            if (!EnsureXboxConnectedLocked())
            {
                _vigemInstalled = false;
                return false;
            }

            _connected = true;
            try
            {
                _xboxController!.ResetReport();
                _xboxController.SubmitReport();
            }
            catch
            {
                DisconnectXboxLocked();
                _connected = false;
                return false;
            }

            return true;
        }
    }

    /// <summary>
    /// Immediately releases all active keys/mouse/sticks to neutral on WS drop,
    /// while keeping the virtual Xbox 360 controller plugged in during a brief reconnect
    /// grace window (default 5s) so Wi-Fi/4G blips don't trigger Windows USB disconnect/reconnect.
    /// </summary>
    public void ScheduleDisconnectWithGrace(TimeSpan? grace = null)
    {
        byte[]? stopRumble = null;
        TimeSpan effectiveGrace = grace ?? DefaultReconnectGrace;
        if (effectiveGrace < TimeSpan.Zero)
        {
            effectiveGrace = TimeSpan.Zero;
        }

        lock (_gate)
        {
            if (_disposed) return;

            _wasdMapper.ReleaseAll();
            CancelPendingDisconnectGraceLocked();

            if (_xboxController is not null && _xboxController.IsConnected)
            {
                try
                {
                    _xboxController.ResetReport();
                    _xboxController.SubmitReport();
                }
                catch { }
            }

            _xinputHasNonNeutralInput = false;
            StopXInputWatchdogLocked();

            if (_lastRumbleLarge != 0 || _lastRumbleSmall != 0)
            {
                _lastRumbleLarge = 0;
                _lastRumbleSmall = 0;
                stopRumble = BuildRumblePacket(0, 0);
            }

            if (effectiveGrace == TimeSpan.Zero)
            {
                var disconnectRumble = DisconnectXboxLocked();
                stopRumble ??= disconnectRumble;
                _connected = false;
            }
            else if (_xboxController is not null && _xboxController.IsConnected)
            {
                long graceMs = Math.Max(1L, (long)Math.Ceiling(effectiveGrace.TotalMilliseconds));
                _disconnectGraceDeadlineMs = _clockMs() + graceMs;
                var cts = new CancellationTokenSource();
                _disconnectGraceCts = cts;
                _ = Task.Run(() => RunDisconnectGraceAsync(cts, effectiveGrace));
            }
            else
            {
                _connected = false;
            }
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }
    }

    /// <summary>
    /// Cancels a pending reconnect grace timer (e.g., when the client reconnects in time).
    /// Returns true if a pending grace timer was cancelled.
    /// </summary>
    public bool CancelPendingDisconnectGrace()
    {
        lock (_gate)
        {
            return CancelPendingDisconnectGraceLocked();
        }
    }

    /// <summary>
    /// Deterministically checks whether the reconnect grace deadline has expired
    /// against <paramref name="nowTickMs"/> (or the injected clock) and unplugs if elapsed.
    /// </summary>
    public bool CheckDisconnectGrace(long? nowTickMs = null)
    {
        byte[]? stopRumble = null;
        bool expired = false;

        lock (_gate)
        {
            if (_disposed || !_disconnectGraceDeadlineMs.HasValue) return false;
            long now = nowTickMs ?? _clockMs();
            if (now < _disconnectGraceDeadlineMs.Value) return false;

            CancelPendingDisconnectGraceLocked();
            _wasdMapper.ReleaseAll();
            stopRumble = DisconnectXboxLocked();
            _connected = false;
            expired = true;
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }

        return expired;
    }

    /// <summary>
    /// Handles incoming binary gamepad packets from `/ws/display/stream`:
    /// - 13-byte `[0x47, ...]` Gamepad State packet (routed to XInput or WASD fallback)
    /// - 5-byte `[0x4D, dx, dy]` Gyro/Camera Mouse Delta packet (dispatched as relative mouse move)
    /// - 4-byte `[0x4B, kind, code, pressed]` Direct Keyboard/Mouse Input packet (always active unless mode=="off")
    /// </summary>
    public bool HandleBinaryPacket(ReadOnlySpan<byte> packet)
    {
        if (packet.Length == GamepadState.GyroMousePacketLength &&
            packet[0] == GamepadState.GyroMousePacketMagic)
        {
            return HandleGyroMousePacket(packet);
        }

        if (packet.Length == GamepadState.DirectInputPacketLength &&
            packet[0] == GamepadState.DirectInputPacketMagic)
        {
            return HandleDirectInputPacket(packet);
        }

        if (!GamepadState.TryParsePacket(packet, out var state))
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed) return false;

            string effective = ResolveEffectiveModeLocked();
            if (effective == "off")
            {
                return false;
            }

            CancelPendingDisconnectGraceLocked();

            if (effective == "xinput")
            {
                if (!EnsureXboxConnectedLocked())
                {
                    // Runtime failure while connecting ViGEm -> degrade safely to WASD without crashing!
                    _vigemInstalled = false;
                    if (_activeMode == "auto")
                    {
                        _connected = true;
                        _wasdMapper.ApplyState(state);
                        return true;
                    }
                    return false;
                }

                _connected = true;
                _lastXInputPacketTickMs = _clockMs();
                _xinputHasNonNeutralInput = !state.IsNeutral;

                try
                {
                    _xboxController!.SetState(state);
                    _xboxController.SubmitReport();
                }
                catch
                {
                    DisconnectXboxLocked();
                    return false;
                }

                if (_xinputHasNonNeutralInput)
                {
                    EnsureXInputWatchdogLocked();
                }
                return true;
            }

            // Mode 2: Zero-driver WASD + 120Hz smooth mouse + hardware scancode hotkeys
            _connected = true;
            _wasdMapper.ApplyState(state);
            return true;
        }
    }

    /// <summary>
    /// Handles 4-byte `[0x4B, kind, code, pressed]` direct keyboard/mouse packets.
    /// Works in ALL active modes ("auto", "xinput", "wasd") so remapped PC keys and Desktop
    /// presets operate seamlessly on Windows Desktop & Launchers even with ViGEm installed.
    /// </summary>
    public bool HandleDirectInputPacket(ReadOnlySpan<byte> packet)
    {
        if (!GamepadState.TryParseDirectInputPacket(packet, out byte kind, out byte code, out bool pressed))
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed) return false;

            if (ResolveEffectiveModeLocked() == "off")
            {
                return false;
            }

            CancelPendingDisconnectGraceLocked();

            bool handled = _wasdMapper.InjectDirectInput(kind, code, pressed);
            if (!handled) return false;

            if (kind == GamepadState.DirectInputKindReleaseAll)
            {
                if (_xboxController is not null && _xboxController.IsConnected)
                {
                    try
                    {
                        _xboxController.ResetReport();
                        _xboxController.SubmitReport();
                    }
                    catch { }
                    _xinputHasNonNeutralInput = false;
                }
            }
            else
            {
                _connected = true;
            }

            return true;
        }
    }

    public bool HandleGyroMousePacket(ReadOnlySpan<byte> packet)
    {
        if (!GamepadState.TryParseGyroMousePacket(packet, out short dx, out short dy))
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed) return false;
            CancelPendingDisconnectGraceLocked();
        }
        _wasdMapper.SendRelativeMouseDelta(dx, dy);
        return true;
    }

    public void OnClientDisconnected()
    {
        byte[]? stopRumble;
        lock (_gate)
        {
            CancelPendingDisconnectGraceLocked();
            _wasdMapper.ReleaseAll();
            stopRumble = DisconnectXboxLocked();
            _connected = false;
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }
    }

    /// <summary>
    /// Checks both WASD and XInput 1500ms staleness watchdogs. Returns true if either reset active input to neutral.
    /// </summary>
    public bool CheckWatchdog(long? nowTickMs = null)
    {
        bool tripped = _wasdMapper.CheckWatchdog(nowTickMs);

        lock (_gate)
        {
            if (!_disposed && _xboxController is not null && _xboxController.IsConnected && _xinputHasNonNeutralInput)
            {
                long now = nowTickMs ?? _clockMs();
                if (now - _lastXInputPacketTickMs >= StalenessWatchdogMs)
                {
                    try
                    {
                        _xboxController.ResetReport();
                        _xboxController.SubmitReport();
                    }
                    catch { }

                    _xinputHasNonNeutralInput = false;
                    tripped = true;
                }
            }
        }

        return tripped;
    }

    private bool SafeProbeVigem()
    {
        try
        {
            return _vigemProbe();
        }
        catch
        {
            return false;
        }
    }

    private string ResolveEffectiveModeLocked() => _activeMode switch
    {
        "off" => "off",
        "wasd" => "wasd",
        "xinput" => _vigemInstalled ? "xinput" : "off",
        _ => _vigemInstalled ? "xinput" : "wasd" // "auto"
    };

    private GamepadHostStatus BuildStatusLocked()
    {
        string effective = ResolveEffectiveModeLocked();
        bool rumbleSupported = effective == "xinput" && _vigemInstalled;
        return new GamepadHostStatus(
            VigemInstalled: _vigemInstalled,
            ActiveMode: _activeMode,
            EffectiveMode: effective,
            IsElevated: _isElevated,
            Connected: _connected,
            RumbleSupported: rumbleSupported);
    }

    private bool EnsureXboxConnectedLocked()
    {
        if (_xboxController is not null && _xboxController.IsConnected)
        {
            return true;
        }

        try
        {
            var ctrl = _xboxBackendFactory();
            ctrl.AutoSubmitReport = false;
            ctrl.FeedbackReceived += OnXboxFeedbackReceived;
            ctrl.Connect();
            _xboxController = ctrl;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private byte[]? DisconnectXboxLocked()
    {
        StopXInputWatchdogLocked();
        _xinputHasNonNeutralInput = false;

        var ctrl = _xboxController;
        _xboxController = null;
        if (ctrl is not null)
        {
            try { ctrl.FeedbackReceived -= OnXboxFeedbackReceived; } catch { }
            try
            {
                if (ctrl.IsConnected)
                {
                    ctrl.ResetReport();
                    ctrl.SubmitReport();
                    ctrl.Disconnect();
                }
            }
            catch { }

            try { ctrl.Dispose(); } catch { }
        }

        if (_lastRumbleLarge != 0 || _lastRumbleSmall != 0)
        {
            _lastRumbleLarge = 0;
            _lastRumbleSmall = 0;
            return BuildRumblePacket(0, 0);
        }

        return null;
    }

    private void OnXboxFeedbackReceived(byte largeMotor, byte smallMotor)
    {
        byte[]? packetToEmit = null;

        lock (_gate)
        {
            if (_disposed) return;

            bool isStop = largeMotor == 0 && smallMotor == 0;
            long now = _clockMs();

            if (isStop)
            {
                // ALWAYS flush (0, 0) immediately bypassing throttle so controller vibration NEVER sticks!
                _lastRumbleLarge = 0;
                _lastRumbleSmall = 0;
                packetToEmit = BuildRumblePacket(0, 0);
            }
            else if (_lastRumbleSentTickMs == long.MinValue || (now - _lastRumbleSentTickMs) >= RumbleThrottleIntervalMs)
            {
                _lastRumbleSentTickMs = now;
                _lastRumbleLarge = largeMotor;
                _lastRumbleSmall = smallMotor;
                packetToEmit = BuildRumblePacket(largeMotor, smallMotor);
            }
        }

        if (packetToEmit is not null)
        {
            EmitRumbleSafe(packetToEmit);
        }
    }

    private void EmitRumbleSafe(byte[] packet)
    {
        try
        {
            RumblePacketReady?.Invoke(packet);
        }
        catch
        {
            // Never let a disconnected WS listener crash the ViGEm feedback thread.
        }
    }

    private void EnsureXInputWatchdogLocked()
    {
        if (_xinputWatchdogCts is not null) return;

        var cts = new CancellationTokenSource();
        _xinputWatchdogCts = cts;
        _xinputWatchdogTask = Task.Run(() => RunXInputWatchdogLoopAsync(cts));
    }

    private void StopXInputWatchdogLocked()
    {
        var cts = _xinputWatchdogCts;
        _xinputWatchdogCts = null;
        _xinputWatchdogTask = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            try { cts.Dispose(); } catch { }
        }
    }

    private async Task RunXInputWatchdogLoopAsync(CancellationTokenSource myCts)
    {
        var ct = myCts.Token;
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(250));
        try
        {
            while (await timer.WaitForNextTickAsync(ct))
            {
                CheckWatchdog();

                lock (_gate)
                {
                    if (!_xinputHasNonNeutralInput || _xboxController is null || !_xboxController.IsConnected)
                    {
                        if (ReferenceEquals(_xinputWatchdogCts, myCts))
                        {
                            _xinputWatchdogCts = null;
                            _xinputWatchdogTask = null;
                        }
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Expected on disconnect / dispose.
        }
        finally
        {
            lock (_gate)
            {
                if (ReferenceEquals(_xinputWatchdogCts, myCts))
                {
                    _xinputWatchdogCts = null;
                    _xinputWatchdogTask = null;
                }
            }
            try { myCts.Dispose(); } catch { }
        }
    }

    private bool CancelPendingDisconnectGraceLocked()
    {
        bool hadPending = _disconnectGraceDeadlineMs.HasValue || _disconnectGraceCts is not null;
        _disconnectGraceDeadlineMs = null;
        var cts = _disconnectGraceCts;
        _disconnectGraceCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            try { cts.Dispose(); } catch { }
        }
        return hadPending;
    }

    private async Task RunDisconnectGraceAsync(CancellationTokenSource myCts, TimeSpan grace)
    {
        byte[]? stopRumble = null;
        try
        {
            await Task.Delay(grace, myCts.Token).ConfigureAwait(false);

            lock (_gate)
            {
                if (_disposed || !ReferenceEquals(_disconnectGraceCts, myCts))
                {
                    return;
                }

                _disconnectGraceCts = null;
                _disconnectGraceDeadlineMs = null;
                _wasdMapper.ReleaseAll();
                stopRumble = DisconnectXboxLocked();
                _connected = false;
            }
        }
        catch (OperationCanceledException)
        {
            // Expected when client reconnects or disposes before grace elapses.
        }
        finally
        {
            try { myCts.Dispose(); } catch { }
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }
    }

    public void Dispose()
    {
        byte[]? stopRumble;
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            CancelPendingDisconnectGraceLocked();
            _wasdMapper.Dispose();
            stopRumble = DisconnectXboxLocked();
            _connected = false;
        }

        if (stopRumble is not null)
        {
            EmitRumbleSafe(stopRumble);
        }
    }
}
