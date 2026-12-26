using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Modules.Deck;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Guard;

public sealed record GuardConfigRequest(
    bool Enabled,
    bool AlertOnUnlock = true,
    bool AlertOnUsbArrival = true,
    bool AlertOnChargerUnplug = true,
    bool AutoCaptureWebcam = false);

public sealed record AlarmActionRequest(bool Active, int MaxDurationSeconds = 30);

public sealed class GuardModuleRouter : IDisposable
{
    private readonly GuardEngine _engine;
    private readonly AlarmService _alarm;
    private readonly PowerService _power;
    private LocalApiHost? _apiHost;

    public GuardModuleRouter(GuardEngine engine, AlarmService alarm, PowerService power)
    {
        _engine = engine;
        _alarm = alarm;
        _power = power;
        _engine.AlertRaised += OnAlertRaised;
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    public void StartEventListeners()
    {
        _engine.StartEventListeners();
    }

    public void MapEndpoints(WebApplication app)
    {
        app.MapGet("/api/v1/guard/status", () => Results.Ok(_engine.GetStatus()));

        app.MapPost("/api/v1/guard/config", (GuardConfigRequest req) =>
        {
            var status = _engine.UpdateConfig(new GuardConfig(
                req.Enabled,
                req.AlertOnUnlock,
                req.AlertOnUsbArrival,
                req.AlertOnChargerUnplug,
                req.AutoCaptureWebcam));
            return Results.Ok(status);
        });

        app.MapDelete("/api/v1/guard/alerts", () =>
        {
            _engine.ClearAlerts();
            return Results.Ok(new { ok = true });
        });

        app.MapPost("/api/v1/guard/alarm", (AlarmActionRequest req) =>
        {
            if (req.Active)
            {
                var ok = _alarm.Start(req.MaxDurationSeconds);
                return ok
                    ? Results.Ok(new { ok = true, alarmRinging = true })
                    : Results.Problem("Gagal membunyikan alarm.");
            }
            _alarm.Stop();
            return Results.Ok(new { ok = true, alarmRinging = false });
        });

        app.MapPost("/api/v1/guard/lock", () =>
        {
            var res = _power.Execute("lock");
            return Results.Ok(res);
        });

        // On-demand single-frame webcam capture (webcam stays completely OFF at idle)
        app.MapPost("/api/v1/guard/webcam/capture", async (CancellationToken ct) =>
        {
            var result = await _engine.CaptureManualSnapshotAsync(ct);
            if (!result.Success || result.JpegBytes is null)
            {
                return Results.BadRequest(new { ok = false, error = result.Error ?? "webcam_failed" });
            }

            return Results.File(
                result.JpegBytes,
                contentType: "image/jpeg",
                fileDownloadName: $"coredeck-guard-{result.CapturedAtUtc:yyyyMMdd-HHmmss}.jpg");
        });

        app.MapGet("/api/v1/guard/webcam/latest", () =>
        {
            var bytes = _engine.GetLatestSnapshotJpeg();
            if (bytes is null)
            {
                return Results.NotFound(new { error = "no_snapshot" });
            }
            return Results.File(bytes, "image/jpeg", "coredeck-guard-latest.jpg");
        });
    }

    private void OnAlertRaised(GuardAlertItem alert)
    {
        var payload = JsonSerializer.Serialize(new
        {
            type = "guard_alert",
            alert
        });
        _apiHost?.BroadcastState(payload);
    }

    public void Dispose()
    {
        _engine.AlertRaised -= OnAlertRaised;
        _engine.Dispose();
    }
}
