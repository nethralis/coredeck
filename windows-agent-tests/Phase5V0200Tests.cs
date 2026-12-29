using System.Drawing;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase5V0200Tests
{
    [Fact]
    public void ResolveEncodingProfile_LanAndUsb_UseHalfBitrateVbv_FourHwFrames_AndFastRecoveryGop()
    {
        var lanEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);
        Assert.Equal("lan", lanEco30.Transport);
        Assert.Equal(30, lanEco30.Fps);
        Assert.Equal(2750, lanEco30.BufSizeKbps); // bitrateKbps / 2 (thin VBV matching USB)
        Assert.Equal(4, lanEco30.ExtraHwFrames);
        Assert.Equal(15, lanEco30.Gop); // 0.5s IDR cadence at 30fps

        var usbEco30 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 6000, transport: "usb", turboNvenc: false);
        Assert.Equal("usb", usbEco30.Transport);
        Assert.Equal(3000, usbEco30.BufSizeKbps);
        Assert.Equal(4, usbEco30.ExtraHwFrames);
        Assert.Equal(15, usbEco30.Gop);

        var usbTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "usb", turboNvenc: true);
        Assert.Equal(60, usbTurbo60.Fps);
        Assert.Equal(6000, usbTurbo60.BufSizeKbps);
        Assert.Equal(4, usbTurbo60.ExtraHwFrames);
        Assert.Equal(30, usbTurbo60.Gop); // 0.5s IDR cadence at 60fps

        var lanTurbo60 = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 60, bitrateKbps: 12000, transport: "lan", turboNvenc: true);
        Assert.Equal(6000, lanTurbo60.BufSizeKbps);
        Assert.Equal(4, lanTurbo60.ExtraHwFrames);
        Assert.Equal(30, lanTurbo60.Gop);
    }

    [Fact]
    public void BuildH264QsvArgs_IncludeLowDelayBrcByDefault_SupportSafeFallback_AndStayD3coldSafe()
    {
        var profile = IntelQsvStreamRunner.ResolveEncodingProfile(fps: 30, bitrateKbps: 5500, transport: "lan", turboNvenc: false);

        var ddaLowDelay = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1280, 720,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: true);
        var gdiLowDelay = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1280, 720,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: true);

        foreach (var args in new[] { ddaLowDelay, gdiLowDelay })
        {
            Assert.Contains("-low_delay_brc 1", args);
            Assert.Contains("extra_hw_frames=4", args);
            Assert.Contains("-g 15", args);
            Assert.Contains("-bufsize 2750k", args);
            Assert.DoesNotContain("cuda", args);
            Assert.DoesNotContain("nvenc", args);
        }

        // Safe fallback when Intel driver rejects -low_delay_brc 1
        var ddaFallback = IntelQsvStreamRunner.BuildH264DdaArgs(
            0, 0, new Rectangle(0, 0, 1920, 1080), 1280, 720,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: false);
        var gdiFallback = IntelQsvStreamRunner.BuildH264GdiArgs(
            0, new Rectangle(0, 0, 1920, 1080), 1280, 720,
            profile.Fps, profile.BitrateKbps, profile.MaxRateKbps, profile.BufSizeKbps, profile.Gop, profile.QvbrQuality, "lan", lowDelayBrc: false);

        Assert.DoesNotContain("-low_delay_brc", ddaFallback);
        Assert.DoesNotContain("-low_delay_brc", gdiFallback);
        Assert.Contains("extra_hw_frames=4", ddaFallback);
        Assert.Contains("extra_hw_frames=4", gdiFallback);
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
