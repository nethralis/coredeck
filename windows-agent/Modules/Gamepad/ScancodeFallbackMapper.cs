using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Gamepad;

public enum GamepadMouseButton
{
    Left,
    Right,
    Middle
}

public interface IHardwareInputDispatcher
{
    void SendScanCodeKey(ushort virtualKey, ushort scanCode, bool isExtended, uint dwFlags, bool keyDown);
    void SendMouseButton(GamepadMouseButton button, bool isDown);
    void SendRelativeMouseMove(int dx, int dy);
}

/// <summary>
/// Pure Win32 SendInput dispatcher using hardware scancodes (KEYEVENTF_SCANCODE) and relative mouse deltas
/// so DirectX / UE4 / Unity games (WuWa, Genshin, etc.) reliably accept synthetic input.
/// Strictly zero global hooks and zero dGPU wake.
/// </summary>
public sealed class Win32HardwareInputDispatcher : IHardwareInputDispatcher
{
    private const uint InputMouse = 0;
    private const uint InputKeyboard = 1;

    private const uint MouseEventfMove = 0x0001;
    private const uint MouseEventfLeftDown = 0x0002;
    private const uint MouseEventfLeftUp = 0x0004;
    private const uint MouseEventfRightDown = 0x0008;
    private const uint MouseEventfRightUp = 0x0010;
    private const uint MouseEventfMiddleDown = 0x0020;
    private const uint MouseEventfMiddleUp = 0x0040;

