using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using FlashCap;

namespace CoreDeck.Agent.Modules.Media;

public sealed record LaptopCameraStatus(
    bool Streaming,
    bool Recording,
    int RecordingSeconds,
    string? LastSavedFile,
    string? CameraName,
    bool Available);

public sealed record LaptopCameraPhotoResult(
    bool Ok,
    string? FileName,
    string? Path,
    long SizeBytes,
    string? Error);

public sealed record LaptopCameraRecordResult(
    bool Ok,
    bool Recording,
    string? FileName,
    string? Path,
    long SizeBytes,
    int DurationSeconds,
    string? Error);

/// <summary>
/// On-demand Live Laptop Camera Viewer + Photo + MP4 Recording service using FlashCap + CPU libx264 ffmpeg.
/// Strictly 0% CPU and hardware webcam OFF when idle (closes camera immediately when the last WS viewer
/// disconnects and recording is not active). Never wakes discrete NVIDIA GPU (D3cold-safe).
/// Saves all photos and videos flat into %USERPROFILE%\Downloads\CoreDeck\.
/// </summary>
public sealed class LaptopCameraService : IDisposable
{
    public const int TargetRecordFps = 15;
    private const int MinBroadcastIntervalMs = 50; // ~20 fps max live preview
    private const int MinRecordFrameIntervalMs = 66; // ~15 fps matching -framerate 15

    private readonly string _outputDirectory;
    private readonly SemaphoreSlim _lifecycleLock = new(1, 1);
    private readonly ConcurrentDictionary<Guid, Channel<byte[]>> _subscribers = new();
    private readonly object _frameGate = new();
    private readonly object _probeGate = new();

    private CaptureDevice? _device;
    private byte[]? _latestJpeg;
    private DateTimeOffset _latestFrameUtc = DateTimeOffset.MinValue;
    private TaskCompletionSource<byte[]>? _firstSettledFrameTcs;
    private int _capturedFramesSinceOpen;
    private long _lastBroadcastTicks;
    private long _lastRecordFrameTicks;

    private bool _recording;
    private DateTimeOffset _recordingStartedUtc;
    private string? _recordingFileName;
    private string? _recordingFilePath;
    private Process? _ffmpegProcess;
    private Channel<byte[]>? _recordChannel;
    private Task? _recordPumpTask;

    private string? _lastSavedFile;
    private string? _cachedCameraName;
    private bool _cachedAvailable;
    private DateTimeOffset _lastProbeUtc = DateTimeOffset.MinValue;
    private bool _disposed;

    public string OutputDirectory => _outputDirectory;

    public LaptopCameraService(string? outputDirectory = null)
    {
        _outputDirectory = string.IsNullOrWhiteSpace(outputDirectory)
            ? GetDefaultOutputDirectory()
            : outputDirectory;
    }

