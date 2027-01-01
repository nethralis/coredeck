using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Security.Cryptography;
using System.Text;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record BrowsePageResult(
    bool Ok,
    string CurrentPath,
    IReadOnlyList<BrowseEntryInfo> Entries,
    int TotalCount,
    int Offset,
    int Limit,
    bool HasMore,
    string? Error);

public sealed record BrowseRootInfo(
    string Id,
    string Label,
    string Path,
    bool Exists);

public sealed record BrowseEntryInfo(
    string Name,
    string RelativePath,
    bool IsDirectory,
    long SizeBytes,
    DateTimeOffset ModifiedAtUtc,
    string MimeType,
    string Category,
    string? StreamUrlPath = null,
    string? HlsPlaylistPath = null,
    string? SubtitleUrlPath = null,
    bool IsDirectFriendly = false);

public sealed record PhotoPreviewResult(
    byte[] Bytes,
    string ContentType,
    bool BypassedResize);

public sealed record EphemeralStreamEntry(
    string FullPath,
    string ContentType,
    string FileName,
    long SizeBytes,
    DateTimeOffset ExpiresAtUtc,
    long LastWriteTicks = 0);

/// <summary>
/// Safe PC folder browser exposing user personal folders (Videos, Music, Pictures, Documents, Downloads, Desktop, CoreDeck)
/// with strict system-directory blocking, canonical path-traversal defense, symlink escape protection,
/// and short-lived 256-bit ephemeral tokens for HTTP Range video streaming.
/// </summary>
public sealed class FileBrowserService
{
    private static readonly TimeSpan StreamTokenTtl = TimeSpan.FromMinutes(30);
    private static readonly TimeSpan ListingCacheTtl = TimeSpan.FromSeconds(20);
    private const int MaxListEntries = 500;
    private const int MaxSearchEntries = 160;
    private const int MaxMemThumbs = 220;
    private const int MaxMemPreviews = 48;
    private const int MaxCachedFolders = 64;
    public const int DefaultThumbSizePx = 240;
    public const int DefaultPreviewMaxWidthPx = 1440;
    public const int DefaultPreviewQuality = 80;
    public const long PhotoBypassThresholdBytes = 600L * 1024; // 600 KB

    private static readonly string[] BlockedTopLevelDirectoryNames =
    {
        "Windows",
        "Program Files",
        "Program Files (x86)",
        "ProgramData",
        "System32",
        "SysWOW64",
        "$Recycle.Bin",
        "Recovery",
        "System Volume Information",
        "Boot",
        "PerfLogs"
    };

    private static readonly string[] BlockedSpecialDirectories = BuildBlockedSpecialDirectories();

    private readonly Dictionary<string, (string Label, string FullPath)> _roots;
    private readonly VideoHlsTranscodeService? _hlsTranscoder;
    private readonly ConcurrentDictionary<string, EphemeralStreamEntry> _streamTokens = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, string> _pathToToken = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, (DateTimeOffset CachedAtUtc, string CurrentPath, IReadOnlyList<BrowseEntryInfo> AllEntries)> _listingCache = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, byte[]> _thumbMemCache = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, PhotoPreviewResult> _previewMemCache = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim _videoThumbGate = new(2, 2);

