using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Modules.Deck;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Net.Http.Headers;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record PushClipboardRequest(string? Text);
public sealed record DeleteFilesBatchRequest(List<string>? Names);
public sealed record StreamTokenRequest(string? Root, string? Path);

public sealed class ClipDropModuleRouter : IDisposable
{
    private readonly ClipboardSyncService _clipboard;
    private readonly ScreenshotService _screenshot;
    private readonly FileTransferService _files;
    private readonly FileBrowserService _browser;
    private readonly AutomationsService? _automations;
    private LocalApiHost? _apiHost;

    public ClipDropModuleRouter(
        ClipboardSyncService clipboard,
        ScreenshotService screenshot,
        FileTransferService files,
        FileBrowserService? browser = null,
        AutomationsService? automations = null)
    {
        _clipboard = clipboard;
        _screenshot = screenshot;
        _files = files;
        _browser = browser ?? new FileBrowserService();
        _automations = automations;
        _clipboard.PcClipboardChanged += OnPcClipboardChanged;
        _clipboard.PcClipboardImageCaptured += OnPcClipboardImageCaptured;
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

    private void OnPcClipboardImageCaptured(byte[] jpegBytes)
    {
        if (_automations is not null && !_automations.GetConfig().AutoClipScreenshots)
        {
            return;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                var autoSort = _automations?.GetConfig().AutoSortFiles ?? true;
                var fileName = $"AutoClip_{DateTimeOffset.Now:yyyyMMdd_HHmmss}.jpg";
                using var ms = new MemoryStream(jpegBytes, writable: false);
                var saved = await _files.SaveIncomingFileAsync(fileName, ms, CancellationToken.None, autoSort: autoSort);
                var payload = JsonSerializer.Serialize(new
                {
                    type = "auto_clip_screenshot",
                    fileName = saved.Name,
                    sizeBytes = saved.SizeBytes
                });
                _apiHost?.BroadcastState(payload);
            }
            catch { }
        });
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

