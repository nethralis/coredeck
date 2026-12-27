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
    string Category);

public sealed record EphemeralStreamEntry(
    string FullPath,
    string ContentType,
    string FileName,
    long SizeBytes,
    DateTimeOffset ExpiresAtUtc);

/// <summary>
/// Strictly whitelisted PC folder browser (Downloads, Desktop, Documents, Pictures, CoreDeck)
/// with canonical path-traversal defense and short-lived 256-bit ephemeral tokens for HTTP Range video streaming.
/// </summary>
public sealed class FileBrowserService
{
    private static readonly TimeSpan StreamTokenTtl = TimeSpan.FromMinutes(30);
    private static readonly TimeSpan ListingCacheTtl = TimeSpan.FromSeconds(15);
    private const int MaxListEntries = 500;
    private const int MaxSearchEntries = 160;
    private const int MaxMemThumbs = 180;

    private readonly Dictionary<string, (string Label, string FullPath)> _roots;
    private readonly ConcurrentDictionary<string, EphemeralStreamEntry> _streamTokens = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, (DateTimeOffset CachedAtUtc, string CurrentPath, IReadOnlyList<BrowseEntryInfo> AllEntries)> _listingCache = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, byte[]> _thumbMemCache = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim _videoThumbGate = new(2, 2);
    private readonly string _thumbCacheDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "cache",
        "thumbs");

    public FileBrowserService(Dictionary<string, (string Label, string FullPath)>? customRoots = null)
    {
        if (customRoots is not null)
        {
            _roots = new Dictionary<string, (string Label, string FullPath)>(customRoots, StringComparer.OrdinalIgnoreCase);
            return;
        }

        var userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var downloads = Path.Combine(userProfile, "Downloads");
        var desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        var documents = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
        var pictures = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        var coreDeck = Path.Combine(downloads, "CoreDeck");

        _roots = new Dictionary<string, (string Label, string FullPath)>(StringComparer.OrdinalIgnoreCase)
        {
            ["downloads"] = ("Downloads", Path.GetFullPath(downloads)),
            ["desktop"] = ("Desktop", Path.GetFullPath(desktop)),
            ["documents"] = ("Documents", Path.GetFullPath(documents)),
            ["pictures"] = ("Pictures", Path.GetFullPath(pictures)),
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
        var rel = (relativePath ?? string.Empty).Replace('\\', '/').Trim().TrimStart('/');
        if (string.IsNullOrEmpty(rel))
        {
            return rootFullPath;
        }

        if (rel.Contains('\0') || rel.Contains(':')) return null;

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

        var slice = allEntries.Skip(safeOffset).Take(safeLimit).ToList();
        var hasMore = safeOffset + slice.Count < allEntries.Count;
        return new BrowsePageResult(true, currentRel, slice, allEntries.Count, safeOffset, safeLimit, hasMore, null);
    }

    public async Task<byte[]?> GetOrGenerateThumbnailAsync(
        string? rootId,
        string? relativePath,
        int maxSize = 160,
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

    private void CacheThumbInMemory(string key, byte[] bytes)
    {
        if (_thumbMemCache.Count >= MaxMemThumbs)
        {
            _thumbMemCache.Clear();
        }
        _thumbMemCache[key] = bytes;
    }

    private static byte[]? GenerateImageThumbnail(string fullPath, int maxSize)
    {
        try
        {
            using var src = Image.FromFile(fullPath);
            int w = src.Width;
            int h = src.Height;
            if (w <= 0 || h <= 0) return null;

            double scale = Math.Min(1.0, (double)maxSize / Math.Max(w, h));
            int dstW = Math.Max(1, (int)Math.Round(w * scale));
            int dstH = Math.Max(1, (int)Math.Round(h * scale));

            using var bmp = new Bitmap(dstW, dstH);
            using (var g = Graphics.FromImage(bmp))
            {
                g.CompositingQuality = CompositingQuality.HighSpeed;
                g.InterpolationMode = InterpolationMode.Bilinear;
                g.SmoothingMode = SmoothingMode.HighSpeed;
                g.DrawImage(src, 0, 0, dstW, dstH);
            }

            using var ms = new MemoryStream();
            var jpegCodec = ImageCodecInfo.GetImageEncoders().FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
            if (jpegCodec is not null)
            {
                using var ep = new EncoderParameters(1);
                ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 72L);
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

    public (string Token, EphemeralStreamEntry Entry)? CreateStreamToken(string? rootId, string? relativePath)
    {
        var fullPath = ResolveSafePath(rootId, relativePath, out _);
        if (fullPath is null || !File.Exists(fullPath)) return null;

        CleanupExpiredTokens();
        var info = new FileInfo(fullPath);
        var mime = GetMimeType(info.Name);
        var token = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
        var entry = new EphemeralStreamEntry(
            info.FullName,
            mime,
            info.Name,
            info.Length,
            DateTimeOffset.UtcNow.Add(StreamTokenTtl));

        _streamTokens[token] = entry;
        return (token, entry);
    }

    public EphemeralStreamEntry? ValidateStreamToken(string? token)
    {
        if (string.IsNullOrWhiteSpace(token) || token.Length != 64) return null;
        if (!_streamTokens.TryGetValue(token, out var entry)) return null;
        if (entry.ExpiresAtUtc < DateTimeOffset.UtcNow || !File.Exists(entry.FullPath))
        {
            _streamTokens.TryRemove(token, out _);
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
            ".mp4" or ".mkv" or ".webm" or ".mov" or ".avi" or ".m4v" => "video",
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
            ".mp3" => "audio/mpeg",
            ".wav" => "audio/wav",
            ".m4a" => "audio/mp4",
            ".ogg" => "audio/ogg",
            ".zip" => "application/zip",
            _ => "application/octet-stream"
        };
    }
}
