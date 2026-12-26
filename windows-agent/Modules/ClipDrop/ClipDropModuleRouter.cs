using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record PushClipboardRequest(string? Text);
public sealed record DeleteFilesBatchRequest(List<string>? Names);

public sealed class ClipDropModuleRouter : IDisposable
{
    private readonly ClipboardSyncService _clipboard;
    private readonly ScreenshotService _screenshot;
    private readonly FileTransferService _files;
    private LocalApiHost? _apiHost;

    public ClipDropModuleRouter(
        ClipboardSyncService clipboard,
        ScreenshotService screenshot,
        FileTransferService files)
    {
        _clipboard = clipboard;
        _screenshot = screenshot;
        _files = files;
        _clipboard.PcClipboardChanged += OnPcClipboardChanged;
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    public void StartEventListeners()
    {
        _clipboard.StartListening();
    }

    private void OnPcClipboardChanged(ClipboardEntry entry)
    {
        var payload = JsonSerializer.Serialize(new
        {
            type = "clipboard_update",
            text = entry.Text,
            hash = entry.Hash,
            source = entry.Source,
            updatedAtUtc = entry.UpdatedAtUtc
        });
        _apiHost?.BroadcastState(payload);
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- 2-Way Event-Driven Clipboard ---
        app.MapGet("/api/v1/clipdrop/clipboard", () =>
        {
            var latest = _clipboard.ReadCurrentFromOs();
            return Results.Ok(new
            {
                latest,
                history = _clipboard.GetHistory()
            });
        });

        app.MapPost("/api/v1/clipdrop/clipboard", (PushClipboardRequest req) =>
        {
            var (ok, entry, err) = _clipboard.PushFromRemote(req.Text);
            return ok
                ? Results.Ok(new { ok = true, entry })
                : Results.BadRequest(new { ok = false, error = err });
        });

        // --- 1-Tap Screenshot (PC -> Phone) ---
        app.MapGet("/api/v1/clipdrop/screenshot", (int? maxWidth, int? quality) =>
        {
            var capture = _screenshot.CapturePrimaryScreenJpeg(
                maxWidth ?? 1920,
                quality ?? 82);

            return Results.File(
                capture.JpegBytes,
                contentType: "image/jpeg",
                fileDownloadName: $"coredeck-screen-{capture.CapturedAtUtc:yyyyMMdd-HHmmss}.jpg");
        });

        // --- Fast LAN/USB File Transfer ---
        app.MapGet("/api/v1/clipdrop/files", () =>
        {
            return Results.Ok(new
            {
                folder = _files.SharedFolderPath,
                files = _files.ListFiles()
            });
        });

        app.MapPost("/api/v1/clipdrop/files/upload", async (HttpContext ctx) =>
        {
            var fileName = ctx.Request.Query["filename"].FirstOrDefault();
            if (ctx.Request.ContentLength is > FileTransferService.MaxTransferFileBytes)
            {
                return Results.StatusCode(StatusCodes.Status413PayloadTooLarge);
            }

            var saved = await _files.SaveIncomingFileAsync(fileName, ctx.Request.Body, ctx.RequestAborted);
            return Results.Ok(new
            {
                ok = true,
                file = saved,
                folder = _files.SharedFolderPath
            });
        });

        app.MapGet("/api/v1/clipdrop/files/download", (string? name) =>
        {
            var path = _files.ResolveExistingFilePath(name);
            if (path is null)
            {
                return Results.NotFound(new { error = "file_not_found" });
            }

            return Results.File(path, "application/octet-stream", Path.GetFileName(path));
        });

        app.MapDelete("/api/v1/clipdrop/files", (string? name) =>
        {
            var removed = _files.DeleteFile(name);
            return removed
                ? Results.Ok(new { ok = true, deleted = name })
                : Results.NotFound(new { error = "file_not_found" });
        });

        app.MapPost("/api/v1/clipdrop/files/delete-batch", (DeleteFilesBatchRequest req) =>
        {
            var names = req.Names ?? new List<string>();
            var count = _files.DeleteFiles(names);
            return Results.Ok(new { ok = true, deletedCount = count });
        });
    }

    public void Dispose()
    {
        _clipboard.PcClipboardChanged -= OnPcClipboardChanged;
        _clipboard.Dispose();
    }
}
