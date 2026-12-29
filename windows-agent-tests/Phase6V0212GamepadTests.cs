using CoreDeck.Agent.Modules.Gamepad;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase6V0212GamepadTests
{
    private sealed record KeyEvent(ushort VirtualKey, ushort ScanCode, bool IsExtended, uint Flags, bool KeyDown);
    private sealed record MouseButtonEvent(GamepadMouseButton Button, bool IsDown);
    private sealed record MouseMoveEvent(int Dx, int Dy);

    private sealed class RecordingHardwareInputDispatcher : IHardwareInputDispatcher
    {
        public List<KeyEvent> Keys { get; } = new();
        public List<MouseButtonEvent> MouseButtons { get; } = new();
        public List<MouseMoveEvent> MouseMoves { get; } = new();

        public void SendScanCodeKey(ushort virtualKey, ushort scanCode, bool isExtended, uint dwFlags, bool keyDown)
            => Keys.Add(new KeyEvent(virtualKey, scanCode, isExtended, dwFlags, keyDown));

        public void SendMouseButton(GamepadMouseButton button, bool isDown)
            => MouseButtons.Add(new MouseButtonEvent(button, isDown));

        public void SendRelativeMouseMove(int dx, int dy)
            => MouseMoves.Add(new MouseMoveEvent(dx, dy));
    }

    private sealed class FakeXboxControllerBackend : IVirtualXboxControllerBackend
    {
        public bool IsConnected { get; private set; }
        public bool AutoSubmitReport { get; set; } = true;
        public int ConnectCount { get; private set; }
        public int DisconnectCount { get; private set; }
        public int SubmitCount { get; private set; }
        public int ResetCount { get; private set; }
        public GamepadState LastSubmittedState { get; private set; } = GamepadState.Neutral;
#pragma warning disable CS0067
        public event Action<byte, byte>? FeedbackReceived;
#pragma warning restore CS0067

        private ushort _buttons;
        private short _lx, _ly, _rx, _ry;
        private byte _lt, _rt;

        public void Connect()
        {
            if (!IsConnected) ConnectCount++;
            IsConnected = true;
        }

        public void Disconnect()
        {
            if (IsConnected) DisconnectCount++;
            IsConnected = false;
        }

        public void SetState(in GamepadState state)
        {
            _buttons = state.Buttons;
            _lx = state.LeftX;
            _ly = state.LeftY;
            _rx = state.RightX;
            _ry = state.RightY;
            _lt = state.LeftTrigger;
            _rt = state.RightTrigger;
        }

        public void ResetReport()
        {
            ResetCount++;
            _buttons = 0;
            _lx = _ly = _rx = _ry = 0;
            _lt = _rt = 0;
        }

        public void SubmitReport()
        {
            SubmitCount++;
            LastSubmittedState = new GamepadState(_buttons, _lx, _ly, _rx, _ry, _lt, _rt);
        }

        public void Dispose() => Disconnect();
    }

    [Fact]
    public void GamepadState_DirectInputPacket_BuildAndTryParse_Matches4ByteContract()
    {
        // Key down: Space (0x20)
        var keyDown = GamepadState.BuildDirectInputPacket(GamepadState.DirectInputKindKey, 0x20, true);
        Assert.Equal(new byte[] { 0x4B, 0, 0x20, 1 }, keyDown);
        Assert.True(GamepadState.TryParseDirectInputPacket(keyDown, out byte kind, out byte code, out bool pressed));
        Assert.Equal((byte)0, kind);
        Assert.Equal((byte)0x20, code);
        Assert.True(pressed);

        // Mouse button up: RMB (2)
        var mouseUp = GamepadState.BuildDirectInputPacket(GamepadState.DirectInputKindMouseButton, 2, false);
        Assert.Equal(new byte[] { 0x4B, 1, 2, 0 }, mouseUp);
        Assert.True(GamepadState.TryParseDirectInputPacket(mouseUp, out kind, out code, out pressed));
        Assert.Equal((byte)1, kind);
        Assert.Equal((byte)2, code);
        Assert.False(pressed);

        // Release-all neutral reset
        var releaseAll = GamepadState.BuildDirectInputPacket(GamepadState.DirectInputKindReleaseAll, 0, false);
        Assert.Equal(new byte[] { 0x4B, 2, 0, 0 }, releaseAll);
        Assert.True(GamepadState.TryParseDirectInputPacket(releaseAll, out kind, out code, out pressed));
        Assert.Equal((byte)2, kind);
        Assert.Equal((byte)0, code);
        Assert.False(pressed);

        // Reject invalid length, magic, or unknown kind
        Assert.False(GamepadState.TryParseDirectInputPacket(new byte[] { 0x4B, 0, 0x20 }, out _, out _, out _));
        Assert.False(GamepadState.TryParseDirectInputPacket(new byte[] { 0x47, 0, 0x20, 1 }, out _, out _, out _));
        Assert.False(GamepadState.TryParseDirectInputPacket(new byte[] { 0x4B, 3, 0x20, 1 }, out _, out _, out _));
    }

    [Fact]
    public void ScancodeFallbackMapper_InjectDirectInput_TracksKeysMouseAndExtendedFlags_AndWatchdogReleasesAll()
    {
        long nowMs = 10_000;
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var mapper = new ScancodeFallbackMapper(dispatcher, clockMs: () => nowMs, startBackgroundTimer: false);

        // Press Space (0x20), Extended Arrow Right (0x27), and LMB (1) + RMB (2)
        Assert.True(mapper.InjectDirectInput(0, 0x20, true));
        Assert.True(mapper.InjectDirectInput(0, 0x20, true)); // Duplicate down is ignored
        Assert.True(mapper.InjectDirectInput(0, 0x27, true));
        Assert.True(mapper.InjectDirectInput(1, 1, true));
        Assert.True(mapper.InjectDirectInput(1, 2, true));

        Assert.Equal(2, dispatcher.Keys.Count);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && k.KeyDown && (k.Flags & ScancodeFallbackMapper.KeyEventfScancode) != 0);
        Assert.Contains(dispatcher.Keys, k =>
            k.VirtualKey == 0x27 &&
            k.KeyDown &&
            k.IsExtended &&
            (k.Flags & ScancodeFallbackMapper.KeyEventfExtendedKey) != 0);
        Assert.Equal(2, dispatcher.MouseButtons.Count);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && m.IsDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Right && m.IsDown);

        // At 1499ms -> watchdog has NOT tripped yet
        nowMs += 1499;
        Assert.False(mapper.CheckWatchdog(nowMs));

        // At 1500ms -> watchdog MUST release all held direct keys & mouse buttons!
        nowMs += 1;
        Assert.True(mapper.CheckWatchdog(nowMs));

        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && !k.KeyDown && (k.Flags & ScancodeFallbackMapper.KeyEventfKeyUp) != 0);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x27 && !k.KeyDown && k.IsExtended && (k.Flags & ScancodeFallbackMapper.KeyEventfKeyUp) != 0);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && !m.IsDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Right && !m.IsDown);

        // Kind=2 release-all also releases active direct inputs cleanly
        dispatcher.Keys.Clear();
        dispatcher.MouseButtons.Clear();
        Assert.True(mapper.InjectDirectInput(0, 0x1B, true)); // Esc
        Assert.True(mapper.InjectDirectInput(1, 3, true));    // MMB
        Assert.True(mapper.InjectDirectInput(2, 0, false));   // Release-all
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x1B && !k.KeyDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Middle && !m.IsDown);
    }

    [Fact]
    public void GamepadHostService_EnsureConnectedIfXInput_And5SecondReconnectGrace_CancelAndExpire()
    {
        long nowMs = 50_000;
        var fakeXbox = new FakeXboxControllerBackend();
        var dispatcher = new RecordingHardwareInputDispatcher();

        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: dispatcher,
            clockMs: () => nowMs);

        // Eagerly connects virtual Xbox 360 controller as soon as Monitor Mode opens!
        Assert.False(fakeXbox.IsConnected);
        Assert.True(host.EnsureConnectedIfXInput());
        Assert.True(fakeXbox.IsConnected);
        Assert.Equal(1, fakeXbox.ConnectCount);
        Assert.True(host.GetStatus().Connected);

        // Hold button A + direct key '1'
        var pressA = new GamepadState((ushort)GamepadButtons.A, 25000, 0, 0, 0, 0, 255);
        Assert.True(host.HandleBinaryPacket(pressA.ToPacket()));
        Assert.True(host.HandleBinaryPacket(GamepadState.BuildDirectInputPacket(0, 0x31, true)));
        Assert.Equal(pressA, fakeXbox.LastSubmittedState);

        // Brief Wi-Fi blip -> ScheduleDisconnectWithGrace releases inputs immediately WITHOUT unplugging ViGEm!
        host.ScheduleDisconnectWithGrace(TimeSpan.FromSeconds(5));
        Assert.True(fakeXbox.IsConnected);
        Assert.Equal(0, fakeXbox.DisconnectCount);
        Assert.Equal(GamepadState.Neutral, fakeXbox.LastSubmittedState);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x31 && !k.KeyDown);
        Assert.True(host.IsDisconnectGracePending);

        // Reconnect within 2s -> cancels grace, keeps same virtual controller plugged in (ConnectCount still 1!)
        nowMs += 2000;
        Assert.False(host.CheckDisconnectGrace(nowMs));
        Assert.True(host.EnsureConnectedIfXInput());
        Assert.False(host.IsDisconnectGracePending);
        Assert.True(fakeXbox.IsConnected);
        Assert.Equal(1, fakeXbox.ConnectCount);

        // Another disconnect -> after full 5s without reconnect, virtual controller unplugs cleanly
        host.ScheduleDisconnectWithGrace(TimeSpan.FromSeconds(5));
        nowMs += 4999;
        Assert.False(host.CheckDisconnectGrace(nowMs));
        Assert.True(fakeXbox.IsConnected);

        nowMs += 1;
        Assert.True(host.CheckDisconnectGrace(nowMs));
        Assert.False(fakeXbox.IsConnected);
        Assert.Equal(1, fakeXbox.DisconnectCount);
        Assert.False(host.GetStatus().Connected);
    }

    [Fact]
    public async Task GamepadHostService_ReconnectGrace_ExpiresAutomaticallyOnWallClock()
    {
        var fakeXbox = new FakeXboxControllerBackend();
        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: new RecordingHardwareInputDispatcher());

        Assert.True(host.EnsureConnectedIfXInput());
        Assert.True(fakeXbox.IsConnected);

        host.ScheduleDisconnectWithGrace(TimeSpan.FromMilliseconds(50));
        Assert.True(fakeXbox.IsConnected);
        Assert.True(host.IsDisconnectGracePending);

        await Task.Delay(180);
        Assert.False(fakeXbox.IsConnected);
        Assert.False(host.IsDisconnectGracePending);
        Assert.False(host.GetStatus().Connected);
    }

    [Fact]
    public void GamepadHostService_DirectInput0x4B_WorksInAutoAndXInputModes_AndBlockedInOffMode()
    {
        var fakeXbox = new FakeXboxControllerBackend();
        var dispatcher = new RecordingHardwareInputDispatcher();

        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: dispatcher);

        // Default "auto" with ViGEm installed -> effectiveMode is "xinput"
        Assert.Equal("xinput", host.GetStatus().EffectiveMode);

        // 0x4B key & mouse packets MUST still work in auto/xinput mode (Desktop & remapped buttons!)
        var keyDown = GamepadState.BuildDirectInputPacket(0, 0x20, true);  // Space down
        var lmbDown = GamepadState.BuildDirectInputPacket(1, 1, true);     // LMB down
        Assert.True(host.HandleBinaryPacket(keyDown));
        Assert.True(host.HandleBinaryPacket(lmbDown));
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && k.KeyDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && m.IsDown);

        // Explicit "xinput" mode also accepts 0x4B
        host.SetMode("xinput");
        var tabDown = GamepadState.BuildDirectInputPacket(0, 0x09, true);
        Assert.True(host.HandleBinaryPacket(tabDown));
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x09 && k.KeyDown);

        // Switching to "off" releases held direct keys and rejects subsequent 0x4B packets
        host.SetMode("off");
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && !k.KeyDown);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x09 && !k.KeyDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && !m.IsDown);

        dispatcher.Keys.Clear();
        Assert.False(host.HandleBinaryPacket(GamepadState.BuildDirectInputPacket(0, 0x45, true)));
        Assert.Empty(dispatcher.Keys);
    }
}
