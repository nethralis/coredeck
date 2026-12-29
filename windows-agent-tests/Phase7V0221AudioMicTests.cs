using System.Buffers.Binary;
using CoreDeck.Agent.Modules.Media;
using NAudio.Wave;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase7V0221AudioMicTests
{
    [Fact]
    public void PhoneMicService_DefaultsTo48kHz_HigherAntiStaticLatencies_AndSupportsLegacy16kHzStart()
    {
        Assert.Equal(48000, PhoneMicService.TargetSampleRate);
        Assert.True(
            PhoneMicService.LoopbackDesiredLatencyMs >= 90,
            $"Expected LoopbackDesiredLatencyMs >= 90, got {PhoneMicService.LoopbackDesiredLatencyMs}");
        Assert.True(
            PhoneMicService.PrimaryDesiredLatencyMs >= 110,
            $"Expected PrimaryDesiredLatencyMs >= 110, got {PhoneMicService.PrimaryDesiredLatencyMs}");

        using var svc = new PhoneMicService(outputDeviceLister: () => Array.Empty<PhoneMicDeviceInfo>());

        // Idle reports default 48kHz
        var idle = svc.GetStatus();
        Assert.False(idle.Streaming);
        Assert.Equal(48000, idle.SampleRate);

        // Default Start() runs at native 48kHz
        var started48 = svc.Start();
        Assert.True(started48.Streaming);
        Assert.Equal(48000, started48.SampleRate);

        // Legacy 16kHz Start(16000) keeps exact 16kHz rate without pitch distortion
        var started16 = svc.Start(16000);
        Assert.True(started16.Streaming);
        Assert.Equal(16000, started16.SampleRate);

        // Feeding odd-length chunk does not throw and keeps pipeline healthy
        svc.FeedPcm16(new byte[321], 321);

        // Stop resets back to default 48kHz idle status
        svc.Stop();
        var afterStop = svc.GetStatus();
        Assert.False(afterStop.Streaming);
        Assert.Equal(48000, afterStop.SampleRate);
    }

    [Fact]
    public void PhoneMicService_TrimBufferSmoothly_DropsOnlyExcessOldestFrames_NeverWipesToZero_AndKeepsPcm16Alignment()
    {
        var format = new WaveFormat(48000, 16, 1);
        var buf = new BufferedWaveProvider(format)
        {
            DiscardOnBufferOverflow = true,
            BufferDuration = TimeSpan.FromMilliseconds(500)
        };

        // Fill with 12,000 samples (24,000 bytes = 250ms @ 48kHz mono PCM16), each sample tagged by index
        const int totalSamples = 12000;
        var input = new byte[totalSamples * 2];
        for (int i = 0; i < totalSamples; i++)
        {
            BinaryPrimitives.WriteInt16LittleEndian(input.AsSpan(i * 2, 2), (short)(i + 1));
        }
        buf.AddSamples(input, 0, input.Length);
        Assert.Equal(24000, buf.BufferedBytes);

        // Below threshold -> no trim
        int noTrim = PhoneMicService.TrimBufferSmoothly(buf, maxBufferedBytes: 25000, targetBufferedBytes: 12000);
        Assert.Equal(0, noTrim);
        Assert.Equal(24000, buf.BufferedBytes);

        // Exceeds threshold with odd target (10561) -> smoothly trims excess oldest frames,
        // preserves 2-byte PCM16 alignment, and NEVER wipes entire buffer to 0!
        int trimmed = PhoneMicService.TrimBufferSmoothly(buf, maxBufferedBytes: 20000, targetBufferedBytes: 10561);
        Assert.True(trimmed > 0);
        Assert.Equal(0, trimmed % 2);
        Assert.True(buf.BufferedBytes > 0, "Smooth trim must NEVER wipe entire buffer to 0");
        Assert.Equal(0, buf.BufferedBytes % 2);
        Assert.Equal(10560, buf.BufferedBytes); // Clamped down to 2-byte aligned target
        Assert.Equal(24000 - 10560, trimmed);

        // Verify surviving first sample is the exact continuous sample immediately following discarded oldest frames
        var peek = new byte[2];
        Assert.Equal(2, buf.Read(peek, 0, 2));
        short firstRemainingSample = BinaryPrimitives.ReadInt16LittleEndian(peek);
        int expectedSampleIndex = trimmed / 2;
        Assert.Equal((short)(expectedSampleIndex + 1), firstRemainingSample);
    }

    [Theory]
    [InlineData("NVIDIA Virtual Audio Device (Wave Extensible) (WDM)", false)]
    [InlineData("NVIDIA Virtual Audio Device", false)]
    [InlineData("Steam Streaming Speakers", false)]
    [InlineData("Steam Streaming Microphone", false)]
    [InlineData("Oculus Virtual Audio Device", false)]
    [InlineData("Meta Quest Virtual Audio", false)]
    [InlineData("VoiceMeeter Input (VB-Audio VoiceMeeter VAIO)", false)]
    [InlineData("Voicemeeter Aux Input", false)]
    [InlineData("Realtek(R) Audio Speakers", false)]
    [InlineData("Headphones (Bluetooth)", false)]
    [InlineData(null, false)]
    [InlineData("", false)]
    [InlineData("CABLE Input (VB-Audio Virtual Cable)", true)]
    [InlineData("CABLE Output (VB-Audio Virtual Cable)", true)]
    [InlineData("VB-Audio Hi-Fi Cable", true)]
    [InlineData("Line 1 (Virtual Audio Cable)", true)]
    public void PhoneMicService_IsVirtualCableDeviceName_StrictlyFiltersFalseVirtualDevices(
        string? deviceName,
        bool expected)
    {
        Assert.Equal(expected, PhoneMicService.IsVirtualCableDeviceName(deviceName));
    }

    [Fact]
    public async Task AudioStreamService_AdaptiveSubscriberQueueCapacity_Usb6VsLan18()
    {
        Assert.Equal(6, AudioStreamService.ResolveSubscriberQueueCapacity("usb"));
        Assert.Equal(6, AudioStreamService.ResolveSubscriberQueueCapacity("USB"));
        Assert.Equal(6, AudioStreamService.ResolveSubscriberQueueCapacity(" usb "));
        Assert.Equal(18, AudioStreamService.ResolveSubscriberQueueCapacity("lan"));
        Assert.Equal(18, AudioStreamService.ResolveSubscriberQueueCapacity("LAN"));
        Assert.Equal(18, AudioStreamService.ResolveSubscriberQueueCapacity("wifi"));
        Assert.Equal(18, AudioStreamService.ResolveSubscriberQueueCapacity(null));
        Assert.Equal(18, AudioStreamService.ResolveSubscriberQueueCapacity(""));

        using var svc = new AudioStreamService(enableHardwareAudio: false);

        // USB subscriber retains at most 6 latest chunks (DropOldest) and never injects live OS audio when hardware audio is disabled
        var (usbSubId, usbReader, usbStatus) = svc.Subscribe(
            AudioRoutingMode.Both,
            codec: AudioStreamService.CodecPcm16,
            bitrateKbps: 96,
            transport: "usb");
        try
        {
            Assert.False(usbStatus.Streaming);
            Assert.False(usbReader.TryRead(out _));

            for (int i = 0; i < 24; i++)
            {
                svc.DispatchPcm16ForTesting(new byte[] { (byte)i, 0, 0, 0 });
            }

            var usbReceived = new List<byte>();
            while (usbReader.TryRead(out var chunk))
            {
                usbReceived.Add(chunk[0]);
            }
            Assert.Equal(6, usbReceived.Count);
            Assert.Equal(new byte[] { 18, 19, 20, 21, 22, 23 }, usbReceived.ToArray());
        }
        finally
        {
            svc.Unsubscribe(usbSubId);
        }

        // LAN subscriber retains 18 latest chunks (~140ms Wi-Fi jitter cushion)
        var (lanSubId, lanReader, _) = svc.Subscribe(
            AudioRoutingMode.Both,
            codec: AudioStreamService.CodecPcm16,
            bitrateKbps: 96,
            transport: "lan");
        try
        {
            for (int i = 0; i < 24; i++)
            {
                svc.DispatchPcm16ForTesting(new byte[] { (byte)i, 0, 0, 0 });
            }

            var lanReceived = new List<byte>();
            while (lanReader.TryRead(out var chunk))
            {
                lanReceived.Add(chunk[0]);
            }
            Assert.Equal(18, lanReceived.Count);
            Assert.Equal((byte)6, lanReceived[0]);
            Assert.Equal((byte)23, lanReceived[^1]);
        }
        finally
        {
            svc.Unsubscribe(lanSubId);
        }

        // Backward-compatible 1-arg and 3-arg Subscribe overloads continue working cleanly
        var (compatSubId, compatReader, compatStatus) = svc.Subscribe(AudioRoutingMode.PhoneOnly);
        try
        {
            svc.DispatchPcm16ForTesting(new byte[] { 0x42, 0x00, 0x00, 0x00 });
            var got = await compatReader.ReadAsync(CancellationToken.None);
            Assert.Equal(0x42, got[0]);
            Assert.Equal(AudioStreamService.CodecPcm16, compatStatus.Encoding);
        }
        finally
        {
            svc.Unsubscribe(compatSubId);
        }
    }
}
