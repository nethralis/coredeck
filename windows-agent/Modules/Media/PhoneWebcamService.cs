using System.Security.Cryptography;

namespace CoreDeck.Agent.Modules.Media;

public sealed record WebcamBridgeStatus(
    bool IsStreaming,
    int FrameCount,
    int LatestFrameBytes,
    string? LocalMjpegUrl,
    string? LocalViewerUrl,
    bool ObsInstalled,
    bool ObsVirtualCamInstalled);

/// <summary>
/// Receives JPEG frames from the authenticated Android phone WebSocket (/ws/webcam/ingest)
/// and serves them strictly on localhost (127.0.0.1) with an ephemeral session token for OBS Virtual Camera.
/// Holds zero memory and 0% CPU when not streaming.
/// </summary>
public sealed class PhoneWebcamService
{
    public const string ObsExePath = @"C:\Program Files\obs-studio\bin\64bit\obs64.exe";
    public const string ObsVirtualCamDllPath = @"C:\Program Files\obs-studio\data\obs-plugins\win-dshow\obs-virtualcam-module64.dll";
    public const int MaxIncomingFrameBytes = 1024 * 1024; // 1 MB max per JPEG frame

    private readonly object _gate = new();
    private readonly int _port;
    private byte[]? _latestFrame;
    private long _frameSequence;
    private bool _isStreaming;
    private string? _ephemeralToken;
    private TaskCompletionSource<long> _nextFrameSignal = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public PhoneWebcamService(int port)
    {
        _port = port;
    }

    public string BeginStreamSession()
    {
        lock (_gate)
        {
            _isStreaming = true;
            _frameSequence = 0;
            _latestFrame = null;
            _ephemeralToken = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
            return _ephemeralToken;
        }
    }

    public void EndStreamSession()
    {
        TaskCompletionSource<long> oldSignal;
        lock (_gate)
        {
            _isStreaming = false;
            _latestFrame = null;
            _ephemeralToken = null;
            oldSignal = _nextFrameSignal;
            _nextFrameSignal = new TaskCompletionSource<long>(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        oldSignal.TrySetCanceled();
    }

    public bool ValidateLocalToken(string? token)
    {
        if (string.IsNullOrWhiteSpace(token)) return false;
        lock (_gate)
        {
            if (!_isStreaming || string.IsNullOrEmpty(_ephemeralToken)) return false;
            var a = System.Text.Encoding.UTF8.GetBytes(token.Trim());
            var b = System.Text.Encoding.UTF8.GetBytes(_ephemeralToken);
            return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b);
        }
    }

    public void PushFrame(byte[] jpegBytes)
    {
        if (jpegBytes.Length == 0 || jpegBytes.Length > MaxIncomingFrameBytes) return;
        // Validate JPEG SOI marker (0xFF 0xD8)
        if (jpegBytes.Length < 2 || jpegBytes[0] != 0xFF || jpegBytes[1] != 0xD8) return;

        TaskCompletionSource<long> toNotify;
        long seq;
        lock (_gate)
        {
            if (!_isStreaming) return;
            _latestFrame = jpegBytes;
            seq = ++_frameSequence;
            toNotify = _nextFrameSignal;
            _nextFrameSignal = new TaskCompletionSource<long>(TaskCreationOptions.RunContinuationsAsynchronously);
        }

        toNotify.TrySetResult(seq);
    }

    public async Task<(byte[]? Frame, long Sequence)> WaitForNextFrameAsync(long lastSeenSequence, CancellationToken ct)
    {
        Task<long> waitTask;
        lock (_gate)
        {
            if (!_isStreaming) return (null, lastSeenSequence);
            if (_latestFrame is not null && _frameSequence > lastSeenSequence)
            {
                return (_latestFrame, _frameSequence);
            }
            waitTask = _nextFrameSignal.Task;
        }

        try
        {
            await waitTask.WaitAsync(ct);
        }
        catch
        {
            return (null, lastSeenSequence);
        }

        lock (_gate)
        {
            return _isStreaming ? (_latestFrame, _frameSequence) : (null, lastSeenSequence);
        }
    }

    public WebcamBridgeStatus GetStatus()
    {
        lock (_gate)
        {
            var mjpegUrl = (_isStreaming && _ephemeralToken is not null)
                ? $"http://127.0.0.1:{_port}/local/v1/webcam/mjpeg?token={_ephemeralToken}"
                : null;
            var viewerUrl = (_isStreaming && _ephemeralToken is not null)
                ? $"http://127.0.0.1:{_port}/local/v1/webcam/view?token={_ephemeralToken}"
                : null;

            return new WebcamBridgeStatus(
                _isStreaming,
                (int)_frameSequence,
                _latestFrame?.Length ?? 0,
                mjpegUrl,
                viewerUrl,
                File.Exists(ObsExePath),
                File.Exists(ObsVirtualCamDllPath));
        }
    }
}
