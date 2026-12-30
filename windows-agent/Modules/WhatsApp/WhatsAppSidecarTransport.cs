using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace CoreDeck.Agent.Modules.WhatsApp;

/// <summary>
/// Supervises the pure-Go whatsmeow sidecar (`coredeck-wa-bridge.exe`) lazily on demand,
/// communicates over loopback `127.0.0.1:<port>` with a per-launch 256-bit bearer token,
/// auto-restarts with bounded backoff, and cleans up the child process on Dispose.
/// </summary>
public sealed class WhatsAppSidecarTransport : IWhatsAppTransport
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private readonly string _dataDir;
    private readonly string? _explicitBinaryPath;
    private readonly HttpClient _http;
    private readonly SemaphoreSlim _startGate = new(1, 1);
    private readonly CancellationTokenSource _disposeCts = new();

    private Process? _process;
    private int _port;
    private string _token = string.Empty;
    private Task? _wsLoopTask;
    private string? _lastError;
    private int _restartAttempts;
    private bool _disposed;

    public event Action<WaSidecarEvent>? EventReceived;

    public WhatsAppSidecarTransport(string? dataDir = null, string? explicitBinaryPath = null)
    {
        _dataDir = string.IsNullOrWhiteSpace(dataDir)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CoreDeck", "wa")
            : dataDir;
        _explicitBinaryPath = explicitBinaryPath;
        _http = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(30)
        };
    }

    public string DataDir => _dataDir;

    private string? ResolveSidecarBinaryPath()
    {
        if (!string.IsNullOrWhiteSpace(_explicitBinaryPath) && File.Exists(_explicitBinaryPath))
        {
            return _explicitBinaryPath;
        }

        var baseDir = AppContext.BaseDirectory;
        var candidates = new[]
        {
            Path.Combine(baseDir, "coredeck-wa-bridge.exe"),
            Path.Combine(baseDir, "wa-bridge", "coredeck-wa-bridge.exe"),
            Path.Combine(baseDir, "..", "..", "..", "..", "wa-bridge", "coredeck-wa-bridge.exe"),
            Path.Combine(Directory.GetCurrentDirectory(), "wa-bridge", "coredeck-wa-bridge.exe"),
            Path.Combine(Directory.GetCurrentDirectory(), "coredeck-wa-bridge.exe"),
        };

        foreach (var path in candidates)
        {
            try
            {
                var full = Path.GetFullPath(path);
                if (File.Exists(full)) return full;
            }
            catch { }
        }
        return null;
    }

    private static int PickFreeLoopbackPort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        return ((IPEndPoint)listener.LocalEndpoint).Port;
    }

    private static string GenerateToken()
    {
        var bytes = RandomNumberGenerator.GetBytes(32);
        return Convert.ToHexString(bytes).ToLowerInvariant();
    }

    private bool IsProcessRunning()
    {
        try
        {
            return _process is not null && !_process.HasExited;
        }
        catch
        {
            return false;
        }
    }

    public async Task<bool> EnsureStartedAsync(CancellationToken ct = default)
    {
        if (_disposed) return false;
        if (IsProcessRunning() && _port > 0) return true;

        await _startGate.WaitAsync(ct);
        try
        {
            if (_disposed) return false;
            if (IsProcessRunning() && _port > 0) return true;

            var exePath = ResolveSidecarBinaryPath();
            if (exePath is null)
            {
                _lastError = "coredeck-wa-bridge.exe not found. Build wa-bridge first.";
                return false;
            }

            Directory.CreateDirectory(_dataDir);
            _port = PickFreeLoopbackPort();
            _token = GenerateToken();

            var psi = new ProcessStartInfo
            {
                FileName = exePath,
                Arguments = $"--port {_port} --data-dir \"{_dataDir}\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                WorkingDirectory = Path.GetDirectoryName(exePath) ?? _dataDir
            };
            psi.Environment["COREDECK_WA_TOKEN"] = _token;

            var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
            proc.Exited += (_, _) =>
            {
                if (_disposed) return;
                _ = ScheduleAutoRestartAsync();
            };

            if (!proc.Start())
            {
                _lastError = "Failed to start coredeck-wa-bridge.exe";
                return false;
            }

            // Drain stdout/stderr asynchronously so buffers never block the Go process
            _ = DrainStreamAsync(proc.StandardOutput);
            _ = DrainStreamAsync(proc.StandardError);

            _process = proc;
            _lastError = null;

            // Wait up to 6s for loopback /health to come online
            var deadline = DateTimeOffset.UtcNow.AddSeconds(6);
            while (DateTimeOffset.UtcNow < deadline && !ct.IsCancellationRequested)
            {
                if (proc.HasExited)
                {
                    _lastError = $"Sidecar exited early with code {proc.ExitCode}";
                    return false;
                }
                try
                {
                    using var req = BuildRequest(HttpMethod.Get, "/health");
                    using var resp = await _http.SendAsync(req, ct);
                    if (resp.IsSuccessStatusCode)
                    {
                        _restartAttempts = 0;
                        StartEventWebSocketLoop();
                        return true;
                    }
                }
                catch { }
                await Task.Delay(120, ct);
            }

            _lastError = "Sidecar health probe timed out";
            return false;
        }
        finally
        {
            _startGate.Release();
        }
    }

    private async Task ScheduleAutoRestartAsync()
    {
        if (_disposed) return;
        var attempt = Interlocked.Increment(ref _restartAttempts);
        var delaySec = Math.Min(15, 1 << Math.Min(attempt - 1, 4));
        try
        {
            await Task.Delay(TimeSpan.FromSeconds(delaySec), _disposeCts.Token);
            if (!_disposed)
            {
                await EnsureStartedAsync(_disposeCts.Token);
            }
        }
        catch { }
    }

    private static async Task DrainStreamAsync(StreamReader reader)
    {
        try
        {
            while (await reader.ReadLineAsync() is not null) { }
        }
        catch { }
    }

    private void StartEventWebSocketLoop()
    {
        if (_wsLoopTask is not null && !_wsLoopTask.IsCompleted) return;
        _wsLoopTask = Task.Run(() => RunEventWebSocketLoopAsync(_disposeCts.Token));
    }

    private async Task RunEventWebSocketLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && !_disposed)
        {
            if (!IsProcessRunning() || _port <= 0 || string.IsNullOrEmpty(_token))
            {
                await Task.Delay(1000, ct);
                continue;
            }

            using var ws = new ClientWebSocket();
            try
            {
                var uri = new Uri($"ws://127.0.0.1:{_port}/ws?token={Uri.EscapeDataString(_token)}");
                await ws.ConnectAsync(uri, ct);

                var buffer = new byte[64 * 1024];
                using var ms = new MemoryStream();
                while (ws.State == WebSocketState.Open && !ct.IsCancellationRequested)
                {
                    ms.SetLength(0);
                    WebSocketReceiveResult result;
                    do
                    {
                        result = await ws.ReceiveAsync(buffer, ct);
                        if (result.MessageType == WebSocketMessageType.Close) break;
                        ms.Write(buffer, 0, result.Count);
                    } while (!result.EndOfMessage);

                    if (result.MessageType == WebSocketMessageType.Close) break;
                    if (result.MessageType != WebSocketMessageType.Text) continue;

                    var json = Encoding.UTF8.GetString(ms.ToArray());
                    try
                    {
                        using var doc = JsonDocument.Parse(json);
                        var root = doc.RootElement.Clone();
                        var type = root.TryGetProperty("type", out var tEl) && tEl.ValueKind == JsonValueKind.String
                            ? tEl.GetString() ?? "event"
                            : "event";
                        EventReceived?.Invoke(new WaSidecarEvent(type, root));
                    }
                    catch { }
                }
            }
            catch
            {
                if (!ct.IsCancellationRequested)
                {
                    try { await Task.Delay(1500, ct); } catch { break; }
                }
            }
        }
    }

    private HttpRequestMessage BuildRequest(HttpMethod method, string pathAndQuery, object? jsonBody = null)
    {
        var req = new HttpRequestMessage(method, $"http://127.0.0.1:{_port}{pathAndQuery}");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
        if (jsonBody is not null)
        {
            var raw = JsonSerializer.Serialize(jsonBody, JsonOpts);
            req.Content = new StringContent(raw, Encoding.UTF8, "application/json");
        }
        return req;
    }

    private async Task<(int StatusCode, string Body)> SendJsonRawAsync(
        HttpMethod method,
        string pathAndQuery,
        object? body,
        CancellationToken ct)
    {
        if (!await EnsureStartedAsync(ct))
        {
            return (503, JsonSerializer.Serialize(new { ok = false, error = _lastError ?? "sidecar_unavailable" }));
        }

        using var req = BuildRequest(method, pathAndQuery, body);
        using var resp = await _http.SendAsync(req, ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        return ((int)resp.StatusCode, text);
    }

    public async Task<WaStatusSnapshot> GetStatusAsync(CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct))
        {
            return new WaStatusSnapshot(false, false, false, null, null, null, null, null, _lastError);
        }
        var (code, body) = await SendJsonRawAsync(HttpMethod.Get, "/status", null, ct);
        if (code < 200 || code >= 300)
        {
            return new WaStatusSnapshot(IsProcessRunning(), false, false, null, null, null, null, null, body);
        }
        try
        {
            using var doc = JsonDocument.Parse(body);
            var r = doc.RootElement;
            return new WaStatusSnapshot(
                Running: true,
                Connected: r.TryGetProperty("connected", out var c) && c.GetBoolean(),
                Paired: r.TryGetProperty("paired", out var p) && p.GetBoolean(),
                Jid: r.TryGetProperty("jid", out var j) ? j.GetString() : null,
                Lid: r.TryGetProperty("lid", out var l) ? l.GetString() : null,
                Phone: r.TryGetProperty("phone", out var ph) ? ph.GetString() : null,
                PushName: r.TryGetProperty("pushName", out var pn) ? pn.GetString() : null,
                PendingQr: r.TryGetProperty("pendingQr", out var qr) ? qr.GetString() : null,
                LastError: r.TryGetProperty("lastError", out var le) ? le.GetString() : null);
        }
        catch (Exception ex)
        {
            return new WaStatusSnapshot(IsProcessRunning(), false, false, null, null, null, null, null, ex.Message);
        }
    }

    public async Task<WaPairQrResult> StartQrPairingAsync(CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, "/pair/qr", new { }, ct);
        return ParseOrFallback(body, code, root => new WaPairQrResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            Qr: root.TryGetProperty("qr", out var qr) ? qr.GetString() : null,
            Status: root.TryGetProperty("status", out var st) ? st.GetString() : null,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null),
            err => new WaPairQrResult(false, null, null, err));
    }

    public async Task<WaPairCodeResult> RequestPairingCodeAsync(string phoneNumber, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, "/pair/code", new { phone = phoneNumber }, ct);
        return ParseOrFallback(body, code, root => new WaPairCodeResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            Code: root.TryGetProperty("code", out var c) ? c.GetString() : null,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null),
            err => new WaPairCodeResult(false, null, err));
    }

    public async Task<(bool Ok, string? Error)> LogoutAsync(CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, "/logout", new { }, ct);
        return ParseOkError(code, body);
    }

    public async Task<WaSyncMetadataResult> SyncMetadataAsync(CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, "/api/wa/sync-metadata", new { }, ct);
        return ParseOrFallback(body, code, root => new WaSyncMetadataResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            UpdatedContacts: root.TryGetProperty("updatedContacts", out var uc) && uc.TryGetInt32(out var c) ? c : 0,
            UpdatedGroups: root.TryGetProperty("updatedGroups", out var ug) && ug.TryGetInt32(out var g) ? g : 0,
            UpdatedPinned: root.TryGetProperty("updatedPinned", out var up) && up.TryGetInt32(out var p) ? p : 0,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null),
            err => new WaSyncMetadataResult(false, 0, 0, 0, err));
    }

    public async Task<WaAvatarResult> GetAvatarAsync(string jid, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct))
        {
            return new WaAvatarResult(false, Array.Empty<byte>(), "image/jpeg", _lastError ?? "sidecar_unavailable", 503);
        }
        var q = $"/api/wa/avatar?jid={Uri.EscapeDataString(jid ?? string.Empty)}";
        using var req = BuildRequest(HttpMethod.Get, q);
        using var resp = await _http.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode)
        {
            return new WaAvatarResult(false, Array.Empty<byte>(), "image/jpeg", "avatar_not_found", (int)resp.StatusCode);
        }
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct);
        var ctHeader = resp.Content.Headers.ContentType?.MediaType ?? "image/jpeg";
        return new WaAvatarResult(bytes.Length > 0, bytes, ctHeader, bytes.Length > 0 ? null : "avatar_not_found", bytes.Length > 0 ? 200 : 404);
    }

    public async Task<WaStickersListResult> ListStickersAsync(CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Get, "/api/wa/stickers", null, ct);
        if (code < 200 || code >= 300)
        {
            return new WaStickersListResult(false, Array.Empty<WaStickerDto>(), Array.Empty<WaStickerDto>(), body);
        }
        try
        {
            using var doc = JsonDocument.Parse(body);
            var r = doc.RootElement;
            var recent = r.TryGetProperty("recent", out var rArr)
                ? JsonSerializer.Deserialize<List<WaStickerDto>>(rArr.GetRawText(), JsonOpts) ?? new List<WaStickerDto>()
                : new List<WaStickerDto>();
            var fav = r.TryGetProperty("favorite", out var fArr)
                ? JsonSerializer.Deserialize<List<WaStickerDto>>(fArr.GetRawText(), JsonOpts) ?? new List<WaStickerDto>()
                : new List<WaStickerDto>();
            return new WaStickersListResult(true, recent, fav, null);
        }
        catch (Exception ex)
        {
            return new WaStickersListResult(false, Array.Empty<WaStickerDto>(), Array.Empty<WaStickerDto>(), ex.Message);
        }
    }

    public async Task<WaMediaDownloadResult> GetStickerFileAsync(string stickerId, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct))
        {
            return new WaMediaDownloadResult(false, Array.Empty<byte>(), "image/webp", "", _lastError ?? "sidecar_unavailable");
        }
        var q = $"/api/wa/stickers/{Uri.EscapeDataString(stickerId)}/file";
        using var req = BuildRequest(HttpMethod.Get, q);
        using var resp = await _http.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode)
        {
            return new WaMediaDownloadResult(false, Array.Empty<byte>(), "image/webp", "", "sticker_not_found");
        }
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct);
        var ctHeader = resp.Content.Headers.ContentType?.MediaType ?? "image/webp";
        return new WaMediaDownloadResult(true, bytes, ctHeader, $"{stickerId}.webp", null);
    }

    public async Task<WaStickerFavoriteResult> SetStickerFavoriteAsync(string stickerId, bool favorite, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            "/api/wa/stickers/favorite",
            new { id = stickerId, favorite },
            ct);
        return ParseOrFallback(body, code, root =>
        {
            var ok = code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var o) || o.GetBoolean());
            WaStickerDto? stk = null;
            if (root.TryGetProperty("sticker", out var s) && s.ValueKind == JsonValueKind.Object)
            {
                stk = JsonSerializer.Deserialize<WaStickerDto>(s.GetRawText(), JsonOpts);
            }
            var err = root.TryGetProperty("error", out var e) ? e.GetString() : null;
            return new WaStickerFavoriteResult(ok, stk, err);
        }, err => new WaStickerFavoriteResult(false, null, err));
    }

    public async Task<WaSendResult> SendStickerAsync(
        string chatJid,
        string? stickerId,
        byte[]? data,
        string? mimeType,
        bool animated,
        string? replyToId = null,
        CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            $"/api/wa/chats/{Uri.EscapeDataString(chatJid)}/send-sticker",
            new
            {
                stickerId,
                dataBase64 = data is { Length: > 0 } ? Convert.ToBase64String(data) : null,
                mimeType = string.IsNullOrWhiteSpace(mimeType) ? "image/webp" : mimeType,
                animated,
                replyToId
            },
            ct);
        return ParseOrFallback(body, code, root => new WaSendResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            MessageId: root.TryGetProperty("messageId", out var id) ? id.GetString() : null,
            Timestamp: root.TryGetProperty("timestamp", out var ts) && ts.TryGetInt64(out var t) ? t : 0,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null,
            StatusCode: code),
            err => new WaSendResult(false, null, 0, err, code));
    }

    public async Task<WaImportExportResult> ImportExportAsync(
        string fileName,
        byte[] data,
        string? chatName = null,
        string? jid = null,
        CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            "/api/wa/import-export",
            new
            {
                fileName,
                dataBase64 = Convert.ToBase64String(data),
                chatName,
                jid
            },
            ct);
        return ParseOrFallback(body, code, root => new WaImportExportResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            ImportedCount: root.TryGetProperty("importedCount", out var ic) && ic.TryGetInt32(out var n) ? n : 0,
            SkippedDuplicates: root.TryGetProperty("skippedDuplicates", out var sd) && sd.TryGetInt32(out var s) ? s : 0,
            ChatJid: root.TryGetProperty("chatJid", out var cj) ? cj.GetString() ?? string.Empty : string.Empty,
            DisplayName: root.TryGetProperty("displayName", out var dn) ? dn.GetString() ?? string.Empty : string.Empty,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null,
            StatusCode: code),
            err => new WaImportExportResult(false, 0, 0, string.Empty, string.Empty, err, code));
    }

    public async Task<IReadOnlyList<WaChatDto>> ListChatsAsync(string filter = "all", int limit = 50, int offset = 0, CancellationToken ct = default)
    {
        var q = $"/chats?filter={Uri.EscapeDataString(filter)}&limit={limit}&offset={offset}";
        var (code, body) = await SendJsonRawAsync(HttpMethod.Get, q, null, ct);
        if (code < 200 || code >= 300) return Array.Empty<WaChatDto>();
        try
        {
            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.TryGetProperty("chats", out var arr))
            {
                return JsonSerializer.Deserialize<List<WaChatDto>>(arr.GetRawText(), JsonOpts) ?? new List<WaChatDto>();
            }
        }
        catch { }
        return Array.Empty<WaChatDto>();
    }

    public async Task<WaSearchResultDto> SearchAsync(string query, int limit = 30, CancellationToken ct = default)
    {
        var q = $"/search?q={Uri.EscapeDataString(query ?? string.Empty)}&limit={limit}";
        var (code, body) = await SendJsonRawAsync(HttpMethod.Get, q, null, ct);
        if (code < 200 || code >= 300)
        {
            return new WaSearchResultDto(query ?? string.Empty, Array.Empty<WaChatDto>(), Array.Empty<WaMessageDto>());
        }
        try
        {
            return JsonSerializer.Deserialize<WaSearchResultDto>(body, JsonOpts)
                ?? new WaSearchResultDto(query ?? string.Empty, Array.Empty<WaChatDto>(), Array.Empty<WaMessageDto>());
        }
        catch
        {
            return new WaSearchResultDto(query ?? string.Empty, Array.Empty<WaChatDto>(), Array.Empty<WaMessageDto>());
        }
    }

    public async Task<IReadOnlyList<WaMessageDto>> GetMessagesAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
    {
        var page = await GetMessagesWithPinnedAsync(chatJid, beforeTs, limit, ct);
        return page.Messages;
    }

    public async Task<WaMessagesPageDto> GetMessagesWithPinnedAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
    {
        var q = $"/api/wa/chats/{Uri.EscapeDataString(chatJid)}/messages?before={beforeTs}&limit={limit}";
        var (code, body) = await SendJsonRawAsync(HttpMethod.Get, q, null, ct);
        if (code < 200 || code >= 300) return new WaMessagesPageDto(Array.Empty<WaMessageDto>(), null);
        try
        {
            using var doc = JsonDocument.Parse(body);
            var messages = doc.RootElement.TryGetProperty("messages", out var arr)
                ? JsonSerializer.Deserialize<List<WaMessageDto>>(arr.GetRawText(), JsonOpts) ?? new List<WaMessageDto>()
                : new List<WaMessageDto>();
            WaPinnedMessageDto? pinned = null;
            if (doc.RootElement.TryGetProperty("pinnedMessage", out var pm) && pm.ValueKind == JsonValueKind.Object)
            {
                pinned = JsonSerializer.Deserialize<WaPinnedMessageDto>(pm.GetRawText(), JsonOpts);
            }
            return new WaMessagesPageDto(messages, pinned);
        }
        catch { }
        return new WaMessagesPageDto(Array.Empty<WaMessageDto>(), null);
    }

    public async Task<(bool Ok, string? Error)> RequestBackfillAsync(string chatJid, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/chats/{Uri.EscapeDataString(chatJid)}/backfill", new { }, ct);
        return ParseOkError(code, body);
    }

    public async Task<WaSendResult> SendTextAsync(string chatJid, string text, string? quotedId = null, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            $"/chats/{Uri.EscapeDataString(chatJid)}/send",
            new { text, quotedId },
            ct);
        return ParseOrFallback(body, code, root => new WaSendResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            MessageId: root.TryGetProperty("messageId", out var id) ? id.GetString() : null,
            Timestamp: root.TryGetProperty("timestamp", out var ts) && ts.TryGetInt64(out var t) ? t : 0,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null,
            StatusCode: code),
            err => new WaSendResult(false, null, 0, err, code));
    }

    public async Task<WaSendResult> SendMediaAsync(
        string chatJid,
        byte[] bytes,
        string mediaType,
        string mimeType,
        string fileName,
        string? caption = null,
        bool ptt = false,
        int durationSec = 0,
        string? quotedId = null,
        CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            $"/chats/{Uri.EscapeDataString(chatJid)}/send-media",
            new
            {
                dataBase64 = Convert.ToBase64String(bytes),
                mediaType,
                mimeType,
                fileName,
                caption,
                ptt,
                durationSec,
                quotedId
            },
            ct);
        return ParseOrFallback(body, code, root => new WaSendResult(
            Ok: code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var ok) || ok.GetBoolean()),
            MessageId: root.TryGetProperty("messageId", out var id) ? id.GetString() : null,
            Timestamp: root.TryGetProperty("timestamp", out var ts) && ts.TryGetInt64(out var t) ? t : 0,
            Error: root.TryGetProperty("error", out var err) ? err.GetString() : null,
            StatusCode: code),
            err => new WaSendResult(false, null, 0, err, code));
    }

    public async Task<(bool Ok, string? Error)> ReactAsync(string messageId, string chatJid, string emoji, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/messages/{Uri.EscapeDataString(messageId)}/react", new { chatJid, emoji }, ct);
        return ParseOkError(code, body);
    }

    public async Task<(bool Ok, string? Error, int StatusCode)> EditMessageAsync(string messageId, string chatJid, string newText, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/messages/{Uri.EscapeDataString(messageId)}/edit", new { chatJid, text = newText }, ct);
        var (ok, err) = ParseOkError(code, body);
        return (ok, err, code);
    }

    public async Task<(bool Ok, string? Error)> DeleteMessageAsync(string messageId, string chatJid, bool forEveryone, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/messages/{Uri.EscapeDataString(messageId)}/delete", new { chatJid, forEveryone }, ct);
        return ParseOkError(code, body);
    }

    public async Task<(bool Ok, int ForwardedCount, string? Error, int StatusCode)> ForwardMessageAsync(
        string messageId,
        string chatJid,
        IReadOnlyList<string> targetJids,
        CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            $"/messages/{Uri.EscapeDataString(messageId)}/forward",
            new { chatJid, targetJids },
            ct);
        return ParseOrFallback(body, code, root =>
        {
            var ok = code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var o) || o.GetBoolean());
            var count = root.TryGetProperty("forwardedCount", out var c) && c.TryGetInt32(out var n) ? n : 0;
            var err = root.TryGetProperty("error", out var e) ? e.GetString() : null;
            return (ok, count, err, code);
        }, err => (false, 0, err, code));
    }

    public async Task<(bool Ok, string? Error)> StarMessageAsync(string messageId, string chatJid, bool starred, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/messages/{Uri.EscapeDataString(messageId)}/star", new { chatJid, starred }, ct);
        return ParseOkError(code, body);
    }

    public async Task<(bool Ok, WaChatDto? Chat, string? Error)> PatchChatFlagsAsync(
        string chatJid,
        bool? pinned = null,
        bool? muted = null,
        bool? archived = null,
        bool? excludeFromNara = null,
        int? unreadCount = null,
        CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(
            HttpMethod.Post,
            $"/chats/{Uri.EscapeDataString(chatJid)}/flags",
            new { pinned, muted, archived, excludeFromNara, unreadCount },
            ct);
        return ParseOrFallback(body, code, root =>
        {
            var ok = code is >= 200 and < 300 && (!root.TryGetProperty("ok", out var o) || o.GetBoolean());
            WaChatDto? chat = null;
            if (root.TryGetProperty("chat", out var c) && c.ValueKind == JsonValueKind.Object)
            {
                chat = JsonSerializer.Deserialize<WaChatDto>(c.GetRawText(), JsonOpts);
            }
            var err = root.TryGetProperty("error", out var e) ? e.GetString() : null;
            return (ok, chat, err);
        }, err => (false, null, err));
    }

    public async Task<(bool Ok, string? Error)> MarkReadAsync(string chatJid, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/chats/{Uri.EscapeDataString(chatJid)}/read", new { }, ct);
        return ParseOkError(code, body);
    }

    public async Task<(bool Ok, string? Error)> SendTypingAsync(string chatJid, bool typing, CancellationToken ct = default)
    {
        var (code, body) = await SendJsonRawAsync(HttpMethod.Post, $"/chats/{Uri.EscapeDataString(chatJid)}/typing", new { typing }, ct);
        return ParseOkError(code, body);
    }

    public async Task<WaMediaDownloadResult> DownloadMediaAsync(string messageId, string? chatJid = null, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct))
        {
            return new WaMediaDownloadResult(false, Array.Empty<byte>(), "application/octet-stream", "", _lastError ?? "sidecar_unavailable");
        }
        var q = $"/messages/{Uri.EscapeDataString(messageId)}/media";
        if (!string.IsNullOrWhiteSpace(chatJid))
        {
            q += $"?chatJid={Uri.EscapeDataString(chatJid)}";
        }
        using var req = BuildRequest(HttpMethod.Get, q);
        using var resp = await _http.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var err = await resp.Content.ReadAsStringAsync(ct);
            return new WaMediaDownloadResult(false, Array.Empty<byte>(), "application/octet-stream", "", err);
        }
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct);
        var ctHeader = resp.Content.Headers.ContentType?.MediaType ?? "application/octet-stream";
        var fileName = resp.Content.Headers.ContentDisposition?.FileNameStar
            ?? resp.Content.Headers.ContentDisposition?.FileName?.Trim('"')
            ?? $"{messageId}.bin";
        return new WaMediaDownloadResult(true, bytes, ctHeader, fileName, null);
    }

    private static (bool Ok, string? Error) ParseOkError(int statusCode, string body)
    {
        var ok = statusCode is >= 200 and < 300;
        if (string.IsNullOrWhiteSpace(body)) return (ok, ok ? null : $"http_{statusCode}");
        try
        {
            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.TryGetProperty("ok", out var okEl))
            {
                ok = ok && okEl.GetBoolean();
            }
            var err = doc.RootElement.TryGetProperty("error", out var errEl) ? errEl.GetString() : null;
            return (ok, err);
        }
        catch
        {
            return (ok, ok ? null : body);
        }
    }

    private static T ParseOrFallback<T>(string body, int statusCode, Func<JsonElement, T> parser, Func<string, T> fallback)
    {
        if (string.IsNullOrWhiteSpace(body))
        {
            return fallback($"http_{statusCode}");
        }
        try
        {
            using var doc = JsonDocument.Parse(body);
            return parser(doc.RootElement);
        }
        catch
        {
            return fallback(body);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try { _disposeCts.Cancel(); } catch { }
        try
        {
            if (_process is not null && !_process.HasExited)
            {
                _process.Kill(entireProcessTree: true);
            }
        }
        catch { }
        try { _process?.Dispose(); } catch { }
        try { _http.Dispose(); } catch { }
        try { _disposeCts.Dispose(); } catch { }
        try { _startGate.Dispose(); } catch { }
    }
}