    public void SendScanCodeKey(ushort virtualKey, ushort scanCode, bool isExtended, uint dwFlags, bool keyDown)
    {
        var input = new INPUT
        {
            type = InputKeyboard,
            u = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = 0,
                    wScan = scanCode,
                    dwFlags = dwFlags
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    public void SendMouseButton(GamepadMouseButton button, bool isDown)
    {
        uint flag = button switch
        {
            GamepadMouseButton.Right => isDown ? MouseEventfRightDown : MouseEventfRightUp,
            GamepadMouseButton.Middle => isDown ? MouseEventfMiddleDown : MouseEventfMiddleUp,
            _ => isDown ? MouseEventfLeftDown : MouseEventfLeftUp
        };

        var input = new INPUT
        {
            type = InputMouse,
            u = new InputUnion
            {
                mi = new MOUSEINPUT { dwFlags = flag }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    public void SendRelativeMouseMove(int dx, int dy)
    {
        if (dx == 0 && dy == 0) return;

        var input = new INPUT
        {
            type = InputMouse,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = Math.Clamp(dx, -400, 400),
                    dy = Math.Clamp(dy, -400, 400),
                    dwFlags = MouseEventfMove
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion u;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }
}

/// <summary>
/// Mode 2 zero-driver gamepad fallback:
/// - Left Stick -> W/A/S/D with radial deadzone + hysteresis (0.30 press / 0.20 release)
/// - Right Stick -> 120Hz (8ms PeriodicTimer) relative MOUSEEVENTF_MOVE with sub-pixel float accumulator
/// - Buttons -> DirectX/UE4/Unity hardware scancodes (MapVirtualKeyW MAPVK_VK_TO_VSC_EX + KEYEVENTF_SCANCODE)
/// - 1500ms staleness watchdog -> automatic ReleaseAll() so no key/mouse button ever gets stuck
/// - Zero idle CPU: background 120Hz loop only runs while active input is present.
/// </summary>
public sealed class ScancodeFallbackMapper : IDisposable
{
    public const uint KeyEventfExtendedKey = 0x0001;
    public const uint KeyEventfKeyUp = 0x0002;
    public const uint KeyEventfScancode = 0x0008;
    private const uint MapVkToVscEx = 4;

    public const float LeftStickRadialDeadzone = 0.15f;
    public const float LeftStickPressThreshold = 0.30f;
    public const float LeftStickReleaseThreshold = 0.20f;

    public const float RightStickRadialDeadzone = 0.12f;
    public const float DefaultMouseMaxPixelsPerSecond = 1350f;
    public const byte TriggerPressThreshold = 128;
    public const byte TriggerReleaseThreshold = 96;

    public const int StalenessWatchdogMs = 1500;
    public const int MouseTickIntervalMs = 8; // ~120Hz

    // Virtual Key constants
    private const ushort VkW = 0x57;
    private const ushort VkA = 0x41;
    private const ushort VkS = 0x53;
    private const ushort VkD = 0x44;
    private const ushort VkSpace = 0x20;
    private const ushort VkLShift = 0xA0;
    private const ushort VkF = 0x46;
    private const ushort VkE = 0x45;
    private const ushort VkQ = 0x51;
    private const ushort VkR = 0x52;
    private const ushort VkTab = 0x09;
    private const ushort VkEscape = 0x1B;
    private const ushort VkLControl = 0xA2;
    private const ushort Vk1 = 0x31;
    private const ushort Vk2 = 0x32;
    private const ushort Vk3 = 0x33;
    private const ushort Vk4 = 0x34;
    private const ushort VkM = 0x4D;

    private static readonly (GamepadButtons Button, ushort VirtualKey)[] ButtonKeyBindings =
    {
        (GamepadButtons.A, VkSpace),          // Jump
        (GamepadButtons.B, VkLShift),         // Dash / Dodge
        (GamepadButtons.X, VkF),              // Interact / Loot
        (GamepadButtons.Y, VkE),              // Skill
        (GamepadButtons.LB, VkQ),             // Echo / Liberation
        (GamepadButtons.RB, VkR),             // Ultimate / Gadget
        (GamepadButtons.Back, VkTab),         // Menu / Wheel
        (GamepadButtons.Start, VkEscape),     // Pause / Esc
        (GamepadButtons.L3, VkLControl),      // Walk / Crouch
        (GamepadButtons.DPadUp, Vk1),         // Party Slot 1
        (GamepadButtons.DPadRight, Vk2),      // Party Slot 2
        (GamepadButtons.DPadDown, Vk3),       // Party Slot 3
        (GamepadButtons.DPadLeft, Vk4),       // Party Slot 4
        (GamepadButtons.Guide, VkM),          // Map
    };

    private readonly object _gate = new();
    private readonly IHardwareInputDispatcher _dispatcher;
    private readonly Func<long> _clockMs;
    private readonly bool _startBackgroundTimer;

    private readonly HashSet<ushort> _heldKeys = new();
    private readonly HashSet<GamepadMouseButton> _heldMouseButtons = new();
    private readonly HashSet<ushort> _heldDirectKeys = new();
    private readonly HashSet<GamepadMouseButton> _heldDirectMouseButtons = new();

    private float _rightVelocityX;
    private float _rightVelocityY;
    private float _subPixelAccumX;
    private float _subPixelAccumY;
    private long _lastPacketTickMs;
    private bool _disposed;

    private CancellationTokenSource? _loopCts;
    private Task? _loopTask;

    public float RightStickSensitivity { get; set; } = 1.0f;

    public ScancodeFallbackMapper(
        IHardwareInputDispatcher? dispatcher = null,
        Func<long>? clockMs = null,
        bool startBackgroundTimer = true)
    {
        _dispatcher = dispatcher ?? new Win32HardwareInputDispatcher();
        _clockMs = clockMs ?? (() => Environment.TickCount64);
        _startBackgroundTimer = startBackgroundTimer;
    }

    public static (ushort ScanCode, bool IsExtended) ResolveHardwareScanCode(ushort virtualKey)
    {
        uint mapped = MapVirtualKeyW(virtualKey, MapVkToVscEx);
        ushort scanCode = (ushort)(mapped & 0xFF);
        bool isExtended = (((mapped >> 8) & 0xFF) is 0xE0 or 0xE1) || IsExtendedVirtualKey(virtualKey);
        return (scanCode, isExtended);
    }

    public static bool IsExtendedVirtualKey(ushort vk) => vk switch
    {
        0x21 or 0x22 or 0x23 or 0x24 => true, // PGUP, PGDN, END, HOME
        0x25 or 0x26 or 0x27 or 0x28 => true, // LEFT, UP, RIGHT, DOWN
        0x2C or 0x2D or 0x2E => true,         // PRINTSCREEN, INSERT, DELETE
        0x5B or 0x5C or 0x5D => true,         // LWIN, RWIN, APPS
        0xA3 or 0xA5 => true,                 // RCTRL, RALT
        0x6F => true,                         // NUMPAD_DIVIDE
        _ => false
    };

    public static uint BuildScanCodeFlags(bool keyDown, bool isExtended)
    {
        uint flags = KeyEventfScancode;
        if (isExtended) flags |= KeyEventfExtendedKey;
        if (!keyDown) flags |= KeyEventfKeyUp;
        return flags;
    }

    public void ApplyState(in GamepadState state)
    {
        lock (_gate)
        {
            if (_disposed) return;

            _lastPacketTickMs = _clockMs();

            // 1. Left Stick -> W/A/S/D with radial deadzone + 0.30/0.20 hysteresis
            float lx = Math.Clamp(state.LeftX / 32767f, -1f, 1f);
            float ly = Math.Clamp(state.LeftY / 32767f, -1f, 1f);
            float leftMag = MathF.Sqrt(lx * lx + ly * ly);
            if (leftMag < LeftStickRadialDeadzone)
            {
                lx = 0f;
                ly = 0f;
            }

            UpdateHysteresisKeyLocked(VkW, ly);
            UpdateHysteresisKeyLocked(VkS, -ly);
            UpdateHysteresisKeyLocked(VkD, lx);
            UpdateHysteresisKeyLocked(VkA, -lx);

            // 2. Buttons -> Hardware Scancode keys
            foreach (var (button, vk) in ButtonKeyBindings)
            {
                SetKeyStateLocked(vk, state.HasButton(button));
            }

            // 3. Triggers & R3 -> Mouse Buttons (RT=Left, LT=Right, R3=Middle) with trigger hysteresis
            UpdateTriggerMouseButtonLocked(GamepadMouseButton.Left, state.RightTrigger);
            UpdateTriggerMouseButtonLocked(GamepadMouseButton.Right, state.LeftTrigger);
            SetMouseButtonStateLocked(GamepadMouseButton.Middle, state.HasButton(GamepadButtons.R3));

            // 4. Right Stick -> Smooth mouse velocity (zeroed & accumulator cleared when centered)
            float rx = Math.Clamp(state.RightX / 32767f, -1f, 1f);
            float ry = Math.Clamp(state.RightY / 32767f, -1f, 1f);
            float rightMag = MathF.Sqrt(rx * rx + ry * ry);
            if (rightMag <= RightStickRadialDeadzone)
            {
                _rightVelocityX = 0f;
                _rightVelocityY = 0f;
                _subPixelAccumX = 0f;
                _subPixelAccumY = 0f;
            }
            else
            {
                float rescaled = Math.Clamp((rightMag - RightStickRadialDeadzone) / (1f - RightStickRadialDeadzone), 0f, 1f);
                float curved = MathF.Pow(rescaled, 1.35f);
                float speed = DefaultMouseMaxPixelsPerSecond * Math.Clamp(RightStickSensitivity, 0.2f, 3.0f) * curved;
                _rightVelocityX = (rx / rightMag) * speed;
                _rightVelocityY = -(ry / rightMag) * speed; // +RightY is UP -> negative screen dy
            }

            if (_startBackgroundTimer && HasActiveInputLocked())
            {
                EnsureLoopRunningLocked();
            }
        }
    }

    public void SendRelativeMouseDelta(int dx, int dy)
    {
        if (dx == 0 && dy == 0) return;
        _dispatcher.SendRelativeMouseMove(dx, dy);
    }

    /// <summary>
    /// Injects a tracked direct PC keyboard virtual-key or mouse button press/release (0x4B contract).
    /// All held direct keys and mouse buttons are tracked so ReleaseAll() and the 1500ms staleness
    /// watchdog cleanly release every held key/button with zero stuck inputs.
    /// </summary>
    public bool InjectDirectInput(byte kind, byte code, bool pressed)
    {
        lock (_gate)
        {
            if (_disposed) return false;

            _lastPacketTickMs = _clockMs();

            if (kind == GamepadState.DirectInputKindReleaseAll)
            {
                ReleaseDirectInputsLocked();
                return true;
            }

            if (kind == GamepadState.DirectInputKindKey)
            {
                if (code == 0) return false;
                ushort vk = code;
                SetDirectKeyStateLocked(vk, pressed);
                if (pressed && _startBackgroundTimer && HasActiveInputLocked())
                {
                    EnsureLoopRunningLocked();
                }
                return true;
            }

            if (kind == GamepadState.DirectInputKindMouseButton)
            {
                GamepadMouseButton? btn = code switch
                {
                    1 => GamepadMouseButton.Left,
                    2 => GamepadMouseButton.Right,
                    3 => GamepadMouseButton.Middle,
                    _ => null
                };
                if (btn is null) return false;

                SetDirectMouseButtonStateLocked(btn.Value, pressed);
                if (pressed && _startBackgroundTimer && HasActiveInputLocked())
                {
                    EnsureLoopRunningLocked();
                }
                return true;
            }

            return false;
        }
    }

    /// <summary>
    /// Advances the right-stick sub-pixel mouse accumulator by <paramref name="deltaSeconds"/>
    /// and emits integer relative MOUSEEVENTF_MOVE deltas only when >= 1 pixel accumulates.
    /// </summary>
    public void TickMouse(double deltaSeconds)
    {
        if (deltaSeconds <= 0) return;

        int moveX = 0;
        int moveY = 0;

        lock (_gate)
        {
            if (_disposed) return;

            if (_rightVelocityX == 0f && _rightVelocityY == 0f)
            {
                _subPixelAccumX = 0f;
                _subPixelAccumY = 0f;
                return;
            }

            double clampedDt = Math.Clamp(deltaSeconds, 0.001, 0.05);
            _subPixelAccumX += _rightVelocityX * (float)clampedDt;
            _subPixelAccumY += _rightVelocityY * (float)clampedDt;

            moveX = (int)MathF.Truncate(_subPixelAccumX);
            moveY = (int)MathF.Truncate(_subPixelAccumY);
            _subPixelAccumX -= moveX;
            _subPixelAccumY -= moveY;
        }

        if (moveX != 0 || moveY != 0)
        {
            _dispatcher.SendRelativeMouseMove(moveX, moveY);
        }
    }

    /// <summary>
    /// Checks the 1500ms staleness watchdog; releases all held keys & mouse buttons if stale.
    /// Returns true if the watchdog tripped and released active inputs.
    /// </summary>
    public bool CheckWatchdog(long? nowTickMs = null)
    {
        lock (_gate)
        {
            if (_disposed || !HasActiveInputLocked()) return false;

            long now = nowTickMs ?? _clockMs();
            if (now - _lastPacketTickMs < StalenessWatchdogMs)
            {
                return false;
            }

            ReleaseAllLocked();
            return true;
        }
    }

    public void ReleaseAll()
    {
        lock (_gate)
        {
            ReleaseAllLocked();
            StopLoopLocked();
        }
    }

    private bool HasActiveInputLocked() =>
        _heldKeys.Count > 0 ||
        _heldMouseButtons.Count > 0 ||
        _heldDirectKeys.Count > 0 ||
        _heldDirectMouseButtons.Count > 0 ||
        _rightVelocityX != 0f ||
        _rightVelocityY != 0f;

    private void UpdateHysteresisKeyLocked(ushort vk, float axisPositiveValue)
    {
        bool isHeld = _heldKeys.Contains(vk);
        if (!isHeld && axisPositiveValue >= LeftStickPressThreshold)
        {
            SetKeyStateLocked(vk, true);
        }
        else if (isHeld && axisPositiveValue < LeftStickReleaseThreshold)
        {
            SetKeyStateLocked(vk, false);
        }
    }

    private void UpdateTriggerMouseButtonLocked(GamepadMouseButton button, byte triggerValue)
    {
        bool isHeld = _heldMouseButtons.Contains(button);
        if (!isHeld && triggerValue >= TriggerPressThreshold)
        {
            SetMouseButtonStateLocked(button, true);
        }
        else if (isHeld && triggerValue < TriggerReleaseThreshold)
        {
            SetMouseButtonStateLocked(button, false);
        }
    }

    private void SetKeyStateLocked(ushort vk, bool pressed)
    {
        if (pressed)
        {
            if (!_heldKeys.Add(vk)) return;
            if (_heldDirectKeys.Contains(vk)) return;
        }
        else
        {
            if (!_heldKeys.Remove(vk)) return;
            if (_heldDirectKeys.Contains(vk)) return;
        }

        var (scanCode, isExtended) = ResolveHardwareScanCode(vk);
        uint flags = BuildScanCodeFlags(pressed, isExtended);
        _dispatcher.SendScanCodeKey(vk, scanCode, isExtended, flags, pressed);
    }

    private void SetDirectKeyStateLocked(ushort vk, bool pressed)
    {
        if (pressed)
        {
            if (!_heldDirectKeys.Add(vk)) return;
            if (_heldKeys.Contains(vk)) return;
        }
        else
        {
            if (!_heldDirectKeys.Remove(vk)) return;
            if (_heldKeys.Contains(vk)) return;
        }

        var (scanCode, isExtended) = ResolveHardwareScanCode(vk);
        uint flags = BuildScanCodeFlags(pressed, isExtended);
        _dispatcher.SendScanCodeKey(vk, scanCode, isExtended, flags, pressed);
    }

    private void SetMouseButtonStateLocked(GamepadMouseButton button, bool pressed)
    {
        if (pressed)
        {
            if (!_heldMouseButtons.Add(button)) return;
            if (_heldDirectMouseButtons.Contains(button)) return;
        }
        else
        {
            if (!_heldMouseButtons.Remove(button)) return;
            if (_heldDirectMouseButtons.Contains(button)) return;
        }

        _dispatcher.SendMouseButton(button, pressed);
    }

    private void SetDirectMouseButtonStateLocked(GamepadMouseButton button, bool pressed)
    {
        if (pressed)
        {
            if (!_heldDirectMouseButtons.Add(button)) return;
            if (_heldMouseButtons.Contains(button)) return;
        }
        else
        {
            if (!_heldDirectMouseButtons.Remove(button)) return;
            if (_heldMouseButtons.Contains(button)) return;
        }

        _dispatcher.SendMouseButton(button, pressed);
    }

    private void ReleaseDirectInputsLocked()
    {
        if (_heldDirectKeys.Count > 0)
        {
            foreach (var vk in _heldDirectKeys.ToArray())
            {
                if (!_heldKeys.Contains(vk))
                {
                    var (scanCode, isExtended) = ResolveHardwareScanCode(vk);
                    uint flags = BuildScanCodeFlags(keyDown: false, isExtended);
                    _dispatcher.SendScanCodeKey(vk, scanCode, isExtended, flags, keyDown: false);
                }
            }
            _heldDirectKeys.Clear();
        }

        if (_heldDirectMouseButtons.Count > 0)
        {
            foreach (var btn in _heldDirectMouseButtons.ToArray())
            {
                if (!_heldMouseButtons.Contains(btn))
                {
                    _dispatcher.SendMouseButton(btn, isDown: false);
                }
            }
            _heldDirectMouseButtons.Clear();
        }
    }

    private void ReleaseAllLocked()
    {
        if (_heldKeys.Count > 0 || _heldDirectKeys.Count > 0)
        {
            var allKeys = new HashSet<ushort>(_heldKeys);
            allKeys.UnionWith(_heldDirectKeys);
            foreach (var vk in allKeys)
            {
                var (scanCode, isExtended) = ResolveHardwareScanCode(vk);
                uint flags = BuildScanCodeFlags(keyDown: false, isExtended);
                _dispatcher.SendScanCodeKey(vk, scanCode, isExtended, flags, keyDown: false);
            }
            _heldKeys.Clear();
            _heldDirectKeys.Clear();
        }

        if (_heldMouseButtons.Count > 0 || _heldDirectMouseButtons.Count > 0)
        {
            var allMouse = new HashSet<GamepadMouseButton>(_heldMouseButtons);
            allMouse.UnionWith(_heldDirectMouseButtons);
            foreach (var btn in allMouse)
            {
                _dispatcher.SendMouseButton(btn, isDown: false);
            }
            _heldMouseButtons.Clear();
            _heldDirectMouseButtons.Clear();
        }

        _rightVelocityX = 0f;
        _rightVelocityY = 0f;
        _subPixelAccumX = 0f;
        _subPixelAccumY = 0f;
    }

    private void EnsureLoopRunningLocked()
    {
        if (_loopCts is not null) return;

        var cts = new CancellationTokenSource();
        _loopCts = cts;
        _loopTask = Task.Run(() => RunBackgroundLoopAsync(cts));
    }

    private void StopLoopLocked()
    {
        var cts = _loopCts;
        _loopCts = null;
        _loopTask = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            try { cts.Dispose(); } catch { }
        }
    }

    private async Task RunBackgroundLoopAsync(CancellationTokenSource myCts)
    {
        var ct = myCts.Token;
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(MouseTickIntervalMs));
        long prevTickMs = _clockMs();

        try
        {
            while (await timer.WaitForNextTickAsync(ct))
            {
                long nowMs = _clockMs();
                double dt = Math.Max(0.001, (nowMs - prevTickMs) / 1000.0);
                prevTickMs = nowMs;

                if (CheckWatchdog(nowMs))
                {
                    lock (_gate)
                    {
                        if (!HasActiveInputLocked() && ReferenceEquals(_loopCts, myCts))
                        {
                            _loopCts = null;
                            _loopTask = null;
                            break;
                        }
                    }
                    continue;
                }

                TickMouse(dt);

                lock (_gate)
                {
                    if (!HasActiveInputLocked())
                    {
                        if (ReferenceEquals(_loopCts, myCts))
                        {
                            _loopCts = null;
                            _loopTask = null;
                        }
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Expected on ReleaseAll / Dispose.
        }
        finally
        {
            lock (_gate)
            {
                if (ReferenceEquals(_loopCts, myCts))
                {
                    _loopCts = null;
                    _loopTask = null;
                }
            }
            try { myCts.Dispose(); } catch { }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            ReleaseAllLocked();
            StopLoopLocked();
        }
    }

    [DllImport("user32.dll")]
    private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);
}
