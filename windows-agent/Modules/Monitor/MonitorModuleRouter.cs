using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Monitor;

public sealed record MonitorLeaseRequest(bool Active, bool IncludeGpu = false);
public sealed record WatcherConfigRequest(bool Enabled, int? Pid, string? ProcessName, bool AutoSleep = false);
public sealed record OverheatConfigRequest(bool Enabled, int ThresholdC = 90);

public sealed class MonitorModuleRouter : IDisposable
{
    private static readonly JsonSerializerOptions CamelJson = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private readonly MonitorEngine _engine;
    private readonly HardwareTelemetryService _telemetry;
    private LocalApiHost? _apiHost;

    public MonitorModuleRouter(MonitorEngine engine, HardwareTelemetryService telemetry)
    {
        _engine = engine;
        _telemetry = telemetry;
        _engine.SnapshotProduced += OnSnapshotProduced;
        _engine.WatcherFinished += OnWatcherFinished;
        _engine.OverheatAlertTriggered += OnOverheatAlertTriggered;
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
        _apiHost.ControlMessageReceived += HandleWebSocketMessage;
        _apiHost.ClientDisconnected += OnClientDisconnected;
    }

    public void MapEndpoints(WebApplication app)
    {
        app.MapGet("/api/v1/monitor/status", () => Results.Ok(_engine.GetStatus()));

        app.MapPost("/api/v1/monitor/lease", (HttpContext ctx, MonitorLeaseRequest req) =>
        {
            var clientId = ctx.Items[HmacAuthMiddleware.ClientIdItemKey]?.ToString() ?? "default";
            var status = _engine.SetLease(clientId, req.Active, req.IncludeGpu);
            return Results.Ok(status);
        });

        app.MapGet("/api/v1/monitor/snapshot", (bool? includeGpu) =>
        {
            var snap = _telemetry.Capture(includeGpu ?? false);
            // If no active background lease, close sensor handles immediately after one-shot read.
            if (_engine.GetStatus().IsPaused)
            {
                _telemetry.EnsureClosed();
            }
            return Results.Ok(snap);
        });

        app.MapGet("/api/v1/monitor/processes", () =>
        {
            return Results.Ok(new { processes = MonitorEngine.ListTopProcesses() });
        });

        app.MapPost("/api/v1/monitor/watcher", (WatcherConfigRequest req) =>
        {
            var status = _engine.ConfigureWatcher(req.Enabled, req.Pid, req.ProcessName, req.AutoSleep);
            return Results.Ok(status);
        });

        app.MapPost("/api/v1/monitor/overheat", (OverheatConfigRequest req) =>
        {
            var status = _engine.ConfigureOverheat(req.Enabled, req.ThresholdC);
            return Results.Ok(status);
        });
    }

    private void HandleWebSocketMessage(string clientId, JsonElement root)
    {
        if (!root.TryGetProperty("type", out var typeEl)) return;
        if (!string.Equals(typeEl.GetString(), "monitor_subscribe", StringComparison.OrdinalIgnoreCase)) return;

        var active = root.TryGetProperty("active", out var actEl) && actEl.GetBoolean();
        var includeGpu = root.TryGetProperty("includeGpu", out var gpuEl) && gpuEl.GetBoolean();
        _engine.SetLease(clientId, active, includeGpu);
    }

    private void OnClientDisconnected(string clientId)
    {
        _engine.ReleaseClient(clientId);
    }

    private void OnSnapshotProduced(TelemetrySnapshot snap)
    {
        var json = JsonSerializer.Serialize(new
        {
            type = "monitor_snapshot",
            data = snap
        }, CamelJson);
        _apiHost?.BroadcastState(json);
    }

    private void OnWatcherFinished(string processName, bool autoSleepTriggered)
    {
        var json = JsonSerializer.Serialize(new
        {
            type = "watcher_finished",
            @event = "watch_done",
            processName,
            autoSleepTriggered,
            timestampUtc = DateTimeOffset.UtcNow
        }, CamelJson);
        _apiHost?.BroadcastState(json);
    }

    private void OnOverheatAlertTriggered(double cpuTempC, int thresholdC)
    {
        var json = JsonSerializer.Serialize(new
        {
            type = "overheat_alert",
            cpuTempC,
            thresholdC,
            timestampUtc = DateTimeOffset.UtcNow
        }, CamelJson);
        _apiHost?.BroadcastState(json);
    }

    public void Dispose()
    {
        _engine.SnapshotProduced -= OnSnapshotProduced;
        _engine.WatcherFinished -= OnWatcherFinished;
        _engine.OverheatAlertTriggered -= OnOverheatAlertTriggered;
        if (_apiHost is not null)
        {
            _apiHost.ControlMessageReceived -= HandleWebSocketMessage;
            _apiHost.ClientDisconnected -= OnClientDisconnected;
        }
        _engine.Dispose();
    }
}