        // --- 1-Tap Screenshot (PC -> Phone, supports primary or all screens + optional ClipDrop save) ---
        app.MapGet("/api/v1/clipdrop/screenshot", async (
            int? maxWidth,
            int? quality,
            bool? allScreens,
            bool? saveToClipDrop,
            CancellationToken ct) =>
        {
            var captureAll = allScreens == true;
            var capture = captureAll
                ? _screenshot.CaptureAllScreensJpeg(maxWidth ?? 3840, quality ?? 82)
                : _screenshot.CapturePrimaryScreenJpeg(maxWidth ?? 1920, quality ?? 82);

            var fileName = captureAll
                ? $"CoreDeck_AllScreens_{capture.CapturedAtUtc:yyyyMMdd_HHmmss}.jpg"
                : $"coredeck-screen-{capture.CapturedAtUtc:yyyyMMdd-HHmmss}.jpg";

            if (saveToClipDrop == true)
            {
                try
                {
                    var autoSort = _automations?.GetConfig().AutoSortFiles ?? true;
                    using var ms = new MemoryStream(capture.JpegBytes, writable: false);
                    await _files.SaveIncomingFileAsync(fileName, ms, ct, autoSort: autoSort);
                }
                catch
                {
                    // Best-effort Files folder save; still return image bytes to phone
                }
            }

            return Results.File(
                capture.JpegBytes,
                contentType: "image/jpeg",
                fileDownloadName: fileName);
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

            var autoSort = _automations?.GetConfig().AutoSortFiles ?? true;
            var saved = await _files.SaveIncomingFileAsync(fileName, ctx.Request.Body, ctx.RequestAborted, autoSort: autoSort);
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

            return Results.File(path, FileBrowserService.GetMimeType(path), Path.GetFileName(path), enableRangeProcessing: true);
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

        // --- Browse PC (Whitelisted Roots + Search + HTTP Range Streaming) ---
        app.MapGet("/api/v1/files/browse/roots", () => Results.Ok(new
        {
            roots = _browser.ListRoots()
        }));

        app.MapGet("/api/v1/files/browse", (string? root, string? path, string? q, int? offset, int? limit, bool? refresh) =>
        {
            var page = _browser.BrowsePaged(
                root ?? "downloads",
                path,
                q,
                offset ?? 0,
                limit ?? 40,
                bypassCache: refresh == true);
            return page.Ok
                ? Results.Ok(new
                {
                    ok = true,
                    root = root ?? "downloads",
                    currentPath = page.CurrentPath,
                    entries = page.Entries,
                    totalCount = page.TotalCount,
                    offset = page.Offset,
                    limit = page.Limit,
                    hasMore = page.HasMore
                })
                : Results.BadRequest(new { ok = false, error = page.Error ?? "browse_failed" });
        });

        app.MapGet("/api/v1/files/browse/thumb", async (HttpContext ctx, string? root, string? path, int? size, CancellationToken ct) =>
        {
            var bytes = await _browser.GetOrGenerateThumbnailAsync(root, path, size ?? FileBrowserService.DefaultThumbSizePx, ct);
            if (bytes is null || bytes.Length == 0)
            {
                return Results.NotFound();
            }
            ctx.Response.Headers.CacheControl = "private, max-age=3600";
            return Results.File(bytes, contentType: "image/jpeg");
        });

        app.MapGet("/api/v1/files/browse/content", (string? root, string? path) =>
        {
            var fullPath = _browser.ResolveSafePath(root, path, out _);
            if (fullPath is null || !File.Exists(fullPath))
            {
                return Results.NotFound(new { error = "file_not_found" });
            }

            var mime = FileBrowserService.GetMimeType(fullPath);
            return Results.File(fullPath, contentType: mime, fileDownloadName: Path.GetFileName(fullPath), enableRangeProcessing: true);
        });

        app.MapPost("/api/v1/files/browse/stream-token", (StreamTokenRequest req) =>
        {
            var created = _browser.CreateStreamToken(req.Root, req.Path);
            if (created is null)
            {
                return Results.NotFound(new { ok = false, error = "file_not_found" });
            }

            var (token, entry) = created.Value;
            var safeUrlFile = Uri.EscapeDataString(entry.FileName);
            return Results.Ok(new
            {
                ok = true,
                token,
                streamUrlPath = $"/api/v1/files/stream/{token}/{safeUrlFile}",
                contentType = entry.ContentType,
                fileName = entry.FileName,
                sizeBytes = entry.SizeBytes
            });
        });

        IResult ServeStreamToken(HttpContext ctx, string token)
        {
            var entry = _browser.ValidateStreamToken(token);
            if (entry is null)
            {
                return Results.Unauthorized();
            }

            ctx.Response.Headers.AcceptRanges = "bytes";
            ctx.Response.Headers.CacheControl = "private, max-age=300";

            if (HttpMethods.IsHead(ctx.Request.Method))
            {
                ctx.Response.ContentType = entry.ContentType;
                ctx.Response.ContentLength = entry.SizeBytes;
                return Results.StatusCode(StatusCodes.Status200OK);
            }

            var stream = new FileStream(
                entry.FullPath,
                FileMode.Open,
                FileAccess.Read,
                FileShare.ReadWrite,
                bufferSize: 128 * 1024,
                options: FileOptions.Asynchronous | FileOptions.SequentialScan);
            var lastModified = entry.LastWriteTicks > 0
                ? new DateTimeOffset(entry.LastWriteTicks, TimeSpan.Zero)
                : (DateTimeOffset?)null;
            var etag = new EntityTagHeaderValue($"\"{entry.SizeBytes:x}-{entry.LastWriteTicks:x}\"");
            return Results.File(
                stream,
                contentType: entry.ContentType,
                lastModified: lastModified,
                entityTag: etag,
                enableRangeProcessing: true);
        }

        app.MapMethods("/api/v1/files/stream/{token}", new[] { "GET", "HEAD" }, ServeStreamToken);
        app.MapMethods("/api/v1/files/stream/{token}/{*fileName}", new[] { "GET", "HEAD" },
            (HttpContext ctx, string token, string? fileName) => ServeStreamToken(ctx, token));
    }

    public void Dispose()
    {
        _clipboard.PcClipboardChanged -= OnPcClipboardChanged;
        _clipboard.PcClipboardImageCaptured -= OnPcClipboardImageCaptured;
        _clipboard.Dispose();
    }
}
