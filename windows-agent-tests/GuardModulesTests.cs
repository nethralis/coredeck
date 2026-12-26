using CoreDeck.Agent.Modules.Guard;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class GuardModulesTests
{
    [Fact]
    public void GuardEngine_IgnoresEventsWhenOff_AndDebouncesUsbWhenOn()
    {
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 12, 26, 16, 30, 0, TimeSpan.Zero));
        using var alarm = new AlarmService();
        var webcam = new WebcamCaptureService();
        using var engine = new GuardEngine(alarm, webcam, clock);

        int raised = 0;
        engine.AlertRaised += _ => raised++;

        // Disabled by default -> no alert
        Assert.Null(engine.HandleOsEvent("unlock", "Unlock", "Test"));
        Assert.Equal(0, raised);

        // Enable Guard Mode
        engine.UpdateConfig(new GuardConfig(
            Enabled: true,
            AlertOnUnlock: true,
            AlertOnUsbArrival: true,
            AlertOnChargerUnplug: true,
            AutoCaptureWebcam: false));

        var unlockAlert = engine.HandleOsEvent("unlock", "Laptop Di-Unlock", "Unlock test");
        Assert.NotNull(unlockAlert);
        Assert.Equal(1, raised);

        // USB arrival fires once, then debounces rapid duplicate within 2s
        var usb1 = engine.HandleOsEvent("usb_inserted", "USB Baru", "USB 1");
        var usbDup = engine.HandleOsEvent("usb_inserted", "USB Baru", "USB 2");
        Assert.NotNull(usb1);
        Assert.Null(usbDup);
        Assert.Equal(2, raised);

        // After 3s, USB arrival fires again
        clock.Advance(TimeSpan.FromSeconds(3));
        var usb2 = engine.HandleOsEvent("usb_inserted", "USB Baru", "USB 3");
        Assert.NotNull(usb2);
        Assert.Equal(3, raised);

        // Charger unplug
        var charger = engine.HandleOsEvent("charger_unplugged", "Charger Dicabut", "AC off");
        Assert.NotNull(charger);
        Assert.Equal(4, engine.GetStatus().Alerts.Count);

        engine.ClearAlerts();
        Assert.Empty(engine.GetStatus().Alerts);
    }
}
