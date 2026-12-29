using System.Buffers.Binary;
using Concentus;
using CoreDeck.Agent.Modules.Gamepad;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase6V0210GamepadOpusTests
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
        public int SubmitCount { get; private set; }
        public int ResetCount { get; private set; }
        public GamepadState LastSubmittedState { get; private set; } = GamepadState.Neutral;
        public event Action<byte, byte>? FeedbackReceived;

        private ushort _buttons;
        private short _lx, _ly, _rx, _ry;
        private byte _lt, _rt;

        public void Connect() => IsConnected = true;

        public void Disconnect() => IsConnected = false;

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

        public void RaiseFeedback(byte large, byte small) => FeedbackReceived?.Invoke(large, small);

        public void Dispose() => Disconnect();
    }

    [Fact]
    public void GamepadState_TryParsePacket_DecodesExact13ByteWireContractAndRejectsInvalid()
    {
        var packet = new byte[13];
        packet[0] = 0x47; // 'G'
        ushort expectedButtons = (ushort)(GamepadButtons.A | GamepadButtons.RB | GamepadButtons.DPadUp | GamepadButtons.Guide);
        BinaryPrimitives.WriteUInt16LittleEndian(packet.AsSpan(1, 2), expectedButtons);
        BinaryPrimitives.WriteInt16LittleEndian(packet.AsSpan(3, 2), -16384);
        BinaryPrimitives.WriteInt16LittleEndian(packet.AsSpan(5, 2), 32767);
        BinaryPrimitives.WriteInt16LittleEndian(packet.AsSpan(7, 2), 12345);
        BinaryPrimitives.WriteInt16LittleEndian(packet.AsSpan(9, 2), -32768);
        packet[11] = 200;
        packet[12] = 255;

        Assert.True(GamepadState.TryParsePacket(packet, out var state));
        Assert.Equal(expectedButtons, state.Buttons);
        Assert.True(state.HasButton(GamepadButtons.A));
        Assert.True(state.HasButton(GamepadButtons.RB));
        Assert.True(state.HasButton(GamepadButtons.DPadUp));
        Assert.True(state.HasButton(GamepadButtons.Guide));
        Assert.False(state.HasButton(GamepadButtons.B));
        Assert.Equal((short)-16384, state.LeftX);
        Assert.Equal((short)32767, state.LeftY);
        Assert.Equal((short)12345, state.RightX);
        Assert.Equal((short)-32768, state.RightY);
        Assert.Equal((byte)200, state.LeftTrigger);
        Assert.Equal((byte)255, state.RightTrigger);
        Assert.False(state.IsNeutral);
        Assert.Equal(packet, state.ToPacket());

        // Neutral state check
        Assert.True(GamepadState.Neutral.IsNeutral);
        var neutralPacket = GamepadState.Neutral.ToPacket();
        Assert.Equal(13, neutralPacket.Length);
        Assert.Equal(0x47, neutralPacket[0]);
        Assert.True(GamepadState.TryParsePacket(neutralPacket, out var parsedNeutral));
        Assert.Equal(GamepadState.Neutral, parsedNeutral);

        // Wrong magic or wrong length rejected cleanly
        Assert.False(GamepadState.TryParsePacket(new byte[12], out _));
        Assert.False(GamepadState.TryParsePacket(new byte[14], out _));
        var badMagic = (byte[])packet.Clone();
        badMagic[0] = 0x52;
        Assert.False(GamepadState.TryParsePacket(badMagic, out _));
    }

    [Fact]
    public void GamepadHostService_RumblePacket_ThrottlesNonZeroAndAlwaysFlushesStopImmediately()
    {
        // BuildRumblePacket contract: [0x52, large, small, flags] where flags=1 iff (0,0)
        Assert.Equal(new byte[] { 0x52, 180, 90, 0 }, GamepadHostService.BuildRumblePacket(180, 90));
        Assert.Equal(new byte[] { 0x52, 0, 120, 0 }, GamepadHostService.BuildRumblePacket(0, 120));
        Assert.Equal(new byte[] { 0x52, 0, 0, 1 }, GamepadHostService.BuildRumblePacket(0, 0));

        long nowMs = 1000;
        var fakeXbox = new FakeXboxControllerBackend();
        var emitted = new List<byte[]>();

        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: new RecordingHardwareInputDispatcher(),
            clockMs: () => nowMs);
        host.RumblePacketReady += pkt => emitted.Add(pkt);

        // Trigger XInput connection via a valid packet
        Assert.True(host.HandleBinaryPacket(GamepadState.Neutral.ToPacket()));
        Assert.True(fakeXbox.IsConnected);

        // First non-zero rumble passes through
        fakeXbox.RaiseFeedback(200, 100);
        Assert.Single(emitted);
        Assert.Equal(new byte[] { 0x52, 200, 100, 0 }, emitted[0]);

        // 10ms later (< 25ms throttle) -> throttled
        nowMs += 10;
        fakeXbox.RaiseFeedback(220, 120);
        Assert.Single(emitted);

        // 2ms later -> (0, 0) stop MUST bypass throttle and flush immediately with flags=1!
        nowMs += 2;
        fakeXbox.RaiseFeedback(0, 0);
        Assert.Equal(2, emitted.Count);
        Assert.Equal(new byte[] { 0x52, 0, 0, 1 }, emitted[1]);

        // 30ms after previous non-zero -> next non-zero passes through
        nowMs += 30;
        fakeXbox.RaiseFeedback(150, 80);
        Assert.Equal(3, emitted.Count);
        Assert.Equal(new byte[] { 0x52, 150, 80, 0 }, emitted[2]);
    }

    [Fact]
    public void ScancodeFallbackMapper_WasdHysteresis_RadialDeadzone_AndHardwareScancodeFlag()
    {
        long nowMs = 5000;
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var mapper = new ScancodeFallbackMapper(dispatcher, clockMs: () => nowMs, startBackgroundTimer: false);

        // Inside radial deadzone (0.10) -> no key press
        mapper.ApplyState(new GamepadState(0, 0, (short)(0.10f * 32767), 0, 0, 0, 0));
        Assert.Empty(dispatcher.Keys);

        // Below 0.30 press threshold (0.28) -> still no W press
        mapper.ApplyState(new GamepadState(0, 0, (short)(0.28f * 32767), 0, 0, 0, 0));
        Assert.Empty(dispatcher.Keys);

        // Above 0.30 press threshold (0.35) -> W key down with KEYEVENTF_SCANCODE (0x0008)
        mapper.ApplyState(new GamepadState(0, 0, (short)(0.35f * 32767), 0, 0, 0, 0));
        Assert.Single(dispatcher.Keys);
        Assert.Equal((ushort)'W', dispatcher.Keys[0].VirtualKey);
        Assert.True(dispatcher.Keys[0].KeyDown);
        Assert.True((dispatcher.Keys[0].Flags & ScancodeFallbackMapper.KeyEventfScancode) != 0);
        Assert.True(dispatcher.Keys[0].ScanCode != 0);

        // Drop to 0.25 (between 0.20 release and 0.30 press) -> W MUST stay held (hysteresis!)
        mapper.ApplyState(new GamepadState(0, 0, (short)(0.25f * 32767), 0, 0, 0, 0));
        Assert.Single(dispatcher.Keys);

        // Drop below 0.20 release threshold (0.18) -> W released with KEYEVENTF_SCANCODE | KEYEVENTF_KEYUP
        mapper.ApplyState(new GamepadState(0, 0, (short)(0.18f * 32767), 0, 0, 0, 0));
        Assert.Equal(2, dispatcher.Keys.Count);
        Assert.Equal((ushort)'W', dispatcher.Keys[1].VirtualKey);
        Assert.False(dispatcher.Keys[1].KeyDown);
        Assert.True((dispatcher.Keys[1].Flags & ScancodeFallbackMapper.KeyEventfScancode) != 0);
        Assert.True((dispatcher.Keys[1].Flags & ScancodeFallbackMapper.KeyEventfKeyUp) != 0);
    }

    [Fact]
    public void ScancodeFallbackMapper_SubPixelMouseAccumulator_AndZeroJitterWhenCentered()
    {
        long nowMs = 1000;
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var mapper = new ScancodeFallbackMapper(dispatcher, clockMs: () => nowMs, startBackgroundTimer: false);

        // Centered / within deadzone -> zero relative mouse moves across many ticks
        mapper.ApplyState(new GamepadState(0, 0, 0, (short)(0.08f * 32767), (short)(-0.08f * 32767), 0, 0));
        for (int i = 0; i < 10; i++)
        {
            mapper.TickMouse(0.008);
        }
        Assert.Empty(dispatcher.MouseMoves);

        // Slight right-stick tilt producing sub-pixel displacement per 8ms tick -> accumulates cleanly into integer pixels
        mapper.ApplyState(new GamepadState(0, 0, 0, (short)(0.22f * 32767), 0, 0, 0));
        int totalDx = 0;
        for (int i = 0; i < 15; i++)
        {
            mapper.TickMouse(0.008);
        }
        foreach (var m in dispatcher.MouseMoves)
        {
            totalDx += m.Dx;
            Assert.Equal(0, m.Dy);
        }
        Assert.True(totalDx > 0, "Expected accumulated sub-pixel mouse movement on slight tilt");
        Assert.True(dispatcher.MouseMoves.Count < 15, "Expected sub-pixel accumulation to skip fractional ticks without jitter");

        // Returning stick to center immediately zeroes residual accumulator (zero post-center drift)
        dispatcher.MouseMoves.Clear();
        mapper.ApplyState(GamepadState.Neutral);
        for (int i = 0; i < 10; i++)
        {
            mapper.TickMouse(0.008);
        }
        Assert.Empty(dispatcher.MouseMoves);
    }

    [Fact]
    public void ScancodeFallbackMapper_1500msStalenessWatchdog_ReleasesAllHeldKeysAndMouseButtons()
    {
        long nowMs = 10_000;
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var mapper = new ScancodeFallbackMapper(dispatcher, clockMs: () => nowMs, startBackgroundTimer: false);

        // Press W + A button (Space) + RT (Left mouse click) + DPadUp ('1')
        var active = new GamepadState(
            Buttons: (ushort)(GamepadButtons.A | GamepadButtons.DPadUp),
            LeftX: 0,
            LeftY: 32767,
            RightX: 0,
            RightY: 0,
            LeftTrigger: 0,
            RightTrigger: 255);
        mapper.ApplyState(active);

        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'W' && k.KeyDown);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && k.KeyDown); // Space
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'1' && k.KeyDown); // Party slot 1
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && m.IsDown);

        // At 1499ms -> watchdog must NOT release yet
        nowMs += 1499;
        Assert.False(mapper.CheckWatchdog(nowMs));

        // At 1500ms -> watchdog MUST release all held keys & mouse buttons
        nowMs += 1;
        Assert.True(mapper.CheckWatchdog(nowMs));

        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'W' && !k.KeyDown);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && !k.KeyDown);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'1' && !k.KeyDown);
        Assert.Contains(dispatcher.MouseButtons, m => m.Button == GamepadMouseButton.Left && !m.IsDown);
    }

    [Fact]
    public void GamepadHostService_ModeFallback_AutoWithoutVigemUsesWasd_AndOffIgnoresInput()
    {
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var host = new GamepadHostService(
            vigemProbe: () => false,
            xboxBackendFactory: null,
            fallbackDispatcher: dispatcher);

        var stAuto = host.GetStatus();
        Assert.False(stAuto.VigemInstalled);
        Assert.Equal("auto", stAuto.ActiveMode);
        Assert.Equal("wasd", stAuto.EffectiveMode);
        Assert.False(stAuto.RumbleSupported);

        // Auto without ViGEm routes input to WASD scancode fallback
        var pressA = new GamepadState((ushort)GamepadButtons.A, 0, 32767, 0, 0, 0, 0);
        Assert.True(host.HandleBinaryPacket(pressA.ToPacket()));
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'W' && k.KeyDown);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == 0x20 && k.KeyDown);

        // Switching to "off" releases held keys and ignores subsequent packets
        var stOff = host.SetMode("off");
        Assert.Equal("off", stOff.ActiveMode);
        Assert.Equal("off", stOff.EffectiveMode);
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'W' && !k.KeyDown);

        dispatcher.Keys.Clear();
        Assert.False(host.HandleBinaryPacket(pressA.ToPacket()));
        Assert.Empty(dispatcher.Keys);

        // Switching back to "wasd" works again; disconnect releases held inputs
        host.SetMode("wasd");
        Assert.True(host.HandleBinaryPacket(pressA.ToPacket()));
        host.OnClientDisconnected();
        Assert.Contains(dispatcher.Keys, k => k.VirtualKey == (ushort)'W' && !k.KeyDown);
    }

    [Fact]
    public void GamepadHostService_XInputMode_SubmitsSingleReportPerPacketAndUnplugsOnDisconnect()
    {
        var fakeXbox = new FakeXboxControllerBackend();
        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: new RecordingHardwareInputDispatcher());

        var st = host.GetStatus();
        Assert.True(st.VigemInstalled);
        Assert.Equal("auto", st.ActiveMode);
        Assert.Equal("xinput", st.EffectiveMode);
        Assert.True(st.RumbleSupported);

        var state = new GamepadState(
            Buttons: (ushort)(GamepadButtons.A | GamepadButtons.X | GamepadButtons.Start),
            LeftX: 12000,
            LeftY: -12000,
            RightX: 4000,
            RightY: -4000,
            LeftTrigger: 100,
            RightTrigger: 220);

        Assert.True(host.HandleBinaryPacket(state.ToPacket()));
        Assert.True(fakeXbox.IsConnected);
        Assert.False(fakeXbox.AutoSubmitReport);
        Assert.Equal(1, fakeXbox.SubmitCount);
        Assert.Equal(state, fakeXbox.LastSubmittedState);
        Assert.True(host.GetStatus().Connected);

        // Disconnect resets to neutral and cleanly unplugs virtual Xbox controller
        host.OnClientDisconnected();
        Assert.False(fakeXbox.IsConnected);
        Assert.Equal(GamepadState.Neutral, fakeXbox.LastSubmittedState);
        Assert.False(host.GetStatus().Connected);
    }

    [Fact]
    public void GamepadHostService_SafeProbe_GyroPacket_AndXInputWatchdogReset()
    {
        // Runtime ViGEm probe must never throw regardless of driver installation state
        _ = GamepadHostService.TryProbeVigem();

        // Extended key scancode flag check (Arrow Right 0x27 -> KEYEVENTF_SCANCODE | KEYEVENTF_EXTENDEDKEY)
        var (rightScan, rightExt) = ScancodeFallbackMapper.ResolveHardwareScanCode(0x27);
        Assert.NotEqual((ushort)0, rightScan);
        Assert.True(rightExt);
        uint extFlags = ScancodeFallbackMapper.BuildScanCodeFlags(keyDown: true, isExtended: rightExt);
        Assert.Equal(ScancodeFallbackMapper.KeyEventfScancode | ScancodeFallbackMapper.KeyEventfExtendedKey, extFlags);

        // XInput 1500ms staleness watchdog resets virtual Xbox controller to neutral + 5-byte [0x4D, dx, dy] gyro packet
        long nowMs = 2000;
        var fakeXbox = new FakeXboxControllerBackend();
        var dispatcher = new RecordingHardwareInputDispatcher();
        using var host = new GamepadHostService(
            vigemProbe: () => true,
            xboxBackendFactory: () => fakeXbox,
            fallbackDispatcher: dispatcher,
            clockMs: () => nowMs);

        var held = new GamepadState((ushort)GamepadButtons.B, 20000, 0, 0, 0, 0, 255);
        Assert.True(host.HandleBinaryPacket(held.ToPacket()));
        Assert.Equal(held, fakeXbox.LastSubmittedState);

        // 5-byte gyro mouse delta [0x4D, dx LE, dy LE] dispatches relative mouse move even in XInput mode
        var gyro = new byte[5];
        gyro[0] = 0x4D;
        BinaryPrimitives.WriteInt16LittleEndian(gyro.AsSpan(1, 2), -12);
        BinaryPrimitives.WriteInt16LittleEndian(gyro.AsSpan(3, 2), 7);
        Assert.True(host.HandleBinaryPacket(gyro));
        Assert.Single(dispatcher.MouseMoves);
        Assert.Equal(-12, dispatcher.MouseMoves[0].Dx);
        Assert.Equal(7, dispatcher.MouseMoves[0].Dy);

        // XInput watchdog trips at >= 1500ms and resets controller to neutral
        nowMs += 1500;
        Assert.True(host.CheckWatchdog(nowMs));
        Assert.Equal(GamepadState.Neutral, fakeXbox.LastSubmittedState);
    }

    [Fact]
    public async Task AudioStreamService_OpusEncoder_Compresses20ms48kHzStereoPcm16Over85Percent_AndSupportsPcm16Fallback()
    {
        // Generate 40ms of 48kHz stereo PCM16 (2 x 3840 bytes = 7680 bytes) with a 440Hz + 660Hz sine tone
        int totalFrames = AudioStreamService.OpusFrameSamplesPerChannel * 2; // 1920 frames = 40ms
        var pcm40ms = new byte[totalFrames * 4];
        for (int i = 0; i < totalFrames; i++)
        {
            short l = (short)(Math.Sin(2 * Math.PI * 440.0 * i / 48000.0) * 16000);
            short r = (short)(Math.Sin(2 * Math.PI * 660.0 * i / 48000.0) * 16000);
            BinaryPrimitives.WriteInt16LittleEndian(pcm40ms.AsSpan(i * 4, 2), l);
            BinaryPrimitives.WriteInt16LittleEndian(pcm40ms.AsSpan(i * 4 + 2, 2), r);
        }

        // 1. Direct OpusStreamEncoder test with uneven chunk boundaries (1000B + rest)
        using var opus = AudioStreamService.OpusStreamEncoder.Create(bitrateKbps: 96);
        var packets1 = opus.EncodePcm16Chunk(pcm40ms.AsSpan(0, 1000));
        Assert.Empty(packets1); // < 3840B buffered
        var packets2 = opus.EncodePcm16Chunk(pcm40ms.AsSpan(1000));
        Assert.Equal(2, packets2.Count); // Exactly 2 x 20ms frames emitted

        // Verify >85% bandwidth reduction (3840B -> ~200-350B per 20ms packet at 96kbps)
        foreach (var pkt in packets2)
        {
            Assert.InRange(pkt.Length, 50, 500);
            double reduction = 1.0 - ((double)pkt.Length / AudioStreamService.OpusFramePcmBytes);
            Assert.True(reduction > 0.85, $"Expected >85% compression, got {reduction:P1} ({pkt.Length}B)");
        }

        // Verify packet decodes cleanly via Concentus Opus decoder (valid RFC 6716 Opus bitstream)
        var decoder = OpusCodecFactory.CreateDecoder(AudioStreamService.TargetSampleRate, AudioStreamService.TargetChannels);
        var decoded = new short[AudioStreamService.OpusFrameSamplesPerChannel * AudioStreamService.TargetChannels];
        int decodedSamples = decoder.Decode(packets2[0], decoded, AudioStreamService.OpusFrameSamplesPerChannel);
        Assert.Equal(AudioStreamService.OpusFrameSamplesPerChannel, decodedSamples);

        // 2. Service Subscribe with codec="opus" vs default Subscribe(mode) backward compatibility
        using var svc = new AudioStreamService(enableHardwareAudio: false);
        var (opusId, opusReader, opusStatus) = svc.Subscribe(AudioRoutingMode.Both, codec: "opus", bitrateKbps: 96);
        var (pcmId, pcmReader, pcmStatus) = svc.Subscribe(AudioRoutingMode.Both); // legacy 1-arg defaults to pcm16
        try
        {
            Assert.Equal("opus", opusStatus.Encoding);
            Assert.Equal(20, opusStatus.FrameMs);
            Assert.Equal(96, opusStatus.BitrateKbps);
            Assert.Equal("pcm16", pcmStatus.Encoding);

            // Feed 20ms (3840B) into both subscribers
            svc.DispatchPcm16ForTesting(pcm40ms.AsSpan(0, AudioStreamService.OpusFramePcmBytes).ToArray());

            var gotOpus = await opusReader.ReadAsync();
            var gotPcm = await pcmReader.ReadAsync();
            Assert.Equal(AudioStreamService.OpusFramePcmBytes, gotPcm.Length);
            Assert.InRange(gotOpus.Length, 50, 500);
        }
        finally
        {
            svc.Unsubscribe(opusId);
            svc.Unsubscribe(pcmId);
        }

        // 3. Safe fallback to "pcm16" if Opus encoder initialization fails
        using var failingSvc = new AudioStreamService(opusEncoderFactory: _ => throw new InvalidOperationException("Simulated Opus init failure"), enableHardwareAudio: false);
        var (fbId, fbReader, fbStatus) = failingSvc.Subscribe(AudioRoutingMode.Both, codec: "opus", bitrateKbps: 96);
        try
        {
            Assert.Equal("pcm16", fbStatus.Encoding);
            var rawChunk = pcm40ms.AsSpan(0, 1920).ToArray();
            failingSvc.DispatchPcm16ForTesting(rawChunk);
            var gotFallback = await fbReader.ReadAsync();
            Assert.Equal(rawChunk.Length, gotFallback.Length);
        }
        finally
        {
            failingSvc.Unsubscribe(fbId);
        }
    }
}