    public static string GetDefaultOutputDirectory() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            "Downloads",
            "CoreDeck");

    public static string BuildPhotoFileName(DateTimeOffset? timestamp = null)
    {
        var ts = (timestamp ?? DateTimeOffset.Now).ToString("yyyyMMdd_HHmmss");
        return $"Camera_{ts}.jpg";
    }

    public static string BuildVideoFileName(DateTimeOffset? timestamp = null)
    {
        var ts = (timestamp ?? DateTimeOffset.Now).ToString("yyyyMMdd_HHmmss");
        return $"Camera_{ts}.mp4";
    }

    public static string BuildRecordingFfmpegArgs(string outputPath, int fps = TargetRecordFps)
    {
        var safeFps = Math.Clamp(fps, 10, 30);
        return $"-hide_banner -loglevel error -y -f mjpeg -framerate {safeFps} -i pipe:0 -c:v libx264 -preset veryfast -pix_fmt yuv420p -movflags +faststart \"{outputPath}\"";
    }

    public LaptopCameraStatus GetStatus()
    {
        EnsureDeviceMetadataProbed();
        bool streaming;
        bool recording;
        int recSeconds;
        string? lastSaved;
        string? camName;
        bool available;

        lock (_frameGate)
        {
            streaming = _device is not null && !_subscribers.IsEmpty;
            recording = _recording;
            recSeconds = _recording
                ? Math.Max(0, (int)(DateTimeOffset.UtcNow - _recordingStartedUtc).TotalSeconds)
                : 0;
            lastSaved = _lastSavedFile;
        }

        lock (_probeGate)
        {
            camName = _cachedCameraName;
            available = _cachedAvailable;
        }

        return new LaptopCameraStatus(
            Streaming: streaming,
            Recording: recording,
            RecordingSeconds: recSeconds,
            LastSavedFile: lastSaved,
            CameraName: camName,
            Available: available);
    }

    public async IAsyncEnumerable<byte[]> SubscribeFrames([EnumeratorCancellation] CancellationToken ct)
    {
        if (_disposed) yield break;

        var subId = Guid.NewGuid();
        var channel = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(1)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

        _subscribers[subId] = channel;
        try
        {
            var started = await EnsureCameraStartedAsync(ct);
            if (!started.Ok)
            {
                throw new InvalidOperationException(started.Error ?? "Kamera laptop tidak tersedia.");
            }

            // Deliver latest cached frame immediately if already streaming
            byte[]? initialFrame;
            lock (_frameGate) initialFrame = _latestJpeg;
            if (initialFrame is not null)
            {
                yield return initialFrame;
            }

            await foreach (var frame in channel.Reader.ReadAllAsync(ct))
            {
                yield return frame;
            }
        }
        finally
        {
            _subscribers.TryRemove(subId, out _);
            channel.Writer.TryComplete();
            await StopCameraIfIdleAsync();
        }
    }

    public async Task<LaptopCameraPhotoResult> TakePhotoAsync(CancellationToken ct = default)
    {
        if (_disposed)
        {
            return new LaptopCameraPhotoResult(false, null, null, 0, "Layanan kamera sudah dihentikan.");
        }

        byte[]? jpeg = null;
        lock (_frameGate)
        {
            if (_device is not null && _latestJpeg is not null &&
                (DateTimeOffset.UtcNow - _latestFrameUtc).TotalSeconds < 2.5)
            {
                jpeg = _latestJpeg;
            }
        }

        bool openedOnDemand = false;
        if (jpeg is null)
        {
            var startRes = await EnsureCameraStartedAsync(ct);
            if (!startRes.Ok)
            {
                return new LaptopCameraPhotoResult(false, null, null, 0, startRes.Error ?? "Kamera laptop tidak ditemukan.");
            }
            openedOnDemand = true;

            try
            {
                Task<byte[]>? waitTask;
                lock (_frameGate)
                {
                    if (_latestJpeg is not null)
                    {
                        jpeg = _latestJpeg;
                        waitTask = null;
                    }
                    else
                    {
                        _firstSettledFrameTcs ??= new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
                        waitTask = _firstSettledFrameTcs.Task;
                    }
                }

                if (jpeg is null && waitTask is not null)
                {
                    using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    timeoutCts.CancelAfter(TimeSpan.FromSeconds(4));
                    jpeg = await waitTask.WaitAsync(timeoutCts.Token);
                }
            }
            catch (OperationCanceledException)
            {
                return new LaptopCameraPhotoResult(false, null, null, 0, "Timeout mengambil foto dari kamera laptop.");
            }
            catch (Exception ex)
            {
                return new LaptopCameraPhotoResult(false, null, null, 0, $"Gagal mengambil foto: {ex.Message}");
            }
            finally
            {
                if (openedOnDemand)
                {
                    await StopCameraIfIdleAsync();
                }
            }
        }

        if (jpeg is null || jpeg.Length == 0)
        {
            return new LaptopCameraPhotoResult(false, null, null, 0, "Frame kamera kosong.");
        }

        try
        {
            Directory.CreateDirectory(_outputDirectory);
            var (fileName, fullPath) = ResolveUniquePath(BuildPhotoFileName());
            await File.WriteAllBytesAsync(fullPath, jpeg, ct);
            lock (_frameGate) _lastSavedFile = fileName;
            return new LaptopCameraPhotoResult(true, fileName, fullPath, jpeg.Length, null);
        }
        catch (Exception ex)
        {
            return new LaptopCameraPhotoResult(false, null, null, 0, $"Gagal menyimpan foto: {ex.Message}");
        }
    }

    public async Task<LaptopCameraRecordResult> StartRecordingAsync(CancellationToken ct = default)
    {
        if (_disposed)
        {
            return new LaptopCameraRecordResult(false, false, null, null, 0, 0, "Layanan kamera sudah dihentikan.");
        }

        await _lifecycleLock.WaitAsync(ct);
        try
        {
            if (_recording)
            {
                var elapsed = Math.Max(0, (int)(DateTimeOffset.UtcNow - _recordingStartedUtc).TotalSeconds);
                return new LaptopCameraRecordResult(true, true, _recordingFileName, _recordingFilePath, 0, elapsed, null);
            }

            var ffmpegExe = IntelQsvStreamRunner.ResolveFfmpegFullPath()
                ?? (IntelQsvStreamRunner.IsFfmpegAvailable() ? "ffmpeg" : null);
            if (string.IsNullOrWhiteSpace(ffmpegExe))
            {
                return new LaptopCameraRecordResult(false, false, null, null, 0, 0, "ffmpeg tidak ditemukan di PC.");
            }

            var started = await EnsureCameraStartedLockedAsync(ct);
            if (!started.Ok)
            {
                return new LaptopCameraRecordResult(false, false, null, null, 0, 0, started.Error ?? "Kamera laptop tidak ditemukan.");
            }

            Directory.CreateDirectory(_outputDirectory);
            var (fileName, fullPath) = ResolveUniquePath(BuildVideoFileName());

            var psi = new ProcessStartInfo
            {
                FileName = ffmpegExe,
                Arguments = BuildRecordingFfmpegArgs(fullPath, TargetRecordFps),
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardInput = true,
                RedirectStandardOutput = false,
                RedirectStandardError = true
            };

            var proc = Process.Start(psi);
            if (proc is null)
            {
                await StopCameraIfIdleLockedAsync();
                return new LaptopCameraRecordResult(false, false, null, null, 0, 0, "Gagal menjalankan ffmpeg untuk merekam.");
            }

            // Drain stderr asynchronously so ffmpeg never deadlocks on stderr pipe buffer
            _ = Task.Run(async () =>
            {
                try { await proc.StandardError.ReadToEndAsync(); } catch { }
            });

            var recChannel = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(30)
            {
                FullMode = BoundedChannelFullMode.DropOldest,
                SingleReader = true,
                SingleWriter = false
            });

            lock (_frameGate)
            {
                _ffmpegProcess = proc;
                _recordChannel = recChannel;
                _recordingFileName = fileName;
                _recordingFilePath = fullPath;
                _recordingStartedUtc = DateTimeOffset.UtcNow;
                _lastRecordFrameTicks = 0;
                _recording = true;
                if (_latestJpeg is not null)
                {
                    recChannel.Writer.TryWrite(_latestJpeg);
                }
            }

            _recordPumpTask = Task.Run(async () =>
            {
                try
                {
                    var stdin = proc.StandardInput.BaseStream;
                    await foreach (var frame in recChannel.Reader.ReadAllAsync())
                    {
                        if (proc.HasExited) break;
                        await stdin.WriteAsync(frame);
                    }
                    await stdin.FlushAsync();
                }
                catch
                {
                    // Expected when recording stops or ffmpeg exits.
                }
            });

            return new LaptopCameraRecordResult(true, true, fileName, fullPath, 0, 0, null);
        }
        catch (Exception ex)
        {
            await StopCameraIfIdleLockedAsync();
            return new LaptopCameraRecordResult(false, false, null, null, 0, 0, $"Gagal memulai rekaman: {ex.Message}");
        }
        finally
        {
            _lifecycleLock.Release();
        }
    }

    public async Task<LaptopCameraRecordResult> StopRecordingAsync()
    {
        await _lifecycleLock.WaitAsync();
        try
        {
            return await StopRecordingLockedAsync();
        }
        finally
        {
            _lifecycleLock.Release();
        }
    }

    private async Task<LaptopCameraRecordResult> StopRecordingLockedAsync()
    {
        Process? proc;
        Channel<byte[]>? recChannel;
        Task? pumpTask;
        string? fileName;
        string? fullPath;
        int durationSeconds;

        lock (_frameGate)
        {
            if (!_recording)
            {
                return new LaptopCameraRecordResult(true, false, _lastSavedFile, null, 0, 0, null);
            }

            _recording = false;
            proc = _ffmpegProcess;
            recChannel = _recordChannel;
            pumpTask = _recordPumpTask;
            fileName = _recordingFileName;
            fullPath = _recordingFilePath;
            durationSeconds = Math.Max(0, (int)(DateTimeOffset.UtcNow - _recordingStartedUtc).TotalSeconds);

            _ffmpegProcess = null;
            _recordChannel = null;
            _recordPumpTask = null;
            _recordingFileName = null;
            _recordingFilePath = null;
        }

        try { recChannel?.Writer.TryComplete(); } catch { }
        if (pumpTask is not null)
        {
            try { await pumpTask.WaitAsync(TimeSpan.FromMilliseconds(1500)); } catch { }
        }

        if (proc is not null)
        {
            try
            {
                proc.StandardInput.Close();
            }
            catch { }

            try
            {
                using var exitCts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await proc.WaitForExitAsync(exitCts.Token);
            }
            catch
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
            }
            finally
            {
                try { proc.Dispose(); } catch { }
            }
        }

        long sizeBytes = 0;
        if (!string.IsNullOrWhiteSpace(fullPath) && File.Exists(fullPath))
        {
            try { sizeBytes = new FileInfo(fullPath).Length; } catch { }
            lock (_frameGate) _lastSavedFile = fileName;
        }

        await StopCameraIfIdleLockedAsync();
        return new LaptopCameraRecordResult(
            Ok: sizeBytes > 0 || !string.IsNullOrWhiteSpace(fileName),
            Recording: false,
            FileName: fileName,
            Path: fullPath,
            SizeBytes: sizeBytes,
            DurationSeconds: durationSeconds,
            Error: sizeBytes == 0 ? "Rekaman selesai namun belum ada frame video yang tersimpan." : null);
    }

    private async Task<(bool Ok, string? Error)> EnsureCameraStartedAsync(CancellationToken ct)
    {
        await _lifecycleLock.WaitAsync(ct);
        try
        {
            return await EnsureCameraStartedLockedAsync(ct);
        }
        finally
        {
            _lifecycleLock.Release();
        }
    }

    private async Task<(bool Ok, string? Error)> EnsureCameraStartedLockedAsync(CancellationToken ct)
    {
        if (_device is not null) return (true, null);

        try
        {
            var devices = new CaptureDevices();
            var descriptor = devices.EnumerateDescriptors()
                .FirstOrDefault(d => d.Characteristics.Length > 0);

            if (descriptor is null)
            {
                lock (_probeGate)
                {
                    _cachedAvailable = false;
                    _cachedCameraName = null;
                    _lastProbeUtc = DateTimeOffset.UtcNow;
                }
                return (false, "Kamera laptop tidak ditemukan di PC.");
            }

            lock (_probeGate)
            {
                _cachedAvailable = true;
                _cachedCameraName = descriptor.Name;
                _lastProbeUtc = DateTimeOffset.UtcNow;
            }

            // Pick ~720p MJPEG (prefer JPEG pixel format so CPU stays near-zero)
            var chosen = descriptor.Characteristics
                .OrderByDescending(c => c.PixelFormat == PixelFormats.JPEG)
                .ThenBy(c => Math.Abs(c.Width - 1280))
                .ThenBy(c => Math.Abs((double)c.FramesPerSecond - 20.0))
                .First();

            lock (_frameGate)
            {
                _capturedFramesSinceOpen = 0;
                _latestJpeg = null;
                _latestFrameUtc = DateTimeOffset.MinValue;
                _lastBroadcastTicks = 0;
                _firstSettledFrameTcs = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            }

            var dev = await descriptor.OpenAsync(chosen, OnCaptureBufferArrived, ct);
            await dev.StartAsync(ct);
            _device = dev;
            return (true, null);
        }
        catch (Exception ex)
        {
            return (false, $"Gagal membuka kamera laptop: {ex.Message}");
        }
    }

    private void OnCaptureBufferArrived(PixelBufferScope bufferScope)
    {
        try
        {
            var count = Interlocked.Increment(ref _capturedFramesSinceOpen);
            var nowTicks = Stopwatch.GetTimestamp();

            // Pace capture work to ~20 fps max while allowing first 2 frames to settle quickly
            var sinceLastBroadcastMs = _lastBroadcastTicks == 0
                ? double.MaxValue
                : Stopwatch.GetElapsedTime(_lastBroadcastTicks, nowTicks).TotalMilliseconds;

            bool needSettledPhoto = _firstSettledFrameTcs is { Task.IsCompleted: false } && count >= 2;
            bool needBroadcast = !_subscribers.IsEmpty && sinceLastBroadcastMs >= MinBroadcastIntervalMs;
            bool needRecord = _recording &&
                (_lastRecordFrameTicks == 0 || Stopwatch.GetElapsedTime(_lastRecordFrameTicks, nowTicks).TotalMilliseconds >= MinRecordFrameIntervalMs);

            if (!needSettledPhoto && !needBroadcast && !needRecord)
            {
                return;
            }

            var raw = bufferScope.Buffer.ExtractImage();
            if (raw.Length == 0) return;

            var jpeg = EnsureJpegBytes(raw);
            TaskCompletionSource<byte[]>? settledTcs = null;
            Channel<byte[]>? recChannel = null;

            lock (_frameGate)
            {
                _latestJpeg = jpeg;
                _latestFrameUtc = DateTimeOffset.UtcNow;
                if (count >= 2 && _firstSettledFrameTcs is { Task.IsCompleted: false })
                {
                    settledTcs = _firstSettledFrameTcs;
                }
                if (_recording && needRecord)
                {
                    _lastRecordFrameTicks = nowTicks;
                    recChannel = _recordChannel;
                }
            }

            settledTcs?.TrySetResult(jpeg);

            if (needBroadcast)
            {
                _lastBroadcastTicks = nowTicks;
                foreach (var ch in _subscribers.Values)
                {
                    ch.Writer.TryWrite(jpeg);
                }
            }

            recChannel?.Writer.TryWrite(jpeg);
        }
        catch
        {
            // Never crash FlashCap callback thread on transient malformed frame.
        }
    }

    private async Task StopCameraIfIdleAsync()
    {
        await _lifecycleLock.WaitAsync();
        try
        {
            await StopCameraIfIdleLockedAsync();
        }
        finally
        {
            _lifecycleLock.Release();
        }
    }

    private async Task StopCameraIfIdleLockedAsync()
    {
        if (!_subscribers.IsEmpty || _recording) return;
        if (_device is null) return;

        var dev = _device;
        _device = null;
        try { await dev.StopAsync(CancellationToken.None); } catch { }
        try { await dev.DisposeAsync(); } catch { }

        lock (_frameGate)
        {
            _latestJpeg = null;
            _latestFrameUtc = DateTimeOffset.MinValue;
            _firstSettledFrameTcs?.TrySetCanceled();
            _firstSettledFrameTcs = null;
        }
    }

    private void EnsureDeviceMetadataProbed()
    {
        lock (_probeGate)
        {
            if ((DateTimeOffset.UtcNow - _lastProbeUtc).TotalSeconds < 30 && _lastProbeUtc != DateTimeOffset.MinValue)
            {
                return;
            }
        }

        try
        {
            var devices = new CaptureDevices();
            var descriptor = devices.EnumerateDescriptors()
                .FirstOrDefault(d => d.Characteristics.Length > 0);
            lock (_probeGate)
            {
                _cachedAvailable = descriptor is not null;
                _cachedCameraName = descriptor?.Name;
                _lastProbeUtc = DateTimeOffset.UtcNow;
            }
        }
        catch
        {
            lock (_probeGate)
            {
                _cachedAvailable = false;
                _cachedCameraName = null;
                _lastProbeUtc = DateTimeOffset.UtcNow;
            }
        }
    }

    private (string FileName, string FullPath) ResolveUniquePath(string baseFileName)
    {
        var stem = Path.GetFileNameWithoutExtension(baseFileName);
        var ext = Path.GetExtension(baseFileName);
        var candidateName = baseFileName;
        var candidatePath = Path.Combine(_outputDirectory, candidateName);
        int suffix = 2;
        while (File.Exists(candidatePath))
        {
            candidateName = $"{stem}_{suffix}{ext}";
            candidatePath = Path.Combine(_outputDirectory, candidateName);
            suffix++;
        }
        return (candidateName, candidatePath);
    }

    private static byte[] EnsureJpegBytes(byte[] rawBytes)
    {
        if (rawBytes.Length >= 2 && rawBytes[0] == 0xFF && rawBytes[1] == 0xD8)
        {
            return rawBytes;
        }

        using var inStream = new MemoryStream(rawBytes);
        using var bmp = new Bitmap(inStream);
        using var outStream = new MemoryStream();
        var jpegEncoder = ImageCodecInfo.GetImageEncoders()
            .FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
        if (jpegEncoder is not null)
        {
            using var encParams = new EncoderParameters(1);
            encParams.Param[0] = new EncoderParameter(Encoder.Quality, 82L);
            bmp.Save(outStream, jpegEncoder, encParams);
        }
        else
        {
            bmp.Save(outStream, ImageFormat.Jpeg);
        }
        return outStream.ToArray();
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        foreach (var ch in _subscribers.Values)
        {
            ch.Writer.TryComplete();
        }
        _subscribers.Clear();

        try
        {
            StopRecordingAsync().Wait(TimeSpan.FromSeconds(4));
        }
        catch { }

        try
        {
            StopCameraIfIdleAsync().Wait(TimeSpan.FromSeconds(2));
        }
        catch { }
    }
}
