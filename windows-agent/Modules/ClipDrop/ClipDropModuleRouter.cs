using System.Globalization;
using System.Text;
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
    private readonly VideoHlsTranscodeService _hlsTranscoder;
    private readonly bool _ownsHlsTranscoder;
    private readonly AutomationsService? _automations;
    private LocalApiHost? _apiHost;

    public ClipDropModuleRouter(
        ClipboardSyncService clipboard,
        ScreenshotService screenshot,
        FileTransferService files,
        FileBrowserService? browser = null,
        AutomationsService? automations = null,
        VideoHlsTranscodeService? hlsTranscoder = null)
    {
        _clipboard = clipboard;
        _screenshot = screenshot;
        _files = files;
        if (hlsTranscoder is not null)
        {
            _hlsTranscoder = hlsTranscoder;
            _ownsHlsTranscoder = false;
        }
        else if (browser?.HlsTranscoder is not null)
        {
            _hlsTranscoder = browser.HlsTranscoder;
            _ownsHlsTranscoder = false;
        }
        else
        {
            _hlsTranscoder = new VideoHlsTranscodeService();
            _ownsHlsTranscoder = true;
        }
        _browser = browser ?? new FileBrowserService(hlsTranscoder: _hlsTranscoder);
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
                    sizeBytes = saved.SizeBytes,
                    capturedAtUtc = DateTimeOffset.UtcNow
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

        app.MapGet("/api/v1/clipdrop/clipboard/image", () =>
        {
            var jpeg = _clipboard.GetLatestImageJpeg();
            if (jpeg is null || jpeg.Length == 0)
            {
                return Results.NotFound(new { ok = false, error = "no_clipboard_image" });
            }
            return Results.File(jpeg, contentType: "image/jpeg", fileDownloadName: "pc-clipboard.jpg");
        });

        app.MapPost("/api/v1/clipdrop/clipboard/image", async (HttpContext ctx) =>
        {
            if (ctx.Request.ContentLength is > ClipboardSyncService.MaxClipboardImageBytes)
            {
                return Results.StatusCode(StatusCodes.Status413PayloadTooLarge);
            }

            using var ms = new MemoryStream();
            await ctx.Request.Body.CopyToAsync(ms, ctx.RequestAborted);
            var bytes = ms.ToArray();
            if (bytes.Length > ClipboardSyncService.MaxClipboardImageBytes)
            {
                return Results.StatusCode(StatusCodes.Status413PayloadTooLarge);
            }

            var (ok, width, height, sizeBytes, err) = _clipboard.PushImageFromRemote(bytes);
            if (!ok)
            {
                return Results.BadRequest(new { ok = false, error = err });
            }

            if (string.Equals(ctx.Request.Query["saveToDrop"].FirstOrDefault(), "true", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    var autoSort = _automations?.GetConfig().AutoSortFiles ?? true;
                    var rawName = ctx.Request.Query["filename"].FirstOrDefault();
                    var fileName = string.IsNullOrWhiteSpace(rawName)
                        ? $"PhoneClip_{DateTimeOffset.Now:yyyyMMdd_HHmmss}.jpg"
                        : rawName;
                    using var saveStream = new MemoryStream(bytes, writable: false);
                    await _files.SaveIncomingFileAsync(fileName, saveStream, ctx.RequestAborted, autoSort: autoSort);
                }
                catch { }
            }

            return Results.Ok(new { ok = true, width, height, sizeBytes });
        });

        app.MapPost("/api/v1/clipdrop/ring-phone", () =>
        {
            var payload = JsonSerializer.Serialize(new
            {
                type = "ring_phone",
                action = "start",
                fromHost = Environment.MachineName,
                timestampUtc = DateTimeOffset.UtcNow
            });
            _apiHost?.BroadcastState(payload);
            return Results.Ok(new
            {
                ok = true,
                connectedClients = _apiHost?.ConnectedWebSocketCount ?? 0
            });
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

        app.MapGet("/api/v1/files/browse/preview", async (HttpContext ctx, string? root, string? path, int? maxWidth, int? quality, CancellationToken ct) =>
        {
            var preview = await _browser.GetOrGeneratePreviewResultAsync(
                root,
                path,
                maxWidth ?? FileBrowserService.DefaultPreviewMaxWidthPx,
                quality ?? FileBrowserService.DefaultPreviewQuality,
                ct);
            if (preview is null || preview.Bytes.Length == 0)
            {
                return Results.NotFound(new { error = "preview_unavailable" });
            }
            ctx.Response.Headers.CacheControl = "private, max-age=3600";
            return Results.File(preview.Bytes, contentType: preview.ContentType);
        });

        app.MapGet("/api/v1/files/browse/content", async (HttpContext ctx, string? root, string? path, bool? preview, int? maxWidth, int? quality, CancellationToken ct) =>
        {
            if (preview == true)
            {
                var previewRes = await _browser.GetOrGeneratePreviewResultAsync(
                    root,
                    path,
                    maxWidth ?? FileBrowserService.DefaultPreviewMaxWidthPx,
                    quality ?? FileBrowserService.DefaultPreviewQuality,
                    ct);
                if (previewRes is { Bytes.Length: > 0 })
                {
                    ctx.Response.Headers.CacheControl = "private, max-age=3600";
                    return Results.File(previewRes.Bytes, contentType: previewRes.ContentType);
                }
            }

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
            var isVideo = string.Equals(FileBrowserService.GetCategory(entry.FileName), "video", StringComparison.OrdinalIgnoreCase);
            var hasSubtitle = isVideo && VideoHlsTranscodeService.FindSidecarSubtitle(entry.FullPath) is not null;
            var isDirectFriendly = isVideo && _hlsTranscoder.GetFastDirectFriendlyHint(entry.FullPath, entry.SizeBytes, entry.LastWriteTicks);

            return Results.Ok(new
            {
                ok = true,
                token,
                streamUrlPath = $"/api/v1/files/stream/{token}/{safeUrlFile}",
                hlsPlaylistPath = isVideo ? $"/api/v1/files/hls/{token}/index.m3u8" : null,
                subtitleUrlPath = hasSubtitle ? $"/api/v1/files/subtitle/{token}" : null,
                isDirectFriendly,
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

            FileStream stream;
            try
            {
                stream = new FileStream(
                    entry.FullPath,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.ReadWrite,
                    bufferSize: 128 * 1024,
                    options: FileOptions.Asynchronous | FileOptions.SequentialScan);
            }
            catch (FileNotFoundException)
            {
                return Results.NotFound(new { error = "file_not_found" });
            }
            catch (Exception)
            {
                return Results.StatusCode(StatusCodes.Status503ServiceUnavailable);
            }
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

        // --- Hardware-Accelerated On-The-Fly VOD HLS (720p / 1080p) ---
        app.MapMethods("/api/v1/files/hls/{token}/index.m3u8", new[] { "GET", "HEAD" },
            async (HttpContext ctx, string token, string? quality, int? prefetch, CancellationToken ct) =>
            {
                var entry = _browser.ValidateStreamToken(token);
                if (entry is null)
                {
                    return Results.Unauthorized();
                }

                // Always warm segments 0, 1, 2 on GET (or explicit prefetch=1); skip encode work on HEAD.
                var shouldPrefetch = !HttpMethods.IsHead(ctx.Request.Method) || prefetch == 1;
                var playlist = await _hlsTranscoder.GetPlaylistAsync(
                    entry.FullPath,
                    entry.SizeBytes,
                    entry.LastWriteTicks,
                    quality,
                    triggerPrefetch: shouldPrefetch,
                    ct);
                if (playlist is null)
                {
                    return Results.StatusCode(StatusCodes.Status503ServiceUnavailable);
                }

                var payloadBytes = Encoding.UTF8.GetBytes(playlist.PlaylistContent);
                ctx.Response.Headers.CacheControl = "private, max-age=300";
                if (HttpMethods.IsHead(ctx.Request.Method))
                {
                    ctx.Response.ContentType = "application/vnd.apple.mpegurl; charset=utf-8";
                    ctx.Response.ContentLength = payloadBytes.Length;
                    return Results.StatusCode(StatusCodes.Status200OK);
                }

                return Results.Bytes(payloadBytes, contentType: "application/vnd.apple.mpegurl; charset=utf-8");
            });

        app.MapMethods("/api/v1/files/hls/{token}/{segmentName}", new[] { "GET", "HEAD" },
            async (HttpContext ctx, string token, string segmentName, string? quality, CancellationToken ct) =>
            {
                var entry = _browser.ValidateStreamToken(token);
                if (entry is null)
                {
                    return Results.Unauthorized();
                }

                if (!TryParseSegmentIndex(segmentName, out var segmentIndex))
                {
                    return Results.NotFound(new { error = "invalid_segment" });
                }

                var isHead = HttpMethods.IsHead(ctx.Request.Method);
                var segmentPath = await _hlsTranscoder.GetOrEncodeSegmentAsync(
                    entry.FullPath,
                    entry.SizeBytes,
                    entry.LastWriteTicks,
                    segmentIndex,
                    quality,
                    triggerPrefetchNext: !isHead,
                    ct);

                if (segmentPath is null || !File.Exists(segmentPath))
                {
                    return Results.NotFound(new { error = "segment_unavailable" });
                }

                ctx.Response.Headers.CacheControl = "private, max-age=3600";
                ctx.Response.Headers.AcceptRanges = "bytes";
                if (isHead)
                {
                    ctx.Response.ContentType = "video/mp2t";
                    ctx.Response.ContentLength = new FileInfo(segmentPath).Length;
                    return Results.StatusCode(StatusCodes.Status200OK);
                }

                return Results.File(segmentPath, contentType: "video/mp2t", enableRangeProcessing: true);
            });

        // --- Sidecar Subtitle Auto-Detection (.srt / .vtt) ---
        app.MapMethods("/api/v1/files/subtitle/{token}", new[] { "GET", "HEAD" },
            (HttpContext ctx, string token) =>
            {
                var entry = _browser.ValidateStreamToken(token);
                if (entry is null)
                {
                    return Results.Unauthorized();
                }

                var subtitle = VideoHlsTranscodeService.FindSidecarSubtitle(entry.FullPath);
                if (subtitle is null || !File.Exists(subtitle.FullPath))
                {
                    return Results.NotFound(new { error = "subtitle_not_found" });
                }

                ctx.Response.Headers.CacheControl = "private, max-age=300";
                if (HttpMethods.IsHead(ctx.Request.Method))
                {
                    ctx.Response.ContentType = subtitle.ContentType;
                    ctx.Response.ContentLength = new FileInfo(subtitle.FullPath).Length;
                    return Results.StatusCode(StatusCodes.Status200OK);
                }

                return Results.File(subtitle.FullPath, contentType: subtitle.ContentType, enableRangeProcessing: true);
            });
    }

    private static bool TryParseSegmentIndex(string? segmentName, out int index)
    {
        index = -1;
        if (string.IsNullOrWhiteSpace(segmentName)) return false;
        if (!segmentName.StartsWith("seg_", StringComparison.OrdinalIgnoreCase) ||
            !segmentName.EndsWith(".ts", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var numSpan = segmentName.AsSpan(4, segmentName.Length - 7);
        if (numSpan.IsEmpty || numSpan.Length > 8) return false;
        return int.TryParse(numSpan, NumberStyles.None, CultureInfo.InvariantCulture, out index) && index >= 0;
    }

    public void Dispose()
    {
        _clipboard.PcClipboardChanged -= OnPcClipboardChanged;
        _clipboard.PcClipboardImageCaptured -= OnPcClipboardImageCaptured;
        _clipboard.Dispose();
        if (_ownsHlsTranscoder)
        {
            _hlsTranscoder.Dispose();
        }
    }
}
