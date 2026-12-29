using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Diagnostics;
using CoreDeck.Agent.Core.Security;

namespace CoreDeck.Agent.Modules.Apps;

/// <summary>
/// Localhost-only (127.0.0.1) authenticated WebSocket bridge for the CoreDeck Manifest V3 Browser Extension.
/// Controls Helium/Chrome tabs, universal DOM actions (0 Vision quota!), page text extraction,
/// WhatsApp Web read/reply (requiring user confirmation), and instant extension reload with automatic 1x reconnect retry.
/// </summary>
public sealed class BrowserBridgeService
{
    public const string ExtensionTokenSecretKey = "apps.browser_extension_token";
    public const int DefaultReconnectRetryWaitMs = 1500;

    private readonly DpapiSecretStore _secretStore;
    private readonly object _wsGate = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<JsonElement>> _pendingRpcs = new();
    private WebSocket? _activeSocket;
    private TaskCompletionSource<bool> _connectWaiter = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private bool _hasEverConnected;
    private string _browserName = "Helium / Browser";
    private string _extensionVersion = "0.19.0";

    /// <summary>
    /// Configurable reconnect wait budget (ms) before retrying a command once on a stale/closed socket.
    /// </summary>
    public int ReconnectRetryWaitMs { get; set; } = DefaultReconnectRetryWaitMs;

    public BrowserBridgeService(DpapiSecretStore secretStore)
    {
        _secretStore = secretStore;
        EnsureAuthToken();
    }

    public string EnsureAuthToken()
    {
        var existing = _secretStore.GetSecret(ExtensionTokenSecretKey);
        if (!string.IsNullOrWhiteSpace(existing) && existing.Length >= 32)
        {
            return existing;
        }
        var fresh = Convert.ToHexString(RandomNumberGenerator.GetBytes(24)).ToLowerInvariant();
        _secretStore.SetSecret(ExtensionTokenSecretKey, fresh);
        return fresh;
    }

