using System.Collections.Concurrent;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Security;

namespace CoreDeck.Agent.Modules.Apps;

/// <summary>
/// Localhost-only (127.0.0.1) authenticated WebSocket bridge for the CoreDeck Manifest V3 Browser Extension.
/// Controls Helium/Chrome tabs, DOM clicks/scrolls (0 Vision quota!), page text summarization,
/// and WhatsApp Web read/reply (explicitly requiring user confirmation before send).
/// </summary>
public sealed class BrowserBridgeService
{
    public const string ExtensionTokenSecretKey = "apps.browser_extension_token";

    private readonly DpapiSecretStore _secretStore;
    private readonly object _wsGate = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<JsonElement>> _pendingRpcs = new();
    private WebSocket? _activeSocket;
    private string _browserName = "Helium / Browser";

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
        tokenHint = DpapiSecretStore.MaskApiKeyHint(EnsureAuthToken())
    };

    public async Task HandleExtensionWebSocketAsync(WebSocket socket, string? browserHeader, CancellationToken ct)
    {
        WebSocket? previous;
        lock (_wsGate)
        {
            previous = _activeSocket;
            _activeSocket = socket;
            if (!string.IsNullOrWhiteSpace(browserHeader)) _browserName = browserHeader.Trim();
        }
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
                        if (string.Equals(msgType, "hello", StringComparison.OrdinalIgnoreCase) &&
                            root.TryGetProperty("browser", out var bEl) && bEl.ValueKind == JsonValueKind.String)
                        {
                            _browserName = bEl.GetString() ?? _browserName;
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

                    if (root.TryGetProperty("reqId", out var idEl) && idEl.ValueKind == JsonValueKind.String)
                    {
                        var reqId = idEl.GetString()!;
                        if (_pendingRpcs.TryRemove(reqId, out var tcs))
                        {
                            tcs.TrySetResult(root);
                        }
                    }
                }
                catch { }
            }
        }
        catch { }
        finally
        {
            lock (_wsGate)
            {
                if (_activeSocket == socket) _activeSocket = null;
            }
            foreach (var kv in _pendingRpcs)
            {
                if (_pendingRpcs.TryRemove(kv.Key, out var tcs))
                {
                    tcs.TrySetCanceled();
                }
            }
        }
    }

    public async Task<(bool Ok, JsonElement? Data, string? Error)> SendCommandAsync(
        string command,
        object? payload = null,
        int timeoutMs = 9500,
        CancellationToken ct = default)
    {
        WebSocket? ws;
        lock (_wsGate) ws = _activeSocket;
        if (ws is null || ws.State != WebSocketState.Open)
        {
            return (false, null, "CoreDeck Browser Extension belum terhubung. Pasang extension di Helium/Chrome dan masukkan token.");
        }

        var reqId = Guid.NewGuid().ToString("N")[..12];
        var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingRpcs[reqId] = tcs;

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
                await ws.SendAsync(Encoding.UTF8.GetBytes(wire), WebSocketMessageType.Text, true, ct);
            }
            finally
            {
                _sendLock.Release();
            }

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(timeoutMs);
            var response = await tcs.Task.WaitAsync(timeoutCts.Token);
            bool ok = !response.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
            string? err = response.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
                ? errEl.GetString()
                : null;
            return (ok, response, err);
        }
        catch (OperationCanceledException)
        {
            _pendingRpcs.TryRemove(reqId, out _);
            return (false, null, "Browser Extension timeout merespons perintah.");
        }
        catch (Exception ex)
        {
            _pendingRpcs.TryRemove(reqId, out _);
            return (false, null, ex.Message);
        }
    }
}
