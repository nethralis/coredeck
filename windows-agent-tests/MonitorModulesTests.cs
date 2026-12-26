using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Monitor;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class MonitorModulesTests
{
    [Fact]
    public void MonitorEngine_StartsPaused_WithZeroOpenHardwareHandles()
    {
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 12, 26, 16, 0, 0, TimeSpan.Zero));
        using var telemetry = new HardwareTelemetryService();
        var power = new PowerService();
        using var engine = new MonitorEngine(telemetry, power, clock);

        var status = engine.GetStatus();
        Assert.True(status.IsPaused);
        Assert.Equal(0, status.ActiveLeaseCount);
        Assert.False(status.IncludeGpu);
        Assert.False(telemetry.IsSensorHandleOpen);
    }

    [Fact]
    public void MonitorEngine_LeaseExpiryAndRelease_ReturnsToPausedCleanly()
    {
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 12, 26, 16, 0, 0, TimeSpan.Zero));
        using var telemetry = new HardwareTelemetryService();
        var power = new PowerService();
        using var engine = new MonitorEngine(telemetry, power, clock);

        var active = engine.SetLease("phone-1", active: true, includeGpu: false, ttl: TimeSpan.FromSeconds(10));
        Assert.False(active.IsPaused);
        Assert.Equal(1, active.ActiveLeaseCount);
        Assert.False(active.IncludeGpu);

        // Explicit release pauses immediately
        engine.ReleaseClient("phone-1");
        var afterRelease = engine.GetStatus();
        Assert.True(afterRelease.IsPaused);
        Assert.Equal(0, afterRelease.ActiveLeaseCount);

        // Lease expiry also pauses automatically
        engine.SetLease("phone-2", active: true, includeGpu: true, ttl: TimeSpan.FromSeconds(10));
        Assert.True(engine.GetStatus().IncludeGpu);
        clock.Advance(TimeSpan.FromSeconds(11));
        var afterExpiry = engine.GetStatus();
        Assert.True(afterExpiry.IsPaused);
        Assert.Equal(0, afterExpiry.ActiveLeaseCount);
    }

    [Fact]
    public void MonitorEngine_OverheatThresholdClamped_AndWatcherTogglesCleanly()
    {
        using var telemetry = new HardwareTelemetryService();
        var power = new PowerService();
        using var engine = new MonitorEngine(telemetry, power);

        var overheat = engine.ConfigureOverheat(enabled: true, thresholdC: 150);
        Assert.False(overheat.IsPaused);
        Assert.True(overheat.Overheat.Enabled);
        Assert.Equal(100, overheat.Overheat.ThresholdC);

        engine.ConfigureOverheat(enabled: false, thresholdC: 50);
        Assert.Equal(70, engine.GetStatus().Overheat.ThresholdC);
        Assert.True(engine.GetStatus().IsPaused);

        var watcher = engine.ConfigureWatcher(enabled: true, pid: Environment.ProcessId, processName: "dotnet", autoSleep: true);
        Assert.True(watcher.Watcher.Enabled);
        Assert.True(watcher.Watcher.AutoSleepOnFinish);

        var disabled = engine.ConfigureWatcher(enabled: false, pid: null, processName: null, autoSleep: false);
        Assert.False(disabled.Watcher.Enabled);
        Assert.True(disabled.IsPaused);
    }
}
