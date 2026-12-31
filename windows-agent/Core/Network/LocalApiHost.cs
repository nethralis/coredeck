using System.Collections.Concurrent;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using CoreDeck.Agent.Core.Diagnostics;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Guard;
using CoreDeck.Agent.Modules.Media;
using CoreDeck.Agent.Modules.Monitor;
using CoreDeck.Agent.Modules.WhatsApp;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Transport.Sockets;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace CoreDeck.Agent.Core.Network;

public sealed record PairClaimRequest(string? PairCode, string? DeviceName, string? Platform);

public sealed class LocalApiHost : IAsyncDisposable
{
    public const int DefaultPort = 51820;
    public const string AgentVersion = "0.23.1";
    public const int MaxControlMessageBytes = 64 * 1024;

    private readonly DpapiSecretStore _secretStore;
    private readonly PairingService _pairingService;
    private readonly HmacAuthVerifier _hmacVerifier;
    private readonly AppDbStore _dbStore;
    private readonly DeckModuleRouter? _deckRouter;
    private readonly ClipDropModuleRouter? _clipDropRouter;
    private readonly MonitorModuleRouter? _monitorRouter;
    private readonly GuardModuleRouter? _guardRouter;
    private readonly MediaModuleRouter? _mediaRouter;
    private readonly AppsModuleRouter? _appsRouter;
    private readonly WhatsAppModuleRouter? _whatsAppRouter;
    private readonly int _port;
    private readonly ConcurrentDictionary<string, WsClientConnection> _wsClients = new();
    private WebApplication? _app;

    public int Port => _port;
    public int ConnectedWebSocketCount => _wsClients.Count;

    public event Action<string, JsonElement>? ControlMessageReceived;
    public event Action<string>? ClientDisconnected;

    public LocalApiHost(
        DpapiSecretStore secretStore,
        PairingService pairingService,
        HmacAuthVerifier hmacVerifier,
        AppDbStore dbStore,
        int port = DefaultPort,
        DeckModuleRouter? deckRouter = null,
        ClipDropModuleRouter? clipDropRouter = null,
        MonitorModuleRouter? monitorRouter = null,
        GuardModuleRouter? guardRouter = null,
        MediaModuleRouter? mediaRouter = null,
        AppsModuleRouter? appsRouter = null,
        WhatsAppModuleRouter? whatsAppRouter = null)
    {
        _secretStore = secretStore;
        _pairingService = pairingService;
        _hmacVerifier = hmacVerifier;
        _dbStore = dbStore;
        _port = port;
        _deckRouter = deckRouter;
        _clipDropRouter = clipDropRouter;
        _monitorRouter = monitorRouter;
        _guardRouter = guardRouter;
        _mediaRouter = mediaRouter;
        _appsRouter = appsRouter;
        _whatsAppRouter = whatsAppRouter;

        if (_deckRouter is not null)
        {
            ControlMessageReceived += _deckRouter.HandleWebSocketMessage;
            _deckRouter.AttachApiHost(this);
        }
        _clipDropRouter?.AttachApiHost(this);
        _monitorRouter?.AttachApiHost(this);
        _guardRouter?.AttachApiHost(this);
        _appsRouter?.AttachApiHost(this);
        _whatsAppRouter?.AttachApiHost(this);
    }

    public async Task StartAsync(CancellationToken cancellationToken = default)
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.Logging.SetMinimumLevel(LogLevel.Warning);

        builder.Services.Configure<SocketTransportOptions>(options =>
        {
            options.NoDelay = true;
        });

        builder.WebHost.UseKestrel(options =>
        {
            options.ListenAnyIP(_port);
            options.Limits.MaxRequestBodySize = FileTransferService.MaxTransferFileBytes;
            options.Limits.MinResponseDataRate = null;
        });

        var app = builder.Build();
        app.UseWebSockets(new WebSocketOptions
        {
            KeepAliveInterval = TimeSpan.FromSeconds(25)
        });

        // Strict HMAC middleware — no AllowAnyOrigin() CORS!
        app.UseMiddleware<HmacAuthMiddleware>(_hmacVerifier);

        MapRoutes(app);

