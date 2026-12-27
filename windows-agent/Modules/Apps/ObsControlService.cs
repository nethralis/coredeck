using System.Diagnostics;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.Modules.Apps;

public sealed record ObsStatusInfo(
    bool ObsInstalled,
    bool ObsRunning,
    bool WebcamStreaming,
    string? LocalViewerUrl,
    string? LocalMjpegUrl,
    bool ObsWebSocketReachable,
    bool IsStreaming,
    bool VirtualCamActive);

/// <summary>
/// Lightweight on-demand OBS Studio control (Virtual Cam status, 1-tap URL, Launch, Start/Stop Stream
/// via local OBS WebSocket 5.x on 127.0.0.1:4455 when enabled, zero polling when idle).
/// </summary>
public sealed class ObsControlService
{
    private readonly PhoneWebcamService _webcam;

    public ObsControlService(PhoneWebcamService webcam)
    {
        _webcam = webcam;
    }

    public async Task<ObsStatusInfo> GetStatusAsync(CancellationToken ct = default)
    {
        var wc = _webcam.GetStatus();
        bool installed = File.Exists(PhoneWebcamService.ObsExePath);
        bool running = Process.GetProcessesByName("obs64").Length > 0 ||
                       Process.GetProcessesByName("obs32").Length > 0;

        bool wsOk = false;
        bool isStreaming = false;
        bool vcamActive = false;

        if (running)
        {
            var (ok, streaming, vcam) = await ProbeObsWebSocketAsync(ct);
            wsOk = ok;
            isStreaming = streaming;
            vcamActive = vcam;
        }

        return new ObsStatusInfo(
            ObsInstalled: installed,
            ObsRunning: running,
            WebcamStreaming: wc.IsStreaming,
            LocalViewerUrl: wc.LocalViewerUrl,
            LocalMjpegUrl: wc.LocalMjpegUrl,
            ObsWebSocketReachable: wsOk,
            IsStreaming: isStreaming,
            VirtualCamActive: vcamActive);
    }

    public async Task<(bool Ok, string Message)> SendObsActionAsync(string action, CancellationToken ct = default)
    {
        var act = (action ?? string.Empty).Trim().ToLowerInvariant();
        if (act == "launch")
        {
            if (!File.Exists(PhoneWebcamService.ObsExePath))
                return (false, "OBS Studio tidak ditemukan di PC.");
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = PhoneWebcamService.ObsExePath,
                    WorkingDirectory = Path.GetDirectoryName(PhoneWebcamService.ObsExePath)!,
                    UseShellExecute = true
                });
                return (true, "OBS Studio dibuka.");
            }
            catch (Exception ex)
            {
                return (false, $"Gagal membuka OBS: {ex.Message}");
            }
        }

        var reqType = act switch
        {
            "start_stream" => "StartStream",
            "stop_stream" => "StopStream",
            "toggle_stream" => "ToggleStream",
            "toggle_vcam" => "ToggleVirtualCam",
            _ => null
        };
        if (reqType is null) return (false, "Aksi OBS tidak dikenali.");

        var (ok, err) = await SendObsWsRequestAsync(reqType, ct);
        if (ok)
        {
            return (true, $"Perintah OBS '{reqType}' berhasil dikirim.");
        }
        return (false, err ?? "Aktifkan OBS WebSocket Server (Tools -> WebSocket Server Settings, port 4455 tanpa password) untuk kontrol Start/Stop Stream.");
    }

    private static async Task<(bool Reachable, bool Streaming, bool VirtualCam)> ProbeObsWebSocketAsync(CancellationToken ct)
    {
        try
        {
            using var ws = new ClientWebSocket();
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromMilliseconds(900));
            await ws.ConnectAsync(new Uri("ws://127.0.0.1:4455"), cts.Token);

            // Read Hello (op=0), send Identify (op=1), read Identified (op=2)
            _ = await RecvJsonAsync(ws, cts.Token);
            await SendJsonAsync(ws, "{\"op\":1,\"d\":{\"rpcVersion\":1}}", cts.Token);
            var idResp = await RecvJsonAsync(ws, cts.Token);
            if (idResp is null || !idResp.Contains("\"op\":2"))
            {
                return (true, false, false);
            }

            await SendJsonAsync(ws, "{\"op\":6,\"d\":{\"requestType\":\"GetStreamStatus\",\"requestId\":\"st1\"}}", cts.Token);
            var stJson = await RecvJsonAsync(ws, cts.Token);
            bool streaming = stJson is not null && stJson.Contains("\"outputActive\":true", StringComparison.OrdinalIgnoreCase);

            await SendJsonAsync(ws, "{\"op\":6,\"d\":{\"requestType\":\"GetVirtualCamStatus\",\"requestId\":\"vc1\"}}", cts.Token);
            var vcJson = await RecvJsonAsync(ws, cts.Token);
            bool vcam = vcJson is not null && vcJson.Contains("\"outputActive\":true", StringComparison.OrdinalIgnoreCase);

            return (true, streaming, vcam);
        }
        catch
        {
            return (false, false, false);
        }
    }

    private static async Task<(bool Ok, string? Error)> SendObsWsRequestAsync(string requestType, CancellationToken ct)
    {
        try
        {
            using var ws = new ClientWebSocket();
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(2));
            await ws.ConnectAsync(new Uri("ws://127.0.0.1:4455"), cts.Token);
            _ = await RecvJsonAsync(ws, cts.Token);
            await SendJsonAsync(ws, "{\"op\":1,\"d\":{\"rpcVersion\":1}}", cts.Token);
            var idResp = await RecvJsonAsync(ws, cts.Token);
            if (idResp is null || !idResp.Contains("\"op\":2"))
            {
                return (false, "OBS WebSocket meminta autentikasi. Matikan password lokal (127.0.0.1) di OBS WebSocket Settings.");
            }
            var reqId = Guid.NewGuid().ToString("N")[..8];
            await SendJsonAsync(ws, $"{{\"op\":6,\"d\":{{\"requestType\":\"{requestType}\",\"requestId\":\"{reqId}\"}}}}", cts.Token);
            _ = await RecvJsonAsync(ws, cts.Token);
            return (true, null);
        }
        catch
        {
            return (false, null);
        }
    }

    private static Task SendJsonAsync(ClientWebSocket ws, string json, CancellationToken ct)
        => ws.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, ct);

    private static async Task<string?> RecvJsonAsync(ClientWebSocket ws, CancellationToken ct)
    {
        var buf = new byte[8192];
        var res = await ws.ReceiveAsync(buf, ct);
        if (res.MessageType != WebSocketMessageType.Text || res.Count <= 0) return null;
        return Encoding.UTF8.GetString(buf, 0, res.Count);
    }
}