    public bool ValidateExtensionToken(string? candidate)
    {
        if (string.IsNullOrWhiteSpace(candidate)) return false;
        var expected = EnsureAuthToken();
        var a = Encoding.UTF8.GetBytes(candidate.Trim());
        var b = Encoding.UTF8.GetBytes(expected);
        return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b);
    }

    public bool IsConnected
    {
        get
        {
            lock (_wsGate) return _activeSocket is { State: WebSocketState.Open };
        }
    }

    public object GetStatus() => new
    {
        connected = IsConnected,
        browserName = _browserName,
        extensionVersion = _extensionVersion,
        tokenHint = DpapiSecretStore.MaskApiKeyHint(EnsureAuthToken())
    };

    public async Task HandleExtensionWebSocketAsync(WebSocket socket, string? browserHeader, CancellationToken ct)
    {
        WebSocket? previous;
        TaskCompletionSource<bool> waiterToSignal;
        lock (_wsGate)
        {
            previous = _activeSocket;
            _activeSocket = socket;
            _hasEverConnected = true;
            if (!string.IsNullOrWhiteSpace(browserHeader)) _browserName = browserHeader.Trim();
            waiterToSignal = _connectWaiter;
            if (waiterToSignal.Task.IsCompleted)
            {
                _connectWaiter = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                waiterToSignal = _connectWaiter;
            }
        }
        waiterToSignal.TrySetResult(true);

        if (previous is not null && previous != socket)
        {
            try { await previous.CloseAsync(WebSocketCloseStatus.NormalClosure, "replaced", CancellationToken.None); } catch { }
        }

        var buf = new byte[32 * 1024];
        using var ms = new MemoryStream();
        try
        {
            while (socket.State == WebSocketState.Open && !ct.IsCancellationRequested)
            {
                ms.SetLength(0);
                WebSocketReceiveResult res;
                do
                {
                    res = await socket.ReceiveAsync(buf, ct);
                    if (res.MessageType == WebSocketMessageType.Close) break;
                    ms.Write(buf, 0, res.Count);
                    if (ms.Length > 2 * 1024 * 1024) break;
                }
                while (!res.EndOfMessage);

                if (res.MessageType == WebSocketMessageType.Close) break;
                if (res.MessageType != WebSocketMessageType.Text || ms.Length == 0) continue;

                try
                {
                    using var doc = JsonDocument.Parse(ms.GetBuffer().AsMemory(0, (int)ms.Length));
                    var root = doc.RootElement.Clone();
                    if (root.TryGetProperty("type", out var tEl) && tEl.ValueKind == JsonValueKind.String)
                    {
                        var msgType = tEl.GetString();
                        if (string.Equals(msgType, "hello", StringComparison.OrdinalIgnoreCase))
                        {
                            if (root.TryGetProperty("browser", out var bEl) && bEl.ValueKind == JsonValueKind.String)
                            {
                                _browserName = bEl.GetString() ?? _browserName;
                            }
                            if (root.TryGetProperty("version", out var vEl) && vEl.ValueKind == JsonValueKind.String)
                            {
                                _extensionVersion = vEl.GetString() ?? _extensionVersion;
                            }
                            continue;
                        }

                        if (string.Equals(msgType, "ext_log", StringComparison.OrdinalIgnoreCase))
                        {
                            CoreDeckDiagnosticsLogger.AppendExtensionLog(root);
                            continue;
                        }

                        if (string.Equals(msgType, "ping", StringComparison.OrdinalIgnoreCase))
                        {
                            var pongWire = JsonSerializer.Serialize(new
                            {
                                type = "pong",
                                ts = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
                            });
                            await _sendLock.WaitAsync(ct);
                            try
                            {
                                if (socket.State == WebSocketState.Open)
                                {
                                    await socket.SendAsync(Encoding.UTF8.GetBytes(pongWire), WebSocketMessageType.Text, true, ct);
                                }
                            }
                            finally
                            {
                                _sendLock.Release();
                            }
                            continue;
                        }
                    }

                    string? reqId = null;
                    if (root.TryGetProperty("reqId", out var idEl) && idEl.ValueKind == JsonValueKind.String)
                    {
                        reqId = idEl.GetString();
                    }
                    else if (root.TryGetProperty("id", out var legacyIdEl) && legacyIdEl.ValueKind == JsonValueKind.String)
                    {
                        reqId = legacyIdEl.GetString();
                    }

                    if (!string.IsNullOrWhiteSpace(reqId) && _pendingRpcs.TryRemove(reqId, out var tcs))
                    {
                        tcs.TrySetResult(root);
                    }
                }
                catch { }
            }
        }
        catch { }
        finally
        {
            bool wasActive = false;
            lock (_wsGate)
            {
                if (_activeSocket == socket)
                {
                    _activeSocket = null;
                    wasActive = true;
                    _connectWaiter = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                }
            }
            if (wasActive)
            {
                foreach (var kv in _pendingRpcs)
                {
                    if (_pendingRpcs.TryRemove(kv.Key, out var tcs))
                    {
                        tcs.TrySetException(new WebSocketException("Browser Extension WebSocket terputus."));
                    }
                }
            }
        }
    }

    public async Task<(bool Ok, string Message, string? Error)> ReloadExtensionAsync(CancellationToken ct = default)
    {
        var (ok, data, err) = await SendCommandAsync("reload_extension", null, timeoutMs: 4000, ct: ct);
        if (!ok)
        {
            return (false, err ?? "Gagal reload extension browser nih.", err ?? "Gagal reload extension browser nih.");
        }
        var msg = data.HasValue && data.Value.TryGetProperty("message", out var mEl) && mEl.ValueKind == JsonValueKind.String
            ? mEl.GetString() ?? "Extension reloading..."
            : "Extension reloading...";
        return (true, msg, null);
    }

    public async Task<(bool Ok, JsonElement? Data, string? Error)> SendCommandAsync(
        string command,
        object? payload = null,
        int timeoutMs = 9500,
        CancellationToken ct = default)
    {
        var first = await TrySendOnceAsync(command, payload, timeoutMs, ct);
        if (first.Ok || !first.ShouldRetry || ct.IsCancellationRequested)
        {
            return (first.Ok, first.Data, first.Error);
        }

        // Wait briefly (up to ReconnectRetryWaitMs, default 1.5s) for the extension WS to reconnect, then retry once.
        var reconnected = await WaitForOpenSocketAsync(first.FailedSocket, ReconnectRetryWaitMs, ct);
        if (!reconnected)
        {
            return (false, null, first.Error);
        }

        var second = await TrySendOnceAsync(command, payload, timeoutMs, ct);
        return (second.Ok, second.Data, second.Error);
    }

    private async Task<bool> WaitForOpenSocketAsync(WebSocket? failedSocket, int maxWaitMs, CancellationToken ct)
    {
        if (maxWaitMs <= 0) return IsConnected;

        Task<bool> waitTask;
        lock (_wsGate)
        {
            if (_activeSocket is { State: WebSocketState.Open } current && current != failedSocket)
            {
                return true;
            }
            if (!_hasEverConnected && failedSocket is null)
            {
                // Still wait briefly in case agent just started and extension is reconnecting right now.
            }
            if (_connectWaiter.Task.IsCompleted)
            {
                _connectWaiter = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            waitTask = _connectWaiter.Task;
        }

        try
        {
            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            waitCts.CancelAfter(maxWaitMs);
            await waitTask.WaitAsync(waitCts.Token);
            lock (_wsGate)
            {
                return _activeSocket is { State: WebSocketState.Open };
            }
        }
        catch
        {
            lock (_wsGate)
            {
                return _activeSocket is { State: WebSocketState.Open } current && current != failedSocket;
            }
        }
    }

    private async Task<(bool Ok, JsonElement? Data, string? Error, bool ShouldRetry, WebSocket? FailedSocket)> TrySendOnceAsync(
        string command,
        object? payload,
        int timeoutMs,
        CancellationToken ct)
    {
        WebSocket? ws;
        bool hadPriorConnection;
        lock (_wsGate)
        {
            ws = _activeSocket;
            hadPriorConnection = _hasEverConnected;
        }

        if (ws is null || ws.State != WebSocketState.Open)
        {
            // Only wait/retry if we expect a live reconnect (or if retry wait is configured)
            var shouldRetry = hadPriorConnection || ReconnectRetryWaitMs > 0;
            return (false, null, "Extension CoreDeck belum nyambung nih. Pastiin extension-nya aktif di Helium/Chrome ya.", shouldRetry, ws);
        }

        // Enforce 2.8-3s fast timeout cap on interactive media/click commands so Nara never stalls
        var isFastMediaCmd = IsFastMediaCommand(command);
        var effectiveTimeoutMs = isFastMediaCmd ? Math.Clamp(timeoutMs, 500, 3000) : Math.Clamp(timeoutMs, 500, 15000);

        var reqId = Guid.NewGuid().ToString("N")[..12];
        var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingRpcs[reqId] = tcs;
        var cmdSw = Stopwatch.StartNew();

        var wire = JsonSerializer.Serialize(new
        {
            reqId,
            command,
            payload
        });

        try
        {
            await _sendLock.WaitAsync(ct);
            try
            {
                if (ws.State != WebSocketState.Open)
                {
                    _pendingRpcs.TryRemove(reqId, out _);
                    return (false, null, "Koneksi extension browser kepotong pas ngirim perintah.", true, ws);
                }
                await ws.SendAsync(Encoding.UTF8.GetBytes(wire), WebSocketMessageType.Text, true, ct);
            }
            finally
            {
                _sendLock.Release();
            }

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(effectiveTimeoutMs);
            var response = await tcs.Task.WaitAsync(timeoutCts.Token);
            bool ok = !response.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
            string? err = response.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
                ? errEl.GetString()
                : null;
            return (ok, response, err, false, null);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            _pendingRpcs.TryRemove(reqId, out _);
            CoreDeckDiagnosticsLogger.AppendLine(
                "extension.log",
                $"AGENT_EXT_TIMEOUT reqId={reqId} cmd={command} ms={cmdSw.ElapsedMilliseconds} timeoutMs={effectiveTimeoutMs}");
            // Fast media/click commands fail fast (2.5-3s) so Nara can immediately auto-fallback
            // to Vision SCAN_CACHE / center click / Space / F key in the same turn without stacking retries.
            var allowRetry = !isFastMediaCmd
                             && !string.Equals(command, "reload_extension", StringComparison.OrdinalIgnoreCase)
                             && !string.Equals(command, "whatsapp_send", StringComparison.OrdinalIgnoreCase);
            return (false, null, "Extension browser kelamaan bales nih (timeout).", allowRetry, ws);
        }
        catch (OperationCanceledException)
        {
            _pendingRpcs.TryRemove(reqId, out _);
            return (false, null, "Perintah ke browser dibatalin.", false, ws);
        }
        catch (Exception ex)
        {
            _pendingRpcs.TryRemove(reqId, out _);
            var allowRetry = !string.Equals(command, "whatsapp_send", StringComparison.OrdinalIgnoreCase);
            return (false, null, ex.Message, allowRetry, ws);
        }
    }

    public static bool IsFastMediaCommand(string? command)
    {
        return string.Equals(command, "player_control", StringComparison.OrdinalIgnoreCase)
               || string.Equals(command, "skip_ad", StringComparison.OrdinalIgnoreCase)
               || string.Equals(command, "click_element", StringComparison.OrdinalIgnoreCase);
    }

    public static int ResolveEffectiveTimeoutMs(string? command, int requestedTimeoutMs)
    {
        return IsFastMediaCommand(command)
            ? Math.Clamp(requestedTimeoutMs, 500, 3000)
            : Math.Clamp(requestedTimeoutMs, 500, 15000);
    }
}