    public VideoHlsTranscodeService? HlsTranscoder => _hlsTranscoder;
    private readonly string _thumbCacheDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Qove",
        "thumbs");
    private readonly string _previewCacheDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Qove",
        "previews");

    private static string[] BuildBlockedSpecialDirectories()
    {
        var dirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        void TryAdd(string? p)
        {
            if (string.IsNullOrWhiteSpace(p)) return;
            try
            {
                var full = Path.GetFullPath(p).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                if (!string.IsNullOrWhiteSpace(full)) dirs.Add(full);
            }
            catch { }
        }

        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.Windows));
        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.System));
        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.SystemX86));
        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles));
        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86));
        TryAdd(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData));

        var sysDrive = Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.Windows));
        if (!string.IsNullOrWhiteSpace(sysDrive))
        {
            foreach (var name in BlockedTopLevelDirectoryNames)
            {
                TryAdd(Path.Combine(sysDrive, name));
            }
        }
        return dirs.ToArray();
    }

    /// <summary>
    /// Returns true if the given full path points to a drive root or any blocked Windows system directory
    /// (Windows, Program Files, Program Files (x86), ProgramData, System32, SysWOW64, $Recycle.Bin, Recovery).
    /// </summary>
    public static bool IsBlockedSystemPath(string? candidatePath)
    {
        if (string.IsNullOrWhiteSpace(candidatePath)) return true;
        if (candidatePath.Contains('\0')) return true;

        string full;
        try
        {
            full = Path.GetFullPath(candidatePath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch
        {
            return true;
        }

        if (string.IsNullOrWhiteSpace(full)) return true;

        // Block bare drive root (e.g. "C:" or "C:\") and UNC shares
        if (full.StartsWith(@"\\", StringComparison.Ordinal)) return true;
        var root = Path.GetPathRoot(full)?.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!string.IsNullOrEmpty(root) && full.Equals(root, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        foreach (var blocked in BlockedSpecialDirectories)
        {
            if (full.Equals(blocked, StringComparison.OrdinalIgnoreCase) ||
                full.StartsWith(blocked + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        // Also block drive-relative system folder names on ANY drive (e.g. D:\Windows, E:\$Recycle.Bin, etc.)
        if (!string.IsNullOrEmpty(root))
        {
            var relFromRoot = full.Length > root.Length + 1
                ? full[(root.Length + 1)..]
                : string.Empty;
            var firstSeg = relFromRoot.Split(new[] { Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar }, StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
            if (!string.IsNullOrEmpty(firstSeg))
            {
                foreach (var name in BlockedTopLevelDirectoryNames)
                {
                    if (firstSeg.Equals(name, StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
            }
        }

        // Block System32 / SysWOW64 / $Recycle.Bin anywhere in path segments
        var segments = full.Split(new[] { Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar }, StringSplitOptions.RemoveEmptyEntries);
        foreach (var seg in segments)
        {
            if (seg.Equals("System32", StringComparison.OrdinalIgnoreCase) ||
                seg.Equals("SysWOW64", StringComparison.OrdinalIgnoreCase) ||
                seg.Equals("$Recycle.Bin", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    public FileBrowserService(
        Dictionary<string, (string Label, string FullPath)>? customRoots = null,
        VideoHlsTranscodeService? hlsTranscoder = null)
    {
        _hlsTranscoder = hlsTranscoder;
        if (customRoots is not null)
        {
            _roots = new Dictionary<string, (string Label, string FullPath)>(StringComparer.OrdinalIgnoreCase);
            foreach (var kv in customRoots)
            {
                if (!IsBlockedSystemPath(kv.Value.FullPath))
                {
                    _roots[kv.Key] = (kv.Value.Label, Path.GetFullPath(kv.Value.FullPath));
                }
            }
            return;
        }

        var userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var videos = Environment.GetFolderPath(Environment.SpecialFolder.MyVideos);
        if (string.IsNullOrWhiteSpace(videos)) videos = Path.Combine(userProfile, "Videos");
        var music = Environment.GetFolderPath(Environment.SpecialFolder.MyMusic);
        if (string.IsNullOrWhiteSpace(music)) music = Path.Combine(userProfile, "Music");
        var pictures = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        if (string.IsNullOrWhiteSpace(pictures)) pictures = Path.Combine(userProfile, "Pictures");
        var documents = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
        if (string.IsNullOrWhiteSpace(documents)) documents = Path.Combine(userProfile, "Documents");
        var downloads = Path.Combine(userProfile, "Downloads");
        var desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        if (string.IsNullOrWhiteSpace(desktop)) desktop = Path.Combine(userProfile, "Desktop");
        var coreDeck = Path.Combine(downloads, "CoreDeck");

        _roots = new Dictionary<string, (string Label, string FullPath)>(StringComparer.OrdinalIgnoreCase)
        {
            ["videos"] = ("Videos", Path.GetFullPath(videos)),
            ["music"] = ("Music", Path.GetFullPath(music)),
            ["pictures"] = ("Pictures", Path.GetFullPath(pictures)),
            ["documents"] = ("Documents", Path.GetFullPath(documents)),
            ["downloads"] = ("Downloads", Path.GetFullPath(downloads)),
            ["desktop"] = ("Desktop", Path.GetFullPath(desktop)),
            ["coredeck"] = ("CoreDeck", Path.GetFullPath(coreDeck)),
        };
    }

    public IReadOnlyList<BrowseRootInfo> ListRoots()
    {
        return _roots.Select(kv => new BrowseRootInfo(
            kv.Key,
            kv.Value.Label,
            kv.Value.FullPath,
            Directory.Exists(kv.Value.FullPath)))
            .ToList();
    }

    /// <summary>
    /// Resolves a relative path strictly inside one of the whitelisted roots.
    /// Rejects path traversal (`..`), absolute paths, alternate streams (`:`), and symlink escapes.
    /// </summary>
    public string? ResolveSafePath(string? rootId, string? relativePath, out string? rootFullPath)
    {
        rootFullPath = null;
        if (string.IsNullOrWhiteSpace(rootId)) return null;
        if (!_roots.TryGetValue(rootId.Trim(), out var root)) return null;

        rootFullPath = Path.GetFullPath(root.FullPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (IsBlockedSystemPath(rootFullPath)) return null;

        var rawRel = (relativePath ?? string.Empty).Trim();
        if (rawRel.Contains('\0') || rawRel.Contains(':') || rawRel.StartsWith(@"\\", StringComparison.Ordinal))
        {
            return null;
        }

        var rel = rawRel.Replace('\\', '/').TrimStart('/');
        if (string.IsNullOrEmpty(rel))
        {
            return rootFullPath;
        }

        var segments = rel.Split('/', StringSplitOptions.RemoveEmptyEntries);
        foreach (var seg in segments)
        {
            if (seg is "." or "..") return null;
        }

        try
        {
            var combined = Path.GetFullPath(Path.Combine(rootFullPath, Path.Combine(segments)));
            var prefix = rootFullPath + Path.DirectorySeparatorChar;
            if (!combined.Equals(rootFullPath, StringComparison.OrdinalIgnoreCase) &&
                !combined.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }
            if (IsBlockedSystemPath(combined)) return null;

            // Defend against symlinks/junctions escaping the root or targeting blocked system paths
            if (File.Exists(combined))
            {
                var target = new FileInfo(combined).ResolveLinkTarget(returnFinalTarget: true);
                if (target is not null)
                {
                    var targetFull = Path.GetFullPath(target.FullName);
                    if (IsBlockedSystemPath(targetFull) ||
                        (!targetFull.Equals(rootFullPath, StringComparison.OrdinalIgnoreCase) &&
                         !targetFull.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)))
                    {
                        return null;
                    }
                }
            }
            else if (Directory.Exists(combined))
            {
                var target = new DirectoryInfo(combined).ResolveLinkTarget(returnFinalTarget: true);
                if (target is not null)
                {
                    var targetFull = Path.GetFullPath(target.FullName);
                    if (IsBlockedSystemPath(targetFull) ||
                        (!targetFull.Equals(rootFullPath, StringComparison.OrdinalIgnoreCase) &&
                         !targetFull.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)))
                    {
                        return null;
                    }
                }
            }

            return combined;
        }
        catch
        {
            return null;
        }
    }

    public (bool Ok, string CurrentPath, IReadOnlyList<BrowseEntryInfo> Entries, string? Error) Browse(
        string? rootId,
        string? relativePath = null,
        string? query = null)
    {
        var page = BrowsePaged(rootId, relativePath, query, offset: 0, limit: 200, bypassCache: true);
        return (page.Ok, page.CurrentPath, page.Entries, page.Error);
    }

    public BrowsePageResult BrowsePaged(
        string? rootId,
        string? relativePath = null,
        string? query = null,
        int offset = 0,
        int limit = 40,
        bool bypassCache = false)
    {
        var safeOffset = Math.Max(0, offset);
        var safeLimit = Math.Clamp(limit, 10, 200);
        var fullDir = ResolveSafePath(rootId, relativePath, out var rootFull);
        if (fullDir is null || rootFull is null)
        {
            return new BrowsePageResult(false, string.Empty, Array.Empty<BrowseEntryInfo>(), 0, safeOffset, safeLimit, false,
                "Folder tidak ada dalam whitelist atau path tidak valid.");
        }

        if (!Directory.Exists(fullDir))
        {
            if (string.Equals(rootId?.Trim(), "coredeck", StringComparison.OrdinalIgnoreCase))
            {
                try { Directory.CreateDirectory(fullDir); } catch { }
            }
            if (!Directory.Exists(fullDir))
            {
                return new BrowsePageResult(false, string.Empty, Array.Empty<BrowseEntryInfo>(), 0, safeOffset, safeLimit, false,
                    "Folder tidak ditemukan.");
            }
        }

        var currentRel = GetRelativeUnixPath(rootFull, fullDir);
        var cleanQuery = (query ?? string.Empty).Trim();
        var cacheKey = $"{rootId?.Trim()}|{currentRel}|{cleanQuery}";
        var now = DateTimeOffset.UtcNow;

        IReadOnlyList<BrowseEntryInfo> allEntries;
        if (!bypassCache &&
            _listingCache.TryGetValue(cacheKey, out var cached) &&
            now - cached.CachedAtUtc <= ListingCacheTtl)
        {
            allEntries = cached.AllEntries;
        }
        else
        {
            try
            {
                if (_listingCache.Count >= MaxCachedFolders)
                {
                    foreach (var kv in _listingCache)
                    {
                        if (now - kv.Value.CachedAtUtc > ListingCacheTtl)
                        {
                            _listingCache.TryRemove(kv.Key, out _);
                        }
                    }
                    if (_listingCache.Count >= MaxCachedFolders)
                    {
                        _listingCache.Clear();
                    }
                }
                allEntries = string.IsNullOrEmpty(cleanQuery)
                    ? ListDirectoryDirect(fullDir, rootFull)
                    : SearchDirectory(fullDir, rootFull, cleanQuery);
                _listingCache[cacheKey] = (now, currentRel, allEntries);
            }
            catch (Exception ex)
            {
                return new BrowsePageResult(false, currentRel, Array.Empty<BrowseEntryInfo>(), 0, safeOffset, safeLimit, false,
                    $"Gagal membaca folder: {ex.Message}");
            }
        }

        var slice = allEntries
            .Skip(safeOffset)
            .Take(safeLimit)
            .Select(e => AttachStreamUrlIfVideo(e, rootFull))
            .ToList();
        var hasMore = safeOffset + slice.Count < allEntries.Count;
        return new BrowsePageResult(true, currentRel, slice, allEntries.Count, safeOffset, safeLimit, hasMore, null);
    }

    public async Task<byte[]?> GetOrGenerateThumbnailAsync(
        string? rootId,
        string? relativePath,
        int maxSize = DefaultThumbSizePx,
        CancellationToken ct = default)
    {
        var fullPath = ResolveSafePath(rootId, relativePath, out _);
        if (fullPath is null || !File.Exists(fullPath)) return null;

        var cat = GetCategory(fullPath);
        if (cat is not ("image" or "video")) return null;

        FileInfo fi;
        try { fi = new FileInfo(fullPath); } catch { return null; }

        var keyRaw = $"{fullPath}|{fi.Length}|{fi.LastWriteTimeUtc.Ticks}|{maxSize}";
        var keyHash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(keyRaw))).ToLowerInvariant()[..24];

        if (_thumbMemCache.TryGetValue(keyHash, out var memBytes))
        {
            return memBytes;
        }

        var diskPath = Path.Combine(_thumbCacheDir, keyHash + ".jpg");
        if (File.Exists(diskPath))
        {
            try
            {
                var diskBytes = await File.ReadAllBytesAsync(diskPath, ct);
                CacheThumbInMemory(keyHash, diskBytes);
                return diskBytes;
            }
            catch { }
        }

        byte[]? generated = cat == "image"
            ? GenerateImageThumbnail(fullPath, Math.Clamp(maxSize, 80, 320))
            : await GenerateVideoThumbnailAsync(fullPath, Math.Clamp(maxSize, 80, 320), ct);

        if (generated is { Length: > 0 })
        {
            CacheThumbInMemory(keyHash, generated);
            try
            {
                Directory.CreateDirectory(_thumbCacheDir);
                await File.WriteAllBytesAsync(diskPath, generated, ct);
            }
            catch { }
        }
        return generated;
    }

    /// <summary>
    /// Serves a photo preview:
    /// - For lightweight photos (&lt; 600 KB in .jpg/.jpeg/.png/.webp), bypasses resize completely (0ms PC CPU)
    ///   and returns the original raw bytes with accurate MIME type.
    /// - For larger photos (&gt;= 600 KB), generates and caches a fast Bilinear/HighSpeed JPEG preview
    ///   (default max 1440px, quality 80) under %LOCALAPPDATA%\Qove\previews.
    /// </summary>
    public async Task<PhotoPreviewResult?> GetOrGeneratePreviewResultAsync(
        string? rootId,
        string? relativePath,
        int maxSize = DefaultPreviewMaxWidthPx,
        int quality = DefaultPreviewQuality,
        CancellationToken ct = default)
    {
        var fullPath = ResolveSafePath(rootId, relativePath, out _);
        if (fullPath is null || !File.Exists(fullPath)) return null;

        if (!string.Equals(GetCategory(fullPath), "image", StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        FileInfo fi;
        try { fi = new FileInfo(fullPath); } catch { return null; }

        var ext = Path.GetExtension(fullPath).ToLowerInvariant();
        if (fi.Length > 0 &&
            fi.Length < PhotoBypassThresholdBytes &&
            ext is ".jpg" or ".jpeg" or ".png" or ".webp")
        {
            var bypassKey = $"raw|{fullPath}|{fi.Length}|{fi.LastWriteTimeUtc.Ticks}";
            if (_previewMemCache.TryGetValue(bypassKey, out var cachedRaw))
            {
                return cachedRaw;
            }

            try
            {
                var rawBytes = await File.ReadAllBytesAsync(fullPath, ct);
                if (rawBytes.Length == 0) return null;
                var rawResult = new PhotoPreviewResult(rawBytes, GetMimeType(fullPath), BypassedResize: true);
                CachePreviewInMemory(bypassKey, rawResult);
                return rawResult;
            }
            catch
            {
                return null;
            }
        }

        var clampedMax = Math.Clamp(maxSize, 640, 2560);
        var clampedQuality = Math.Clamp(quality, 60, 92);
        var keyRaw = $"{fullPath}|{fi.Length}|{fi.LastWriteTimeUtc.Ticks}|{clampedMax}|{clampedQuality}";
        var keyHash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(keyRaw))).ToLowerInvariant()[..24];

        if (_previewMemCache.TryGetValue(keyHash, out var memResult))
        {
            return memResult;
        }

        var diskPath = Path.Combine(_previewCacheDir, keyHash + ".jpg");
        if (File.Exists(diskPath))
        {
            try
            {
                var diskBytes = await File.ReadAllBytesAsync(diskPath, ct);
                if (diskBytes.Length > 0)
                {
                    var diskResult = new PhotoPreviewResult(diskBytes, "image/jpeg", BypassedResize: false);
                    CachePreviewInMemory(keyHash, diskResult);
                    return diskResult;
                }
            }
            catch { }
        }

        var generated = await Task.Run(() => GenerateResizedJpeg(fullPath, clampedMax, clampedQuality), ct);
        if (generated is { Length: > 0 })
        {
            var result = new PhotoPreviewResult(generated, "image/jpeg", BypassedResize: false);
            CachePreviewInMemory(keyHash, result);
            try
            {
                Directory.CreateDirectory(_previewCacheDir);
                var tmpPath = diskPath + "." + Guid.NewGuid().ToString("N")[..8] + ".tmp";
                await File.WriteAllBytesAsync(tmpPath, generated, ct);
                File.Move(tmpPath, diskPath, overwrite: true);
            }
            catch { }
            return result;
        }

        // Fallback if GDI+ cannot decode (e.g., large .webp): serve original bytes with accurate MIME type.
        try
        {
            var fallbackBytes = await File.ReadAllBytesAsync(fullPath, ct);
            if (fallbackBytes.Length > 0)
            {
                return new PhotoPreviewResult(fallbackBytes, GetMimeType(fullPath), BypassedResize: true);
            }
        }
        catch { }

        return null;
    }

    public async Task<byte[]?> GetOrGeneratePreviewAsync(
        string? rootId,
        string? relativePath,
        int maxSize = DefaultPreviewMaxWidthPx,
        int quality = DefaultPreviewQuality,
        CancellationToken ct = default)
    {
        var result = await GetOrGeneratePreviewResultAsync(rootId, relativePath, maxSize, quality, ct);
        return result?.Bytes;
    }

    private void CachePreviewInMemory(string key, PhotoPreviewResult result)
    {
        if (_previewMemCache.Count >= MaxMemPreviews)
        {
            _previewMemCache.Clear();
        }
        _previewMemCache[key] = result;
    }

    private void CacheThumbInMemory(string key, byte[] bytes)
    {
        if (_thumbMemCache.Count >= MaxMemThumbs)
        {
            _thumbMemCache.Clear();
        }
        _thumbMemCache[key] = bytes;
    }

    private static byte[]? GenerateImageThumbnail(string fullPath, int maxSize)
        => GenerateResizedJpeg(fullPath, maxSize, quality: 72);

    private static void ApplyExifOrientation(Image img)
    {
        const int exifOrientationId = 0x0112;
        try
        {
            if (!img.PropertyIdList.Contains(exifOrientationId)) return;
            var prop = img.GetPropertyItem(exifOrientationId);
            if (prop?.Value is null || prop.Value.Length < 2) return;
            int orientation = BitConverter.ToUInt16(prop.Value, 0);
            var flip = orientation switch
            {
                2 => RotateFlipType.RotateNoneFlipX,
                3 => RotateFlipType.Rotate180FlipNone,
                4 => RotateFlipType.Rotate180FlipX,
                5 => RotateFlipType.Rotate90FlipX,
                6 => RotateFlipType.Rotate90FlipNone,
                7 => RotateFlipType.Rotate270FlipX,
                8 => RotateFlipType.Rotate270FlipNone,
                _ => RotateFlipType.RotateNoneFlipNone
            };
            if (flip != RotateFlipType.RotateNoneFlipNone)
            {
                img.RotateFlip(flip);
            }
        }
        catch { }
    }

    private static byte[]? GenerateResizedJpeg(string fullPath, int maxSize, int quality)
    {
        try
        {
            using var fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var src = Image.FromStream(fs, useEmbeddedColorManagement: false, validateImageData: false);
            ApplyExifOrientation(src);

            int w = src.Width;
            int h = src.Height;
            if (w <= 0 || h <= 0) return null;

            double scale = Math.Min(1.0, (double)maxSize / Math.Max(w, h));
            int dstW = Math.Max(1, (int)Math.Round(w * scale));
            int dstH = Math.Max(1, (int)Math.Round(h * scale));

            using var bmp = new Bitmap(dstW, dstH, PixelFormat.Format24bppRgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.CompositingQuality = CompositingQuality.HighSpeed;
                g.InterpolationMode = InterpolationMode.Bilinear;
                g.SmoothingMode = SmoothingMode.HighSpeed;
                g.PixelOffsetMode = PixelOffsetMode.Default;
                g.DrawImage(src, 0, 0, dstW, dstH);
            }

            using var ms = new MemoryStream();
            var jpegCodec = ImageCodecInfo.GetImageEncoders().FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
            if (jpegCodec is not null)
            {
                using var ep = new EncoderParameters(1);
                ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)quality);
                bmp.Save(ms, jpegCodec, ep);
            }
            else
            {
                bmp.Save(ms, ImageFormat.Jpeg);
            }
            return ms.ToArray();
        }
        catch
        {
            return null;
        }
    }

    private async Task<byte[]?> GenerateVideoThumbnailAsync(string fullPath, int maxSize, CancellationToken ct)
    {
        var ffmpeg = IntelQsvStreamRunner.ResolveFfmpegFullPath();
        if (string.IsNullOrWhiteSpace(ffmpeg)) return null;

        await _videoThumbGate.WaitAsync(ct);
        var tmpOut = Path.Combine(Path.GetTempPath(), $"cd_vthumb_{Guid.NewGuid():N}.jpg");
        try
        {
            foreach (var seek in new[] { "00:00:01", "00:00:00" })
            {
                try { if (File.Exists(tmpOut)) File.Delete(tmpOut); } catch { }
                using var proc = new Process
                {
                    StartInfo = new ProcessStartInfo
                    {
                        FileName = ffmpeg,
                        Arguments = $"-hide_banner -loglevel error -y -ss {seek} -i \"{fullPath}\" -frames:v 1 -vf \"scale='min({maxSize},iw)':-2\" -q:v 6 \"{tmpOut}\"",
                        UseShellExecute = false,
                        CreateNoWindow = true,
                        RedirectStandardError = true,
                        RedirectStandardOutput = true
                    }
                };
                proc.Start();
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(5));
                try
                {
                    await proc.WaitForExitAsync(tCts.Token);
                }
                catch
                {
                    try { proc.Kill(entireProcessTree: true); } catch { }
                }

                if (File.Exists(tmpOut) && new FileInfo(tmpOut).Length > 0)
                {
                    return await File.ReadAllBytesAsync(tmpOut, ct);
                }
            }
            return null;
        }
        catch
        {
            return null;
        }
        finally
        {
            try { if (File.Exists(tmpOut)) File.Delete(tmpOut); } catch { }
            _videoThumbGate.Release();
        }
    }

    private BrowseEntryInfo AttachStreamUrlIfVideo(BrowseEntryInfo entry, string rootFull)
    {
        if (entry.IsDirectory || !string.Equals(entry.Category, "video", StringComparison.OrdinalIgnoreCase))
        {
            return entry;
        }
        try
        {
            var relOs = entry.RelativePath.Replace('/', Path.DirectorySeparatorChar);
            var fullPath = Path.GetFullPath(Path.Combine(rootFull, relOs));
            var created = GetOrCreateStreamTokenForPath(fullPath, entry.Name, entry.MimeType, entry.SizeBytes, entry.ModifiedAtUtc.UtcTicks);
            if (created is null) return entry;
            var token = created.Value.Token;
            var safeUrlFile = Uri.EscapeDataString(entry.Name);
            var hasSubtitle = VideoHlsTranscodeService.FindSidecarSubtitle(fullPath) is not null;
            var isDirectFriendly = _hlsTranscoder is not null
                ? _hlsTranscoder.GetFastDirectFriendlyHint(fullPath, entry.SizeBytes, entry.ModifiedAtUtc.UtcTicks)
                : VideoHlsTranscodeService.EvaluateFastDirectFriendlyHeuristic(fullPath, entry.SizeBytes);

            return entry with
            {
                StreamUrlPath = $"/api/v1/files/stream/{token}/{safeUrlFile}",
                HlsPlaylistPath = $"/api/v1/files/hls/{token}/index.m3u8",
                SubtitleUrlPath = hasSubtitle ? $"/api/v1/files/subtitle/{token}" : null,
                IsDirectFriendly = isDirectFriendly
            };
        }
        catch
        {
            return entry;
        }
    }

    private (string Token, EphemeralStreamEntry Entry)? GetOrCreateStreamTokenForPath(
        string fullPath,
        string fileName,
        string mime,
        long sizeBytes,
        long lastWriteTicks)
    {
        var now = DateTimeOffset.UtcNow;
        if (_pathToToken.TryGetValue(fullPath, out var existingToken) &&
            _streamTokens.TryGetValue(existingToken, out var existingEntry) &&
            existingEntry.ExpiresAtUtc > now.AddMinutes(10) &&
            existingEntry.SizeBytes == sizeBytes &&
            existingEntry.LastWriteTicks == lastWriteTicks)
        {
            return (existingToken, existingEntry);
        }

        if (_streamTokens.Count > 512)
        {
            CleanupExpiredTokens();
        }

        var token = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
        var entry = new EphemeralStreamEntry(
            fullPath,
            mime,
            fileName,
            sizeBytes,
            now.Add(StreamTokenTtl),
            lastWriteTicks);

        _streamTokens[token] = entry;
        _pathToToken[fullPath] = token;
        return (token, entry);
    }

    public (string Token, EphemeralStreamEntry Entry)? CreateStreamToken(string? rootId, string? relativePath)
    {
        var fullPath = ResolveSafePath(rootId, relativePath, out _);
        if (fullPath is null || !File.Exists(fullPath)) return null;

        CleanupExpiredTokens();
        var info = new FileInfo(fullPath);
        var mime = GetMimeType(info.Name);
        return GetOrCreateStreamTokenForPath(info.FullName, info.Name, mime, info.Length, info.LastWriteTimeUtc.Ticks);
    }

    public EphemeralStreamEntry? ValidateStreamToken(string? token)
    {
        if (string.IsNullOrWhiteSpace(token) || token.Length != 64) return null;
        if (!_streamTokens.TryGetValue(token, out var entry)) return null;
        if (entry.ExpiresAtUtc < DateTimeOffset.UtcNow || !File.Exists(entry.FullPath))
        {
            _streamTokens.TryRemove(token, out _);
            _pathToToken.TryRemove(entry.FullPath, out _);
            return null;
        }
        return entry;
    }

    private void CleanupExpiredTokens()
    {
        var now = DateTimeOffset.UtcNow;
        foreach (var kv in _streamTokens)
        {
            if (kv.Value.ExpiresAtUtc < now)
            {
                _streamTokens.TryRemove(kv.Key, out _);
                _pathToToken.TryRemove(kv.Value.FullPath, out _);
            }
        }
    }

    private static IReadOnlyList<BrowseEntryInfo> ListDirectoryDirect(string fullDir, string rootFull)
    {
        var dirInfo = new DirectoryInfo(fullDir);
        var result = new List<BrowseEntryInfo>();

        foreach (var d in dirInfo.EnumerateDirectories().OrderBy(d => d.Name, StringComparer.OrdinalIgnoreCase))
        {
            if ((d.Attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0) continue;
            result.Add(new BrowseEntryInfo(
                d.Name,
                GetRelativeUnixPath(rootFull, d.FullName),
                IsDirectory: true,
                SizeBytes: 0,
                ModifiedAtUtc: new DateTimeOffset(d.LastWriteTimeUtc, TimeSpan.Zero),
                MimeType: "inode/directory",
                Category: "folder"));
            if (result.Count >= MaxListEntries) return result;
        }

        foreach (var f in dirInfo.EnumerateFiles().OrderByDescending(f => f.LastWriteTimeUtc))
        {
            if ((f.Attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0) continue;
            if (f.Name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase)) continue;
            result.Add(ToFileEntry(f, rootFull));
            if (result.Count >= MaxListEntries) break;
        }

        return result;
    }

    private static IReadOnlyList<BrowseEntryInfo> SearchDirectory(string startDir, string rootFull, string query)
    {
        var matches = new List<BrowseEntryInfo>();
        var queue = new Queue<(string Dir, int Depth)>();
        queue.Enqueue((startDir, 0));

        while (queue.Count > 0 && matches.Count < MaxSearchEntries)
        {
            var (curDir, depth) = queue.Dequeue();
            DirectoryInfo di;
            try { di = new DirectoryInfo(curDir); } catch { continue; }

            IEnumerable<DirectoryInfo> subDirs;
            try { subDirs = di.EnumerateDirectories(); } catch { continue; }

            foreach (var d in subDirs)
            {
                if ((d.Attributes & (FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint)) != 0) continue;
                if (d.Name.Contains(query, StringComparison.OrdinalIgnoreCase))
                {
                    matches.Add(new BrowseEntryInfo(
                        d.Name,
                        GetRelativeUnixPath(rootFull, d.FullName),
                        true,
                        0,
                        new DateTimeOffset(d.LastWriteTimeUtc, TimeSpan.Zero),
                        "inode/directory",
                        "folder"));
                    if (matches.Count >= MaxSearchEntries) break;
                }
                if (depth < 2)
                {
                    queue.Enqueue((d.FullName, depth + 1));
                }
            }

            if (matches.Count >= MaxSearchEntries) break;

            IEnumerable<FileInfo> files;
            try { files = di.EnumerateFiles(); } catch { continue; }

            foreach (var f in files)
            {
                if ((f.Attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0) continue;
                if (f.Name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase)) continue;
                if (f.Name.Contains(query, StringComparison.OrdinalIgnoreCase))
                {
                    matches.Add(ToFileEntry(f, rootFull));
                    if (matches.Count >= MaxSearchEntries) break;
                }
            }
        }

        return matches
            .OrderByDescending(e => e.IsDirectory)
            .ThenByDescending(e => e.ModifiedAtUtc)
            .ToList();
    }

    private static BrowseEntryInfo ToFileEntry(FileInfo f, string rootFull)
    {
        var mime = GetMimeType(f.Name);
        var cat = GetCategory(f.Name);
        return new BrowseEntryInfo(
            f.Name,
            GetRelativeUnixPath(rootFull, f.FullName),
            IsDirectory: false,
            SizeBytes: f.Length,
            ModifiedAtUtc: new DateTimeOffset(f.LastWriteTimeUtc, TimeSpan.Zero),
            MimeType: mime,
            Category: cat);
    }

    private static string GetRelativeUnixPath(string rootFull, string targetFull)
    {
        var rel = Path.GetRelativePath(rootFull, targetFull).Replace('\\', '/');
        return rel == "." ? string.Empty : rel;
    }

    public static string GetCategory(string fileName)
    {
        var ext = Path.GetExtension(fileName).ToLowerInvariant();
        return ext switch
        {
            ".mp4" or ".mkv" or ".webm" or ".mov" or ".avi" or ".m4v" or ".m2ts" or ".mts" or ".3gp" or ".flv" or ".wmv" => "video",
            ".jpg" or ".jpeg" or ".png" or ".webp" or ".gif" or ".bmp" => "image",
            ".pdf" or ".txt" or ".md" or ".json" or ".log" or ".csv" or ".xml" or ".yaml" or ".yml" or ".ini" or ".cs" or ".dart" or ".py" or ".js" or ".ts" or ".html" or ".css" => "document",
            ".mp3" or ".wav" or ".flac" or ".m4a" or ".ogg" or ".aac" => "audio",
            ".zip" or ".rar" or ".7z" or ".tar" or ".gz" => "archive",
            _ => "other"
        };
    }

    public static string GetMimeType(string fileName)
    {
        var ext = Path.GetExtension(fileName).ToLowerInvariant();
        return ext switch
        {
            ".mp4" or ".m4v" => "video/mp4",
            ".webm" => "video/webm",
            ".mkv" => "video/x-matroska",
            ".mov" => "video/quicktime",
            ".avi" => "video/x-msvideo",
            ".ts" => "video/mp2t",
            ".3gp" => "video/3gpp",
            ".flv" => "video/x-flv",
            ".wmv" => "video/x-ms-wmv",
            ".jpg" or ".jpeg" => "image/jpeg",
            ".png" => "image/png",
            ".webp" => "image/webp",
            ".gif" => "image/gif",
            ".bmp" => "image/bmp",
            ".pdf" => "application/pdf",
            ".txt" or ".log" or ".ini" or ".cs" or ".dart" or ".py" => "text/plain; charset=utf-8",
            ".md" => "text/markdown; charset=utf-8",
            ".json" => "application/json; charset=utf-8",
            ".csv" => "text/csv; charset=utf-8",
            ".xml" => "application/xml; charset=utf-8",
            ".srt" => "application/x-subrip; charset=utf-8",
            ".vtt" => "text/vtt; charset=utf-8",
            ".mp3" => "audio/mpeg",
            ".wav" => "audio/wav",
            ".m4a" => "audio/mp4",
            ".ogg" => "audio/ogg",
            ".zip" => "application/zip",
            _ => "application/octet-stream"
        };
    }
}
