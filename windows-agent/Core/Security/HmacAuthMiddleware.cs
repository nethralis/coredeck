using System.Net;
using System.Security.Cryptography;
using System.Text.Json;

namespace CoreDeck.Agent.Core.Security;

public sealed class HmacAuthMiddleware
{
    public const string ClientIdItemKey = "CoreDeck.ClientId";
    private const long DefaultMaxBodyBytes = 2 * 1024 * 1024; // 2 MB for JSON control payloads
    private const long FileUploadMaxBodyBytes = 50 * 1024 * 1024; // 50 MB for ClipDrop file upload

    private readonly RequestDelegate _next;
    private readonly HmacAuthVerifier _verifier;

    public HmacAuthMiddleware(RequestDelegate next, HmacAuthVerifier verifier)
    {
        _next = next;
        _verifier = verifier;
    }

    public async Task InvokeAsync(HttpContext context)
    {
        var path = context.Request.Path.Value ?? "/";
        var method = context.Request.Method;

        // Only minimal public endpoints (and loopback-only OBS bridge routes with ephemeral tokens) bypass HMAC.
        if (IsPublicEndpoint(context, method, path))
        {
            await _next(context);
            return;
        }

        var pathAndQuery = context.Request.QueryString.HasValue
            ? path + context.Request.QueryString.Value
            : path;

        var maxAllowedBytes = IsFileUploadEndpoint(method, path)
            ? FileUploadMaxBodyBytes
            : DefaultMaxBodyBytes;

        string bodySha256Hex = HmacAuthVerifier.EmptyBodySha256Hex;
        if (!context.WebSockets.IsWebSocketRequest &&
            !HttpMethods.IsGet(method) &&
            !HttpMethods.IsHead(method) &&
            !HttpMethods.IsDelete(method))
        {
            if (context.Request.ContentLength is > 0 && context.Request.ContentLength > maxAllowedBytes)
            {
                context.Response.StatusCode = StatusCodes.Status413PayloadTooLarge;
                await context.Response.WriteAsJsonAsync(new { error = "payload_too_large" });
                return;
            }

            // EnableBuffering spills large uploads (> 64 KB) cleanly to disk instead of holding 50 MB in RAM.
            context.Request.EnableBuffering(bufferThreshold: 64 * 1024, bufferLimit: maxAllowedBytes);

            using var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var buffer = new byte[64 * 1024];
            long totalRead = 0;
            int read;
            while ((read = await context.Request.Body.ReadAsync(buffer, context.RequestAborted)) > 0)
            {
                totalRead += read;
                if (totalRead > maxAllowedBytes)
                {
                    context.Response.StatusCode = StatusCodes.Status413PayloadTooLarge;
                    await context.Response.WriteAsJsonAsync(new { error = "payload_too_large" });
                    return;
                }
                hasher.AppendData(buffer, 0, read);
            }

            context.Request.Body.Position = 0;
            bodySha256Hex = totalRead == 0
                ? HmacAuthVerifier.EmptyBodySha256Hex
                : Convert.ToHexString(hasher.GetHashAndReset()).ToLowerInvariant();
        }

        var result = _verifier.Verify(
            context.Request.Headers[HmacAuthVerifier.ClientHeader].FirstOrDefault(),
            context.Request.Headers[HmacAuthVerifier.TimestampHeader].FirstOrDefault(),
            context.Request.Headers[HmacAuthVerifier.NonceHeader].FirstOrDefault(),
            context.Request.Headers[HmacAuthVerifier.SignatureHeader].FirstOrDefault(),
            method,
            pathAndQuery,
            bodySha256Hex);

        if (!result.IsValid || result.ClientId is null)
        {
            context.Response.StatusCode = StatusCodes.Status401Unauthorized;
            context.Response.ContentType = "application/json";
            await context.Response.WriteAsync(JsonSerializer.Serialize(new
            {
                error = "unauthorized",
                reason = result.ErrorReason ?? "invalid_auth"
            }));
            return;
        }

        context.Items[ClientIdItemKey] = result.ClientId;
        await _next(context);
    }

    private static bool IsPublicEndpoint(HttpContext context, string method, string path)
    {
        if (HttpMethods.IsGet(method) && path.Equals("/api/v1/health", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (HttpMethods.IsPost(method) && path.Equals("/api/v1/pair/claim", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        // OBS Browser/Media Source bridge & CoreDeck Browser Extension WS:
        // strictly 127.0.0.1 loopback AND validated via per-session / DPAPI token in their routers.
        if ((HttpMethods.IsGet(method) &&
             (path.Equals("/local/v1/webcam/mjpeg", StringComparison.OrdinalIgnoreCase) ||
              path.Equals("/local/v1/webcam/view", StringComparison.OrdinalIgnoreCase))) ||
            path.Equals("/ws/browser-ext", StringComparison.OrdinalIgnoreCase))
        {
            var ip = context.Connection.RemoteIpAddress;
            return ip is not null && IPAddress.IsLoopback(ip);
        }

        // Ephemeral 256-bit single-file stream/HLS/subtitle token (minted via authenticated browse/stream-token)
        // allows Android Media3 ExoPlayer to stream progressive MP4, VOD HLS playlists/segments, and sidecar subtitles securely.
        if ((HttpMethods.IsGet(method) || HttpMethods.IsHead(method)) &&
            (path.StartsWith("/api/v1/files/stream/", StringComparison.OrdinalIgnoreCase) ||
             path.StartsWith("/api/v1/files/hls/", StringComparison.OrdinalIgnoreCase) ||
             path.StartsWith("/api/v1/files/subtitle/", StringComparison.OrdinalIgnoreCase)))
        {
            return true;
        }

        return false;
    }

    private static bool IsFileUploadEndpoint(string method, string path)
    {
        return HttpMethods.IsPost(method) &&
               path.Equals("/api/v1/clipdrop/files/upload", StringComparison.OrdinalIgnoreCase);
    }
}
