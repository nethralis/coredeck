using System.Collections.Concurrent;
using System.Security.Cryptography;

namespace CoreDeck.Agent.Modules.ClipDrop;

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
    private static readonly TimeSpan StreamTokenTtl = TimeSpan.FromMinutes(15);
    private const int MaxListEntries = 200;
    private const int MaxSearchEntries = 120;

    private readonly Dictionary<string, (string Label, string FullPath)> _roots;
    private readonly ConcurrentDictionary<string, EphemeralStreamEntry> _streamTokens = new(StringComparer.Ordinal);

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
        var fullDir = ResolveSafePath(rootId, relativePath, out var rootFull);
        if (fullDir is null || rootFull is null)
        {
            return (false, string.Empty, Array.Empty<BrowseEntryInfo>(), "Folder tidak ada dalam whitelist atau path tidak valid.");
        }

        if (!Directory.Exists(fullDir))
        {
            if (string.Equals(rootId?.Trim(), "coredeck", StringComparison.OrdinalIgnoreCase))
            {
                try { Directory.CreateDirectory(fullDir); } catch { }
            }
            if (!Directory.Exists(fullDir))
            {
                return (false, string.Empty, Array.Empty<BrowseEntryInfo>(), "Folder tidak ditemukan.");
            }
        }

        var currentRel = GetRelativeUnixPath(rootFull, fullDir);
        var cleanQuery = (query ?? string.Empty).Trim();

        try
        {
            var entries = string.IsNullOrEmpty(cleanQuery)
                ? ListDirectoryDirect(fullDir, rootFull)
                : SearchDirectory(fullDir, rootFull, cleanQuery);

            return (true, currentRel, entries, null);
        }
        catch (Exception ex)
        {
            return (false, currentRel, Array.Empty<BrowseEntryInfo>(), $"Gagal membaca folder: {ex.Message}");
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
