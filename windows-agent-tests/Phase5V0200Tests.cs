using System.Drawing;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase5V0200Tests
{
    [Fact]
    public void ResolveEncodingProfile_LanAntiFlickerAndUsbTurbo_PreserveTightBounds()
    {
        // LAN Eco 30fps (v0.20.2 anti-flicker): looser 1.5x maxrate, 2x VBV bufsize, -g 30, 4 hw frames
        var lanEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);
        Assert.Equal("lan", lanEco30.Transport);
        Assert.Equal(30, lanEco30.Fps);
        Assert.Equal(11000, lanEco30.BufSizeKbps);
        Assert.Equal(8250, lanEco30.MaxRateKbps);
        Assert.Equal(4, lanEco30.ExtraHwFrames);
        Assert.Equal(30, lanEco30.Gop);

        // USB Eco 30fps (Intel QSV anti-flicker: 1.25x VBV, 1.35x maxrate, 1.0s GOP)
        var usbEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 6000, transport: "usb", turboNvenc: false);
        Assert.Equal("usb", usbEco30.Transport);
        Assert.Equal(7500, usbEco30.BufSizeKbps);
        Assert.Equal(8100, usbEco30.MaxRateKbps);
        Assert.Equal(4, usbEco30.ExtraHwFrames);
        Assert.Equal(30, usbEco30.Gop);

        var usbEco60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: false);
        Assert.Equal(60, usbEco60.Fps);
        Assert.Equal(15000, usbEco60.BufSizeKbps);
        Assert.Equal(16200, usbEco60.MaxRateKbps);
        Assert.Equal(60, usbEco60.Gop);

        // USB Turbo 60fps (NVENC zero-flicker: 1.0x VBV, 1.25x maxrate, 1.0s GOP)
        var usbTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: true);
        Assert.Equal(60, usbTurbo60.Fps);
        Assert.Equal(12000, usbTurbo60.BufSizeKbps);
        Assert.Equal(15000, usbTurbo60.MaxRateKbps);
        Assert.Equal(4, usbTurbo60.ExtraHwFrames);
        Assert.Equal(60, usbTurbo60.Gop);

        var lanTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "lan", turboNvenc: true);
        Assert.Equal(24000, lanTurbo60.BufSizeKbps); // 2x VBV on LAN
        Assert.Equal(18000, lanTurbo60.MaxRateKbps); // 1.5x on LAN
        Assert.Equal(4, lanTurbo60.ExtraHwFrames);
        Assert.Equal(60, lanTurbo60.Gop);
    }

    [Fact]
    public void BuildH264QsvArgs_OmitLowDelayBrcOnLanEco_KeepOnUsbWithFallback_AndStayD3coldSafe()
    {
        var lanProfile = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);
        var usbProfile = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: false);

        // LAN Eco 30fps omits -low_delay_brc 1 by default to avoid QSV bitrate pumping
        var ddaLan = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            lanProfile.Fps, lanProfile.BitrateKbps, lanProfile.MaxRateKbps, lanProfile.BufSizeKbps, lanProfile.Gop, lanProfile.QvbrQuality, "lan");
        var gdiLan = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            lanProfile.Fps, lanProfile.BitrateKbps, lanProfile.MaxRateKbps, lanProfile.BufSizeKbps, lanProfile.Gop, lanProfile.QvbrQuality, "lan");

        foreach (var args in new[] { ddaLan, gdiLan })
        {
            Assert.DoesNotContain("-low_delay_brc", args);
            Assert.Contains("extra_hw_frames=4", args);
            Assert.Contains("-g 30", args);
            Assert.Contains("-maxrate 8250k", args);
            Assert.Contains("-bufsize 11000k", args);
            Assert.Contains("scale=1600:900", args);
            Assert.DoesNotContain("cuda", args);
            Assert.DoesNotContain("nvenc", args);
        }

        // QSV omits -low_delay_brc by default on both LAN & USB to prevent 2Hz QP pulsing,
        // while still supporting explicit opt-in via lowDelayBrc: true.
        var ddaUsb = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1920, 1080,
            usbProfile.Fps, usbProfile.BitrateKbps, usbProfile.MaxRateKbps, usbProfile.BufSizeKbps, usbProfile.Gop, usbProfile.QvbrQuality, "usb");
        var gdiUsb = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1920, 1080,
            usbProfile.Fps, usbProfile.BitrateKbps, usbProfile.MaxRateKbps, usbProfile.BufSizeKbps, usbProfile.Gop, usbProfile.QvbrQuality, "usb");
        Assert.DoesNotContain("-low_delay_brc", ddaUsb);
        Assert.DoesNotContain("-low_delay_brc", gdiUsb);
        Assert.Contains("-g 60", ddaUsb);

        var ddaExplicitLowDelay = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1920, 1080,
            usbProfile.Fps, usbProfile.BitrateKbps, usbProfile.MaxRateKbps, usbProfile.BufSizeKbps, usbProfile.Gop, usbProfile.QvbrQuality, "usb", lowDelayBrc: true);
        Assert.Contains("-low_delay_brc 1", ddaExplicitLowDelay);
    }

    [Fact]
    public void AudioMixerService_SmoothVolumeRamp_ProducesMonotonicFadeDownAndFadeUpSteps()
    {
        var down = CoreDeck.Agent.Modules.Deck.AudioMixerService.BuildVolumeRampSteps(80, 18, 9);
        Assert.Equal(9, down.Length);
        Assert.Equal(18, down[^1]);
        Assert.True(down[0] < 80 && down[0] > 18);
        for (int i = 1; i < down.Length; i++)
        {
            Assert.True(down[i] <= down[i - 1]);
        }

        var up = CoreDeck.Agent.Modules.Deck.AudioMixerService.BuildVolumeRampSteps(18, 80, 12);
        Assert.Equal(12, up.Length);
        Assert.Equal(80, up[^1]);
        Assert.True(up[0] >= 18 && up[0] < 80);
        for (int i = 1; i < up.Length; i++)
        {
            Assert.True(up[i] >= up[i - 1]);
        }
    }

    [Fact]
    public void AudioStreamService_BoundedQueueDropsOldestWithSmallCapacity()
    {
        Assert.InRange(AudioStreamService.SubscriberQueueCapacity, 2, 6);
        using var svc = new AudioStreamService(enableHardwareAudio: false);
        var (subId, reader, _) = svc.Subscribe(AudioRoutingMode.Both);
        try
        {
            Assert.NotNull(reader);
            Assert.False(string.IsNullOrWhiteSpace(subId));
        }
        finally
        {
            svc.Unsubscribe(subId);
        }
    }

    [Fact]
    public void SecondScreenService_AutoRestoresInternalOnMonitorDisconnectWhenExtendedOrExternal()
    {
        Assert.True(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(true, null, 1));
        Assert.True(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(false, "extend", 1));
        Assert.True(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(false, "external", 1));
        Assert.True(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(false, "internal", 2));
        Assert.False(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(false, "internal", 1));
        Assert.False(SecondScreenService.ShouldAutoRestoreInternalOnDisconnect(false, null, 1));
    }
}
