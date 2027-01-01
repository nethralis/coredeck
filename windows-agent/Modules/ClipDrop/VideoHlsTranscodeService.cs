using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record VideoProbeInfo(
    double DurationSeconds,
    int Width,
    int Height,
    string VideoCodec,
    string AudioCodec,
    long BitrateBps,
    bool HasAudio,
    bool IsDirectFriendly);

public sealed record HlsPlaylistBuildResult(
    string PlaylistContent,
    int SegmentCount,
    double DurationSeconds,
    string Quality,
    VideoProbeInfo Probe);

public sealed record SubtitleSidecarInfo(
    string FullPath,
    string Extension,
    string ContentType);

public sealed record CacheCleanupReport(
    int DeletedFiles,
    long FreedBytes,
    long RemainingBytes);

/// <summary>
/// Hardware-accelerated on-the-fly 720p/1080p VOD HLS transcoder for Browse PC video streaming.
/// - Auto-detects ffmpeg/ffprobe and probes hardware encoders at startup (h264_nvenc -> h264_qsv -> libx264 ultrafast).
/// - Generates complete VOD .m3u8 playlists instantly (&lt;30ms) from cached ffprobe metadata using 2-second segments.
/// - Encodes segments on demand with fast input seek (-ss before -i), -output_ts_offset for gapless seeking,
///   per-segment thread-safe deduplication, background 3-segment prefetching, smart &lt;=720p H.264 remux bypass,
///   and automatic LRU disk cache cleanup (~1.5 GB cap).
/// </summary>
public sealed class VideoHlsTranscodeService : IDisposable
{
    public const int SegmentDurationSeconds = 2;
    public const long DefaultMaxCacheBytes = 1536L * 1024 * 1024; // 1.5 GB
    public static readonly TimeSpan DefaultMaxCacheAge = TimeSpan.FromHours(24);
    public const long DirectFriendlyMaxBitrateBps = 5_000_000; // 5 Mbps
    public const int DirectFriendlyMaxHeight = 720;
    public const long DirectFriendlyFastHeuristicMaxBytes = 8L * 1024 * 1024; // 8 MB

    private const int MaxProbeCacheEntries = 512;
    private static readonly TimeSpan CleanupThrottleInterval = TimeSpan.FromSeconds(30);

    private readonly string _cacheDir;
    private readonly long _maxCacheBytes;
    private readonly TimeSpan _maxCacheAge;
    private readonly Task<string> _encoderProbeTask;
    private readonly ConcurrentDictionary<string, VideoProbeInfo> _probeCache = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Task<VideoProbeInfo?>> _inflightProbes = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Task<string?>> _inflightSegments = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim _foregroundEncodeGate = new(3, 3);
    private readonly SemaphoreSlim _prefetchEncodeGate = new(2, 2);
    private readonly CancellationTokenSource _disposeCts = new();
    private long _lastCleanupTicksUtc;
    private int _cleanupRunning;
    private bool _disposed;

    public string? FfmpegPath { get; }
    public string? FfprobePath { get; }
    public string CacheDirectory => _cacheDir;
    public bool IsAvailable => !string.IsNullOrWhiteSpace(FfmpegPath) && !string.IsNullOrWhiteSpace(FfprobePath);
    public string ActiveEncoder => _encoderProbeTask.IsCompletedSuccessfully ? _encoderProbeTask.Result : "probing";

    public VideoHlsTranscodeService(
        string? cacheDir = null,
        long? maxCacheBytes = null,
        TimeSpan? maxCacheAge = null,
        string? ffmpegPathOverride = null,
        string? ffprobePathOverride = null,
        string? encoderOverride = null,
        bool probeHardwareEncodersAtStartup = true)
    {
        _cacheDir = string.IsNullOrWhiteSpace(cacheDir)
            ? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Qove",
                "hls-cache")
            : Path.GetFullPath(cacheDir);
        _maxCacheBytes = Math.Max(1024 * 1024, maxCacheBytes ?? DefaultMaxCacheBytes);
        _maxCacheAge = maxCacheAge ?? DefaultMaxCacheAge;

        FfmpegPath = ffmpegPathOverride ?? ResolveExecutablePath("ffmpeg.exe");
        FfprobePath = ffprobePathOverride ?? ResolveExecutablePath("ffprobe.exe", siblingHintPath: FfmpegPath);

