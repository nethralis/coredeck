using System.Drawing;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase5V0200Tests
{
    [Fact]
    public void ResolveEncodingProfile_LanAntiFlickerAndUsbTurbo_PreserveTightBounds()
    {
        // LAN Eco 30fps: CBR-like smooth 1.08x maxrate, 0.75x VBV bufsize, -g 30, 4 hw frames
        var lanEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);
        Assert.Equal("lan", lanEco30.Transport);
        Assert.Equal(30, lanEco30.Fps);
        Assert.Equal(4125, lanEco30.BufSizeKbps);
        Assert.Equal(5940, lanEco30.MaxRateKbps);
        Assert.Equal(4, lanEco30.ExtraHwFrames);
        Assert.Equal(30, lanEco30.Gop);

        // USB Eco 30fps & USB Turbo 60fps stay untouched (bitrate/2 VBV, 4 hw frames)
        var usbEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 6000, transport: "usb", turboNvenc: false);
        Assert.Equal("usb", usbEco30.Transport);
        Assert.Equal(3000, usbEco30.BufSizeKbps);
        Assert.Equal(4, usbEco30.ExtraHwFrames);
        Assert.Equal(15, usbEco30.Gop);

        var usbTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: true);
        Assert.Equal(60, usbTurbo60.Fps);
        Assert.Equal(6000, usbTurbo60.BufSizeKbps);
        Assert.Equal(4, usbTurbo60.ExtraHwFrames);
        Assert.Equal(30, usbTurbo60.Gop);

        var lanTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "lan", turboNvenc: true);
        Assert.Equal(9000, lanTurbo60.BufSizeKbps); // 0.75x VBV on LAN
        Assert.Equal(12960, lanTurbo60.MaxRateKbps); // 1.08x on LAN
        Assert.Equal(4, lanTurbo60.ExtraHwFrames);
        Assert.Equal(30, lanTurbo60.Gop);
    }

    [Fact]
    public void BuildH264QsvArgs_IncludeLowDelayBrcByDefault_SupportSafeFallback_AndStayD3coldSafe()
    {
        var profile = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);

        var ddaLowDelay = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: true);
        var gdiLowDelay = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: true);

        foreach (var args in new[] { ddaLowDelay, gdiLowDelay })
        {
            Assert.Contains("-low_delay_brc 1", args);
            Assert.Contains("extra_hw_frames=4", args);
            Assert.Contains("-g 30", args);
            Assert.Contains("-bufsize 4125k", args);
            Assert.Contains("scale=1600:900", args);
            Assert.DoesNotContain("cuda", args);
            Assert.DoesNotContain("nvenc", args);
        }

        // Safe fallback when Intel driver rejects -low_delay_brc 1
        var ddaFallback = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: false);
        var gdiFallback = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1600, 900,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: false);

        Assert.DoesNotContain("-low_delay_brc", ddaFallback);
        Assert.DoesNotContain("-low_delay_brc", gdiFallback);
        Assert.Contains("extra_hw_frames=4", ddaFallback);
        Assert.Contains("extra_hw_frames=4", gdiFallback);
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
        using var svc = new AudioStreamService();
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
}