        _app = app;
        await app.StartAsync(cancellationToken);
    }

    private void MapRoutes(WebApplication app)
    {
        // Public minimal discovery probe (no secrets, no paired client info)
        app.MapGet("/api/v1/health", () => Results.Ok(new
        {
            ok = true,
            app = "CoreDeck",
            version = AgentVersion,
            protocol = 1,
            host = Environment.MachineName,
            port = _port
        }));

        // Public one-time expiring QR pairing claim
        app.MapPost("/api/v1/pair/claim", (PairClaimRequest req) =>
        {
            var result = _pairingService.Claim(req.PairCode, req.DeviceName, req.Platform);
            if (!result.Success || result.ClientId is null || result.ClientSecretBase64 is null)
            {
                return Results.Json(
                    new { error = "pair_failed", reason = result.ErrorCode ?? "invalid_code" },
                    statusCode: StatusCodes.Status401Unauthorized);
            }

            return Results.Ok(new
            {
                clientId = result.ClientId,
                clientSecret = result.ClientSecretBase64,
                host = Environment.MachineName,
                port = _port,
                ips = NetworkInterfaceHelper.GetActiveIpv4Addresses()
            });
        });

        // Protected auth check
        app.MapGet("/api/v1/auth/verify", (HttpContext ctx) =>
        {
            var clientId = ctx.Items[HmacAuthMiddleware.ClientIdItemKey]?.ToString() ?? string.Empty;
            var info = _secretStore.GetClientInfo(clientId);
            return Results.Ok(new
            {
                ok = true,
                clientId,
                deviceName = info?.DeviceName ?? "Unknown",
                host = Environment.MachineName,
                ips = NetworkInterfaceHelper.GetActiveIpv4Addresses(),
                tailscaleIp = NetworkInterfaceHelper.GetTailscaleIpv4Address(),
                serverTime = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            });
        });

        // Protected paired clients list (strictly PairedClientPublicInfo — NEVER exposes secrets)
        app.MapGet("/api/v1/clients", () =>
        {
            return Results.Ok(new
            {
                clients = _secretStore.ListClients()
            });
        });

        // Protected client revocation (also closes active WebSocket immediately)
        app.MapDelete("/api/v1/clients/{clientId}", async (string clientId) =>
        {
            var removed = _secretStore.RevokeClient(clientId);
            if (!removed)
            {
                return Results.NotFound(new { error = "client_not_found" });
            }

            await DisconnectClientSocketsAsync(clientId);
            return Results.Ok(new { ok = true, revokedClientId = clientId });
        });

        // Unified debug logging: Android client latency batch + redacted ZIP export (last 200 lines/file)
        app.MapPost("/api/v1/debug/client-latency", async (HttpContext ctx) =>
        {
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body, cancellationToken: ctx.RequestAborted);
                var count = CoreDeckDiagnosticsLogger.AppendClientLatencyBatch(doc.RootElement);
                return Results.Ok(new { ok = true, written = count });
            }
            catch
            {
                return Results.BadRequest(new { ok = false, error = "invalid_payload" });
            }
        });

        app.MapGet("/api/v1/debug/logs/export", () =>
        {
            var zipBytes = CoreDeckDiagnosticsLogger.BuildExportZipBytes(AgentVersion, maxLinesPerFile: 200);
            var fileName = $"coredeck-debug-v{AgentVersion}-{DateTime.UtcNow:yyyyMMdd-HHmmss}.zip";
            return Results.File(zipBytes, "application/zip", fileName);
        });

        // Protected bidirectional control WebSocket
        app.Map("/ws/control", HandleControlWebSocketAsync);

        // Phase 1B Deck endpoints
        _deckRouter?.MapEndpoints(app);

        // Phase 2 ClipDrop endpoints
        _clipDropRouter?.MapEndpoints(app);

        // Phase 3 Monitor endpoints
        _monitorRouter?.MapEndpoints(app);

        // Phase 4 Guard endpoints
        _guardRouter?.MapEndpoints(app);

        // Phase 5 Media (Phone Webcam + Monitor + Touch + Audio + Phone-as-Mic) endpoints
        _mediaRouter?.MapEndpoints(app);

        // Stage 2 Apps (Refryt + Task Manager + OBS + Browser Extension / WhatsApp Web) endpoints
        _appsRouter?.MapEndpoints(app);

        // v0.23.0 Native WhatsApp Client (whatsmeow Go sidecar + SQLite FTS5 + Nara AI)
        _whatsAppRouter?.MapEndpoints(app);
    }

    private async Task HandleControlWebSocketAsync(HttpContext context)
    {
        if (!context.WebSockets.IsWebSocketRequest)
        {
            context.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        var clientId = context.Items[HmacAuthMiddleware.ClientIdItemKey]?.ToString();
        if (string.IsNullOrEmpty(clientId))
        {
            context.Response.StatusCode = StatusCodes.Status401Unauthorized;
            return;
        }

        using var socket = await context.WebSockets.AcceptWebSocketAsync();
        var connId = Guid.NewGuid().ToString("N");
        var channel = Channel.CreateBounded<string>(new BoundedChannelOptions(1)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

        var connection = new WsClientConnection(connId, clientId, socket, channel);
        _wsClients[connId] = connection;

        // Send initial hello frame so the phone confirms live bidirectional control.
        channel.Writer.TryWrite(JsonSerializer.Serialize(new
        {
            type = "hello",
            host = Environment.MachineName,
            version = AgentVersion,
            serverTime = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
        }));

        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(context.RequestAborted);
        var sendLoop = RunSendLoopAsync(connection, linkedCts.Token);
        var recvLoop = RunReceiveLoopAsync(connection, linkedCts.Token);

        await Task.WhenAny(sendLoop, recvLoop);
        linkedCts.Cancel();
        channel.Writer.TryComplete();

        _wsClients.TryRemove(connId, out _);
        ClientDisconnected?.Invoke(clientId);

        if (socket.State == WebSocketState.Open)
        {
            try
            {
                await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "Closing", CancellationToken.None);
            }
            catch
            {
                // Ignore disconnect race.
            }
        }
    }

    private static async Task RunSendLoopAsync(WsClientConnection conn, CancellationToken ct)
    {
        try
        {
            await foreach (var payload in conn.Outgoing.Reader.ReadAllAsync(ct))
            {
                if (conn.Socket.State != WebSocketState.Open) break;
                var bytes = Encoding.UTF8.GetBytes(payload);
                await conn.Socket.SendAsync(bytes, WebSocketMessageType.Text, true, ct);
            }
        }
        catch
        {
            // Expected on disconnect/cancellation.
        }
    }

    private async Task RunReceiveLoopAsync(WsClientConnection conn, CancellationToken ct)
    {
        var buffer = new byte[8192];
        using var messageBuffer = new MemoryStream();

        try
        {
            while (conn.Socket.State == WebSocketState.Open && !ct.IsCancellationRequested)
            {
                messageBuffer.SetLength(0);
                WebSocketReceiveResult result;
                do
                {
                    result = await conn.Socket.ReceiveAsync(buffer, ct);
                    if (result.MessageType == WebSocketMessageType.Close) return;
                    if (messageBuffer.Length + result.Count > MaxControlMessageBytes)
                    {
                        // Guard against oversized WS frames in control channel.
                        await conn.Socket.CloseAsync(
                            WebSocketCloseStatus.MessageTooBig,
                            "Frame too large",
                            CancellationToken.None);
                        return;
                    }
                    messageBuffer.Write(buffer, 0, result.Count);
                }
                while (!result.EndOfMessage);

                if (result.MessageType != WebSocketMessageType.Text) continue;

                var text = Encoding.UTF8.GetString(messageBuffer.GetBuffer(), 0, (int)messageBuffer.Length);
                HandleIncomingWsText(conn, text);
            }
        }
        catch
        {
            // Expected on disconnect/cancellation.
        }
    }

    private void HandleIncomingWsText(WsClientConnection conn, string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var typeProp)) return;
            var type = typeProp.GetString();

            if (string.Equals(type, "ping", StringComparison.OrdinalIgnoreCase))
            {
                conn.Outgoing.Writer.TryWrite(JsonSerializer.Serialize(new
                {
                    type = "pong",
                    serverTime = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                }));
                return;
            }

            ControlMessageReceived?.Invoke(conn.ClientId, root.Clone());
        }
        catch
        {
            // Malformed client JSON is ignored safely.
        }
    }

    public void BroadcastState(string jsonPayload)
    {
        foreach (var conn in _wsClients.Values)
        {
            conn.Outgoing.Writer.TryWrite(jsonPayload);
        }
    }

    private async Task DisconnectClientSocketsAsync(string clientId)
    {
        var targets = _wsClients.Values.Where(c => c.ClientId == clientId).ToList();
        foreach (var conn in targets)
        {
            conn.Outgoing.Writer.TryComplete();
            if (conn.Socket.State == WebSocketState.Open)
            {
                try
                {
                    await conn.Socket.CloseAsync(
                        WebSocketCloseStatus.PolicyViolation,
                        "Client revoked",
                        CancellationToken.None);
                }
                catch
                {
                    // Ignore close error.
                }
            }
        }
    }

    public async Task StopAsync()
    {
        if (_app is null) return;
        try
        {
            await _app.StopAsync(TimeSpan.FromSeconds(3));
        }
        catch
        {
            // Ignore shutdown timeout.
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (_app is not null)
        {
            await StopAsync();
            await _app.DisposeAsync();
            _app = null;
        }
    }

    private sealed record WsClientConnection(
        string ConnectionId,
        string ClientId,
        WebSocket Socket,
        Channel<string> Outgoing);
}