        if (!string.IsNullOrWhiteSpace(encoderOverride))
        {
            _encoderProbeTask = Task.FromResult(encoderOverride.Trim());
        }
        else if (probeHardwareEncodersAtStartup)
        {
            var capturedFfmpeg = FfmpegPath;
            _encoderProbeTask = Task.Run(() => ProbeBestHardwareEncoder(capturedFfmpeg));
        }
        else
        {
            _encoderProbeTask = Task.FromResult("libx264");
        }
    }

    public static string NormalizeQuality(string? quality) =>
        string.Equals(quality?.Trim(), "1080p", StringComparison.OrdinalIgnoreCase)
            ? "1080p"
            : "720p";

    public static bool IsMp4Container(string filePath)
    {
        var ext = Path.GetExtension(filePath);
        return ext.Equals(".mp4", StringComparison.OrdinalIgnoreCase) ||
               ext.Equals(".m4v", StringComparison.OrdinalIgnoreCase);
    }

    public static bool EvaluateDirectFriendly(string filePath, int height, string videoCodec, long bitrateBps)
    {
        return IsMp4Container(filePath) &&
               height > 0 &&
               height <= DirectFriendlyMaxHeight &&
               string.Equals(videoCodec, "h264", StringComparison.OrdinalIgnoreCase) &&
               bitrateBps > 0 &&
               bitrateBps <= DirectFriendlyMaxBitrateBps;
    }

    /// <summary>
    /// Zero-I/O fast heuristic used during /api/v1/files/browse when ffprobe hasn't cached the file yet.
    /// Never invokes ffprobe or blocks folder listing.
    /// </summary>
    public static bool EvaluateFastDirectFriendlyHeuristic(string filePath, long sizeBytes)
    {
        return IsMp4Container(filePath) &&
               sizeBytes > 0 &&
               sizeBytes <= DirectFriendlyFastHeuristicMaxBytes;
    }

    public static bool ShouldUseFastRemux(VideoProbeInfo probe, string normalizedQuality)
    {
        return string.Equals(normalizedQuality, "720p", StringComparison.OrdinalIgnoreCase) &&
               probe.IsDirectFriendly;
    }

    /// <summary>
    /// Returns exact cached ffprobe IsDirectFriendly result if already probed; otherwise falls back to
    /// the instant zero-I/O heuristic so /api/v1/files/browse remains sub-millisecond.
    /// </summary>
    public bool GetFastDirectFriendlyHint(string fullPath, long sizeBytes, long lastWriteTicks)
    {
        var key = BuildMediaKey(fullPath, sizeBytes, lastWriteTicks);
        if (_probeCache.TryGetValue(key, out var cached))
        {
            return cached.IsDirectFriendly;
        }
        return EvaluateFastDirectFriendlyHeuristic(fullPath, sizeBytes);
    }

    public bool TryGetCachedProbe(string fullPath, long sizeBytes, long lastWriteTicks, out VideoProbeInfo? probe)
    {
        var key = BuildMediaKey(fullPath, sizeBytes, lastWriteTicks);
        return _probeCache.TryGetValue(key, out probe);
    }

    public void SeedProbeCache(string fullPath, long sizeBytes, long lastWriteTicks, VideoProbeInfo probe)
    {
        var key = BuildMediaKey(fullPath, sizeBytes, lastWriteTicks);
        if (_probeCache.Count >= MaxProbeCacheEntries)
        {
            _probeCache.Clear();
        }
        _probeCache[key] = probe;
    }

    /// <summary>
    /// Auto-detects a matching sidecar .srt or .vtt subtitle file with the same base filename in the same folder.
    /// Rejects symlinks escaping the folder or pointing to blocked system paths.
    /// </summary>
    public static SubtitleSidecarInfo? FindSidecarSubtitle(string videoFullPath)
    {
        if (string.IsNullOrWhiteSpace(videoFullPath)) return null;
        try
        {
            var dir = Path.GetDirectoryName(videoFullPath);
            var baseName = Path.GetFileNameWithoutExtension(videoFullPath);
            if (string.IsNullOrWhiteSpace(dir) || string.IsNullOrWhiteSpace(baseName)) return null;

            var canonicalDir = Path.GetFullPath(dir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            var dirPrefix = canonicalDir + Path.DirectorySeparatorChar;

            foreach (var (ext, mime) in new[]
                     {
                         (".srt", "application/x-subrip; charset=utf-8"),
                         (".vtt", "text/vtt; charset=utf-8")
                     })
            {
                var candidate = Path.Combine(canonicalDir, baseName + ext);
                if (!File.Exists(candidate)) continue;
                if (FileBrowserService.IsBlockedSystemPath(candidate)) continue;

                var target = new FileInfo(candidate).ResolveLinkTarget(returnFinalTarget: true);
                if (target is not null)
                {
                    var targetFull = Path.GetFullPath(target.FullName);
                    if (FileBrowserService.IsBlockedSystemPath(targetFull) ||
                        !targetFull.StartsWith(dirPrefix, StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                }

                return new SubtitleSidecarInfo(candidate, ext, mime);
            }
        }
        catch { }
        return null;
    }

    public static (int SegmentCount, double[] SegmentDurations) ComputeSegmentLayout(
        double durationSeconds,
        int segmentDurationSeconds = SegmentDurationSeconds)
    {
        var segLen = Math.Max(1, segmentDurationSeconds);
        if (double.IsNaN(durationSeconds) || double.IsInfinity(durationSeconds) || durationSeconds <= 0.0)
        {
            return (1, new[] { (double)segLen });
        }

        var fullCount = (int)Math.Floor(durationSeconds / segLen);
        var remainder = durationSeconds - (fullCount * segLen);

        if (fullCount == 0)
        {
            return (1, new[] { Math.Max(0.1, remainder) });
        }

        // Avoid tiny <50ms tail segment that can fail encoding or produce 0 frames;
        // absorb into last segment (still rounds to segLen for #EXT-X-TARGETDURATION).
        if (remainder < 0.05)
        {
            var durations = new double[fullCount];
            for (var i = 0; i < fullCount - 1; i++)
            {
                durations[i] = segLen;
            }
            durations[fullCount - 1] = segLen + remainder;
            return (fullCount, durations);
        }

        var all = new double[fullCount + 1];
        for (var i = 0; i < fullCount; i++)
        {
            all[i] = segLen;
        }
        all[fullCount] = remainder;
        return (fullCount + 1, all);
    }

    public static string BuildVodPlaylist(
        double durationSeconds,
        string quality,
        int segmentDurationSeconds = SegmentDurationSeconds)
    {
        var normQuality = NormalizeQuality(quality);
        var segLen = Math.Max(1, segmentDurationSeconds);
        var (count, durations) = ComputeSegmentLayout(durationSeconds, segLen);

        var sb = new StringBuilder(128 + count * 42);
        sb.Append("#EXTM3U\n");
        sb.Append("#EXT-X-VERSION:3\n");
        sb.Append("#EXT-X-TARGETDURATION:").Append(segLen).Append('\n');
        sb.Append("#EXT-X-MEDIA-SEQUENCE:0\n");
        sb.Append("#EXT-X-PLAYLIST-TYPE:VOD\n");

        for (var i = 0; i < count; i++)
        {
            sb.Append("#EXTINF:")
              .Append(durations[i].ToString("F3", CultureInfo.InvariantCulture))
              .Append(",\n");
            sb.Append("seg_")
              .Append(i.ToString("D5", CultureInfo.InvariantCulture))
              .Append(".ts?quality=")
              .Append(normQuality)
              .Append('\n');
        }

        sb.Append("#EXT-X-ENDLIST\n");
        return sb.ToString();
    }

    public async Task<string> GetActiveEncoderAsync(CancellationToken ct = default)
    {
        return await _encoderProbeTask.WaitAsync(ct);
    }

    public async Task<VideoProbeInfo?> ProbeVideoAsync(
        string fullPath,
        long sizeBytes,
        long lastWriteTicks,
        CancellationToken ct = default)
    {
        var key = BuildMediaKey(fullPath, sizeBytes, lastWriteTicks);
        if (_probeCache.TryGetValue(key, out var cached))
        {
            return cached;
        }

        var task = _inflightProbes.GetOrAdd(key, _ => ProbeVideoCoreAsync(key, fullPath, sizeBytes));
        try
        {
            return await task.WaitAsync(ct);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch
        {
            return null;
        }
    }

    private async Task<VideoProbeInfo?> ProbeVideoCoreAsync(string key, string fullPath, long sizeBytes)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(FfprobePath) || !File.Exists(fullPath))
            {
                return null;
            }

            using var proc = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = FfprobePath,
                    Arguments = $"-v error -print_format json -show_format -show_streams \"{fullPath}\"",
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                }
            };

            proc.Start();
            var stdoutTask = proc.StandardOutput.ReadToEndAsync();
            var stderrTask = proc.StandardError.ReadToEndAsync();

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(_disposeCts.Token);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(8));
            try
            {
                await proc.WaitForExitAsync(timeoutCts.Token);
            }
            catch
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return null;
            }

            var json = await stdoutTask;
            _ = await stderrTask;
            if (proc.ExitCode != 0 || string.IsNullOrWhiteSpace(json))
            {
                return null;
            }

            var parsed = ParseFfprobeJson(fullPath, sizeBytes, json);
            if (parsed is not null)
            {
                SeedProbeCache(fullPath, sizeBytes, ExtractTicksFromKey(key), parsed);
            }
            return parsed;
        }
        catch
        {
            return null;
        }
        finally
        {
            _inflightProbes.TryRemove(key, out _);
        }
    }

    private static long ExtractTicksFromKey(string key)
    {
        var lastPipe = key.LastIndexOf('|');
        if (lastPipe > 0 && long.TryParse(key[(lastPipe + 1)..], NumberStyles.Integer, CultureInfo.InvariantCulture, out var ticks))
        {
            return ticks;
        }
        return 0;
    }

    public static VideoProbeInfo? ParseFfprobeJson(string filePath, long sizeBytes, string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;

            double duration = 0;
            long formatBitrate = 0;
            if (root.TryGetProperty("format", out var fmt))
            {
                if (fmt.TryGetProperty("duration", out var durEl) &&
                    double.TryParse(durEl.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) &&
                    d > 0)
                {
                    duration = d;
                }
                if (fmt.TryGetProperty("bit_rate", out var brEl) &&
                    long.TryParse(brEl.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var br) &&
                    br > 0)
                {
                    formatBitrate = br;
                }
            }

            int width = 0;
            int height = 0;
            string videoCodec = string.Empty;
            string audioCodec = string.Empty;
            bool hasAudio = false;
            long videoStreamBitrate = 0;

            if (root.TryGetProperty("streams", out var streams) && streams.ValueKind == JsonValueKind.Array)
            {
                foreach (var stream in streams.EnumerateArray())
                {
                    var codecType = stream.TryGetProperty("codec_type", out var ctEl) ? ctEl.GetString() : null;
                    if (string.Equals(codecType, "video", StringComparison.OrdinalIgnoreCase) && string.IsNullOrEmpty(videoCodec))
                    {
                        if (stream.TryGetProperty("width", out var wEl) && wEl.TryGetInt32(out var w)) width = w;
                        if (stream.TryGetProperty("height", out var hEl) && hEl.TryGetInt32(out var h)) height = h;
                        if (stream.TryGetProperty("codec_name", out var cnEl)) videoCodec = (cnEl.GetString() ?? string.Empty).ToLowerInvariant();
                        if (stream.TryGetProperty("bit_rate", out var vbrEl) &&
                            long.TryParse(vbrEl.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var vbr) &&
                            vbr > 0)
                        {
                            videoStreamBitrate = vbr;
                        }
                        if (duration <= 0 &&
                            stream.TryGetProperty("duration", out var sdEl) &&
                            double.TryParse(sdEl.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var sd) &&
                            sd > 0)
                        {
                            duration = sd;
                        }
                    }
                    else if (string.Equals(codecType, "audio", StringComparison.OrdinalIgnoreCase) && !hasAudio)
                    {
                        hasAudio = true;
                        if (stream.TryGetProperty("codec_name", out var acnEl)) audioCodec = (acnEl.GetString() ?? string.Empty).ToLowerInvariant();
                    }
                }
            }

            if (duration <= 0)
            {
                return null;
            }

            long bitrate = formatBitrate > 0
                ? formatBitrate
                : videoStreamBitrate > 0
                    ? videoStreamBitrate
                    : (sizeBytes > 0 ? (long)Math.Round(sizeBytes * 8.0 / duration) : 0);

            var isDirectFriendly = EvaluateDirectFriendly(filePath, height, videoCodec, bitrate);
            return new VideoProbeInfo(duration, width, height, videoCodec, audioCodec, bitrate, hasAudio, isDirectFriendly);
        }
        catch
        {
            return null;
        }
    }

    public async Task<HlsPlaylistBuildResult?> GetPlaylistAsync(
        string fullPath,
        long sizeBytes,
        long lastWriteTicks,
        string? quality,
        bool triggerPrefetch = true,
        CancellationToken ct = default)
    {
        var probe = await ProbeVideoAsync(fullPath, sizeBytes, lastWriteTicks, ct);
        if (probe is null) return null;

        var normQuality = NormalizeQuality(quality);
        var (segCount, _) = ComputeSegmentLayout(probe.DurationSeconds, SegmentDurationSeconds);
        var content = BuildVodPlaylist(probe.DurationSeconds, normQuality, SegmentDurationSeconds);

        if (triggerPrefetch && !string.IsNullOrWhiteSpace(FfmpegPath))
        {
            TriggerBackgroundPrefetch(fullPath, sizeBytes, lastWriteTicks, probe, normQuality, startSegmentIndex: 0, count: 3);
        }

        return new HlsPlaylistBuildResult(content, segCount, probe.DurationSeconds, normQuality, probe);
    }

    public async Task<string?> GetOrEncodeSegmentAsync(
        string fullPath,
        long sizeBytes,
        long lastWriteTicks,
        int segmentIndex,
        string? quality,
        bool triggerPrefetchNext = true,
        CancellationToken ct = default)
    {
        if (segmentIndex < 0) return null;

        var probe = await ProbeVideoAsync(fullPath, sizeBytes, lastWriteTicks, ct);
        if (probe is null) return null;

        var normQuality = NormalizeQuality(quality);
        var (segCount, durations) = ComputeSegmentLayout(probe.DurationSeconds, SegmentDurationSeconds);
        if (segmentIndex >= segCount) return null;

        if (triggerPrefetchNext)
        {
            TriggerBackgroundPrefetch(
                fullPath,
                sizeBytes,
                lastWriteTicks,
                probe,
                normQuality,
                startSegmentIndex: segmentIndex + 1,
                count: 3);
        }

        return await EnsureSegmentEncodedAsync(
            fullPath,
            sizeBytes,
            lastWriteTicks,
            probe,
            segmentIndex,
            durations[segmentIndex],
            normQuality,
            isPrefetch: false,
            ct);
    }

    public void TriggerBackgroundPrefetch(
        string fullPath,
        long sizeBytes,
        long lastWriteTicks,
        VideoProbeInfo probe,
        string quality,
        int startSegmentIndex,
        int count = 3)
    {
        if (_disposed || string.IsNullOrWhiteSpace(FfmpegPath)) return;

        var normQuality = NormalizeQuality(quality);
        var (segCount, durations) = ComputeSegmentLayout(probe.DurationSeconds, SegmentDurationSeconds);
        var videoHash = ComputeVideoCacheHash(fullPath, sizeBytes, lastWriteTicks, normQuality);

        for (var offset = 0; offset < count; offset++)
        {
            var idx = startSegmentIndex + offset;
            if (idx < 0 || idx >= segCount) break;

            var finalPath = GetSegmentDiskPath(videoHash, idx);
            if (IsValidCachedSegment(finalPath)) continue;

            var inflightKey = $"{videoHash}/{idx:D5}";
            if (_inflightSegments.ContainsKey(inflightKey)) continue;

            var capturedIdx = idx;
            var capturedDur = durations[idx];
            var staggerMs = offset * 15;
            _ = Task.Run(async () =>
            {
                try
                {
                    if (staggerMs > 0)
                    {
                        await Task.Delay(staggerMs, _disposeCts.Token);
                    }
                    await EnsureSegmentEncodedAsync(
                        fullPath,
                        sizeBytes,
                        lastWriteTicks,
                        probe,
                        capturedIdx,
                        capturedDur,
                        normQuality,
                        isPrefetch: true,
                        _disposeCts.Token);
                }
                catch { }
            }, CancellationToken.None);
        }
    }

    private async Task<string?> EnsureSegmentEncodedAsync(
        string fullPath,
        long sizeBytes,
        long lastWriteTicks,
        VideoProbeInfo probe,
        int segmentIndex,
        double segmentDuration,
        string normQuality,
        bool isPrefetch,
        CancellationToken ct)
    {
        var videoHash = ComputeVideoCacheHash(fullPath, sizeBytes, lastWriteTicks, normQuality);
        var finalPath = GetSegmentDiskPath(videoHash, segmentIndex);
        if (IsValidCachedSegment(finalPath))
        {
            TouchFileLruBestEffort(finalPath);
            return finalPath;
        }

        var inflightKey = $"{videoHash}/{segmentIndex:D5}";
        var task = _inflightSegments.GetOrAdd(
            inflightKey,
            _ => EncodeSegmentCoreAsync(
                inflightKey,
                fullPath,
                finalPath,
                probe,
                segmentIndex,
                segmentDuration,
                normQuality,
                isPrefetch));

        return await task.WaitAsync(ct);
    }

    private async Task<string?> EncodeSegmentCoreAsync(
        string inflightKey,
        string fullPath,
        string finalPath,
        VideoProbeInfo probe,
        int segmentIndex,
        double segmentDuration,
        string normQuality,
        bool isPrefetch)
    {
        var gate = isPrefetch ? _prefetchEncodeGate : _foregroundEncodeGate;
        var acquired = false;
        try
        {
            await gate.WaitAsync(_disposeCts.Token);
            acquired = true;

            if (IsValidCachedSegment(finalPath))
            {
                TouchFileLruBestEffort(finalPath);
                return finalPath;
            }

            if (string.IsNullOrWhiteSpace(FfmpegPath) || !File.Exists(fullPath))
            {
                return null;
            }

            var dir = Path.GetDirectoryName(finalPath)!;
            Directory.CreateDirectory(dir);

            var primaryEncoder = await GetActiveEncoderAsync(_disposeCts.Token);
            var ok = await RunFfmpegSegmentAsync(
                fullPath,
                finalPath,
                probe,
                segmentIndex,
                segmentDuration,
                normQuality,
                primaryEncoder);

            // Automatic fallback to software libx264 ultrafast if HW encoder rejects an exotic source format
            if (!ok &&
                !ShouldUseFastRemux(probe, normQuality) &&
                !string.Equals(primaryEncoder, "libx264", StringComparison.OrdinalIgnoreCase))
            {
                ok = await RunFfmpegSegmentAsync(
                    fullPath,
                    finalPath,
                    probe,
                    segmentIndex,
                    segmentDuration,
                    normQuality,
                    "libx264");
            }

            if (!ok || !IsValidCachedSegment(finalPath))
            {
                return null;
            }

            MaybeScheduleCacheCleanup();
            return finalPath;
        }
        catch
        {
            return null;
        }
        finally
        {
            if (acquired)
            {
                try { gate.Release(); } catch { }
            }
            _inflightSegments.TryRemove(inflightKey, out _);
        }
    }

    private async Task<bool> RunFfmpegSegmentAsync(
        string fullPath,
        string finalPath,
        VideoProbeInfo probe,
        int segmentIndex,
        double segmentDuration,
        string normQuality,
        string encoder)
    {
        var tmpPath = finalPath + "." + Guid.NewGuid().ToString("N")[..8] + ".tmp.ts";
        try
        {
            var args = BuildSegmentFfmpegArguments(
                fullPath,
                tmpPath,
                probe,
                segmentIndex,
                segmentDuration,
                normQuality,
                encoder);

            using var proc = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = FfmpegPath!,
                    Arguments = args,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                }
            };

            proc.Start();
            var stderrTask = proc.StandardError.ReadToEndAsync();
            var stdoutTask = proc.StandardOutput.ReadToEndAsync();

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(_disposeCts.Token);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(25));
            try
            {
                await proc.WaitForExitAsync(timeoutCts.Token);
            }
            catch
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return false;
            }

            _ = await stderrTask;
            _ = await stdoutTask;

            if (proc.ExitCode != 0 || !IsValidCachedSegment(tmpPath))
            {
                return false;
            }

            File.Move(tmpPath, finalPath, overwrite: true);
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            try
            {
                if (File.Exists(tmpPath)) File.Delete(tmpPath);
            }
            catch { }
        }
    }

    public static string BuildSegmentFfmpegArguments(
        string fullPath,
        string outputPath,
        VideoProbeInfo probe,
        int segmentIndex,
        double segmentDuration,
        string quality,
        string encoder)
    {
        var normQuality = NormalizeQuality(quality);
        var startSec = segmentIndex * (double)SegmentDurationSeconds;
        var safeDur = Math.Max(0.1, segmentDuration);
        var startStr = startSec.ToString("F3", CultureInfo.InvariantCulture);
        var durStr = safeDur.ToString("F3", CultureInfo.InvariantCulture);

        var audioMap = probe.HasAudio ? "-map 0:a:0?" : "-an";

        // Smart bypass: lightweight <=720p H.264 MP4 requested at 720p uses fast remux (-c:v copy)
        if (ShouldUseFastRemux(probe, normQuality))
        {
            var remuxAudio = !probe.HasAudio
                ? string.Empty
                : string.Equals(probe.AudioCodec, "aac", StringComparison.OrdinalIgnoreCase)
                    ? "-c:a copy"
                    : "-c:a aac -b:a 128k -ac 2 -ar 48000";

            return $"-hide_banner -loglevel error -y -ss {startStr} -i \"{fullPath}\" -t {durStr} " +
                   $"-map 0:v:0 {audioMap} -c:v copy -bsf:v h264_mp4toannexb {remuxAudio} " +
                   $"-f mpegts -muxdelay 0 -muxpreload 0 -output_ts_offset {startStr} \"{outputPath}\"";
        }

        var is1080 = normQuality == "1080p";
        var targetHeight = is1080 ? 1080 : 720;
        var vBitrate = is1080 ? "5500k" : "2800k";
        var vMaxRate = is1080 ? "7000k" : "3600k";
        var vBufSize = is1080 ? "11000k" : "5600k";

        // Never upscale smaller sources, and keep both dimensions even for yuv420p/HW encoders.
        var scaleFilter = $"scale=-2:'trunc(min(ih,{targetHeight})/2)*2'";

        var videoEncoderArgs = encoder switch
        {
            "h264_nvenc" => $"-c:v h264_nvenc -preset p1 -tune ll -rc vbr -cq 23 -b:v {vBitrate} -maxrate {vMaxRate} -bufsize {vBufSize} -g 60",
            "h264_qsv" => $"-c:v h264_qsv -preset veryfast -global_quality 23 -b:v {vBitrate} -maxrate {vMaxRate} -bufsize {vBufSize} -g 60",
            _ => $"-c:v libx264 -preset ultrafast -crf 23 -maxrate {vMaxRate} -bufsize {vBufSize} -g 60 -sc_threshold 0"
        };

        var audioArgs = probe.HasAudio
            ? "-c:a aac -b:a 128k -ac 2 -ar 48000"
            : string.Empty;

        return $"-hide_banner -loglevel error -y -ss {startStr} -i \"{fullPath}\" -t {durStr} " +
               $"-map 0:v:0 {audioMap} -vf \"{scaleFilter}\" -pix_fmt yuv420p {videoEncoderArgs} {audioArgs} " +
               $"-f mpegts -muxdelay 0 -muxpreload 0 -output_ts_offset {startStr} \"{outputPath}\"";
    }

    private void MaybeScheduleCacheCleanup()
    {
        var nowTicks = DateTimeOffset.UtcNow.UtcTicks;
        var lastTicks = Interlocked.Read(ref _lastCleanupTicksUtc);
        if (nowTicks - lastTicks < CleanupThrottleInterval.Ticks)
        {
            return;
        }
        if (Interlocked.CompareExchange(ref _cleanupRunning, 1, 0) != 0)
        {
            return;
        }

        Interlocked.Exchange(ref _lastCleanupTicksUtc, nowTicks);
        _ = Task.Run(() =>
        {
            try
            {
                CleanupCache();
            }
            catch { }
            finally
            {
                Interlocked.Exchange(ref _cleanupRunning, 0);
            }
        });
    }

    /// <summary>
    /// Enforces stale-age eviction and LRU disk cap (~1.5 GB default) on the HLS segment cache directory.
    /// </summary>
    public CacheCleanupReport CleanupCache(DateTimeOffset? utcNowOverride = null)
    {
        if (!Directory.Exists(_cacheDir))
        {
            return new CacheCleanupReport(0, 0, 0);
        }

        var now = utcNowOverride ?? DateTimeOffset.UtcNow;
        var deletedFiles = 0;
        long freedBytes = 0;
        var survivors = new List<(string FullPath, long Length, DateTime LastWriteUtc)>();

        IEnumerable<FileInfo> allFiles;
        try
        {
            allFiles = new DirectoryInfo(_cacheDir).EnumerateFiles("*", SearchOption.AllDirectories);
        }
        catch
        {
            return new CacheCleanupReport(0, 0, 0);
        }

        foreach (var fi in allFiles)
        {
            try
            {
                var age = now.UtcDateTime - fi.LastWriteTimeUtc;
                if (fi.Name.EndsWith(".tmp.ts", StringComparison.OrdinalIgnoreCase))
                {
                    if (age > TimeSpan.FromMinutes(5))
                    {
                        var len = fi.Length;
                        fi.Delete();
                        deletedFiles++;
                        freedBytes += len;
                    }
                    continue;
                }

                if (age > _maxCacheAge)
                {
                    var len = fi.Length;
                    fi.Delete();
                    deletedFiles++;
                    freedBytes += len;
                }
                else
                {
                    survivors.Add((fi.FullName, fi.Length, fi.LastWriteTimeUtc));
                }
            }
            catch { }
        }

        long totalBytes = survivors.Sum(s => s.Length);
        if (totalBytes > _maxCacheBytes)
        {
            var targetBytes = (long)(_maxCacheBytes * 0.85);
            foreach (var item in survivors.OrderBy(s => s.LastWriteUtc))
            {
                if (totalBytes <= targetBytes) break;
                try
                {
                    File.Delete(item.FullPath);
                    deletedFiles++;
                    freedBytes += item.Length;
                    totalBytes -= item.Length;
                }
                catch { }
            }
        }

        // Remove empty video subdirectories
        try
        {
            foreach (var dir in Directory.EnumerateDirectories(_cacheDir))
            {
                try
                {
                    if (!Directory.EnumerateFileSystemEntries(dir).Any())
                    {
                        Directory.Delete(dir, recursive: false);
                    }
                }
                catch { }
            }
        }
        catch { }

        return new CacheCleanupReport(deletedFiles, freedBytes, Math.Max(0, totalBytes));
    }

    private string GetSegmentDiskPath(string videoHash, int segmentIndex) =>
        Path.Combine(_cacheDir, videoHash, $"seg_{segmentIndex:D5}.ts");

    private static string BuildMediaKey(string fullPath, long sizeBytes, long lastWriteTicks) =>
        $"{fullPath}|{sizeBytes}|{lastWriteTicks}";

    private static string ComputeVideoCacheHash(string fullPath, long sizeBytes, long lastWriteTicks, string normQuality)
    {
        var raw = $"{fullPath}|{sizeBytes}|{lastWriteTicks}|{normQuality}";
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(raw))).ToLowerInvariant()[..24];
    }

    private static bool IsValidCachedSegment(string path)
    {
        try
        {
            if (!File.Exists(path)) return false;
            return new FileInfo(path).Length > 0;
        }
        catch
        {
            return false;
        }
    }

    private static void TouchFileLruBestEffort(string path)
    {
        try
        {
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow);
        }
        catch { }
    }

    public static string ProbeBestHardwareEncoder(string? ffmpegPath)
    {
        if (string.IsNullOrWhiteSpace(ffmpegPath) || !File.Exists(ffmpegPath))
        {
            return "libx264";
        }

        var candidates = new (string Name, string ExtraArgs)[]
        {
            ("h264_nvenc", "-preset p1"),
            ("h264_qsv", "-preset veryfast")
        };

        foreach (var (name, extraArgs) in candidates)
        {
            if (TestEncoderWorks(ffmpegPath, name, extraArgs))
            {
                return name;
            }
        }

        return "libx264";
    }

    private static bool TestEncoderWorks(string ffmpegPath, string encoder, string extraArgs)
    {
        try
        {
            using var proc = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = ffmpegPath,
                    Arguments = $"-hide_banner -loglevel error -f lavfi -i color=c=black:s=256x144:d=0.1 -frames:v 1 -pix_fmt yuv420p -c:v {encoder} {extraArgs} -f null -",
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                }
            };
            proc.Start();
            if (!proc.WaitForExit(3500))
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return false;
            }
            return proc.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    public static string? ResolveExecutablePath(string exeName, string? siblingHintPath = null)
    {
        if (!string.IsNullOrWhiteSpace(siblingHintPath))
        {
            try
            {
                var dir = Path.GetDirectoryName(siblingHintPath);
                if (!string.IsNullOrWhiteSpace(dir))
                {
                    var sibling = Path.Combine(dir, exeName);
                    if (File.Exists(sibling)) return sibling;
                }
            }
            catch { }
        }

        if (exeName.Equals("ffmpeg.exe", StringComparison.OrdinalIgnoreCase))
        {
            var viaQsv = IntelQsvStreamRunner.ResolveFfmpegFullPath();
            if (!string.IsNullOrWhiteSpace(viaQsv) && File.Exists(viaQsv)) return viaQsv;
        }

        try
        {
            using var p = Process.Start(new ProcessStartInfo
            {
                FileName = "where.exe",
                Arguments = exeName,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            });
            if (p is not null)
            {
                var line = p.StandardOutput.ReadLine()?.Trim();
                p.WaitForExit(1500);
                if (!string.IsNullOrWhiteSpace(line) && File.Exists(line))
                {
                    return line;
                }
            }
        }
        catch { }

        var fallbackCandidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, exeName),
            Path.Combine(@"C:\ffmpeg\bin", exeName),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WinGet", "Links", exeName)
        };
        foreach (var candidate in fallbackCandidates)
        {
            if (File.Exists(candidate)) return candidate;
        }

        try
        {
            var wingetPkgs = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Microsoft",
                "WinGet",
                "Packages");
            if (Directory.Exists(wingetPkgs))
            {
                foreach (var pkgDir in Directory.EnumerateDirectories(wingetPkgs, "*FFmpeg*"))
                {
                    var found = Directory.EnumerateFiles(pkgDir, exeName, SearchOption.AllDirectories).FirstOrDefault();
                    if (!string.IsNullOrWhiteSpace(found)) return found;
                }
            }
        }
        catch { }

        return null;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try { _disposeCts.Cancel(); } catch { }
        _disposeCts.Dispose();
        _foregroundEncodeGate.Dispose();
        _prefetchEncodeGate.Dispose();
    }
}
