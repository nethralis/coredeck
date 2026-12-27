namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record SharedFileInfo(
    string Name,
    long SizeBytes,
    DateTimeOffset ModifiedAtUtc);

/// <summary>
/// Fast LAN/USB file transfer service scoped strictly to %USERPROFILE%\Downloads\CoreDeck
/// with path-traversal sanitization and non-destructive collision handling.
/// </summary>
public sealed class FileTransferService
{
    public const long MaxTransferFileBytes = 50 * 1024 * 1024; // 50 MB
    private static readonly char[] InvalidFileChars = Path.GetInvalidFileNameChars();

    public string SharedFolderPath { get; }

    public FileTransferService(string? folderPath = null)
    {
        SharedFolderPath = folderPath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            "Downloads",
            "CoreDeck");
    }

    public void EnsureFolderExists()
    {
        Directory.CreateDirectory(SharedFolderPath);
    }

    public static string SanitizeFileName(string? rawName)
    {
        if (string.IsNullOrWhiteSpace(rawName))
        {
            return $"file_{DateTimeOffset.UtcNow:yyyyMMdd_HHmmss}.bin";
        }

        // Strip any path separators (Windows or Unix) to eliminate path traversal.
        var stripped = rawName.Replace('\\', '/');
        var lastSlash = stripped.LastIndexOf('/');
        var baseName = lastSlash >= 0 ? stripped[(lastSlash + 1)..] : stripped;

        var cleanChars = baseName
            .Where(c => !InvalidFileChars.Contains(c) && !char.IsControl(c))
            .ToArray();
        var cleaned = new string(cleanChars).Trim().Trim('.');

        if (string.IsNullOrWhiteSpace(cleaned) || cleaned is "." or "..")
        {
            return $"file_{DateTimeOffset.UtcNow:yyyyMMdd_HHmmss}.bin";
        }

        if (cleaned.Length > 120)
        {
            var ext = Path.GetExtension(cleaned);
            var stem = Path.GetFileNameWithoutExtension(cleaned);
            var maxStem = Math.Max(1, 120 - ext.Length);
            cleaned = stem[..Math.Min(stem.Length, maxStem)] + ext;
        }

        return cleaned;
    }

    public static string? ResolveAutoSortSubfolder(string safeFileName, DateTimeOffset? timestampUtc = null)
    {
        var ext = Path.GetExtension(safeFileName).ToLowerInvariant();
        var lower = safeFileName.ToLowerInvariant();
        // Screenshots are ALWAYS stored flat directly inside Downloads\CoreDeck\ (no Screenshots/ subfolder).
        if ((ext is ".jpg" or ".jpeg" or ".png" or ".webp") &&
            (lower.Contains("screenshot") || lower.Contains("coredeck_screen") || lower.Contains("coredeck_allscreens") || lower.Contains("autoclip_")))
        {
            return null;
        }

        return ext switch
        {
            ".jpg" or ".jpeg" or ".png" or ".webp" or ".gif" or ".bmp" => "Images",
            ".pdf" or ".doc" or ".docx" or ".xls" or ".xlsx" or ".ppt" or ".pptx" or ".txt" or ".md" or ".csv" or ".json" or ".log" => "Documents",
            ".zip" or ".rar" or ".7z" or ".tar" or ".gz" => "Archives",
            _ => null
        };
    }

    public IReadOnlyList<SharedFileInfo> ListFiles()
    {
        if (!Directory.Exists(SharedFolderPath))
        {
            return Array.Empty<SharedFileInfo>();
        }

        var fullRoot = Path.GetFullPath(SharedFolderPath);
        return new DirectoryInfo(fullRoot)
            .EnumerateFiles("*", SearchOption.AllDirectories)
            .Where(f => !f.Name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(80)
            .Select(f => new SharedFileInfo(
                Path.GetRelativePath(fullRoot, f.FullName).Replace('\\', '/'),
                f.Length,
                new DateTimeOffset(f.LastWriteTimeUtc, TimeSpan.Zero)))
            .ToList();
    }

    public async Task<SharedFileInfo> SaveIncomingFileAsync(
        string? rawFileName,
        Stream contentStream,
        CancellationToken ct = default,
        bool autoSort = false)
    {
        EnsureFolderExists();
        var safeName = SanitizeFileName(rawFileName);
        var subFolder = autoSort ? ResolveAutoSortSubfolder(safeName) : null;
        var targetDir = string.IsNullOrEmpty(subFolder)
            ? SharedFolderPath
            : Path.Combine(SharedFolderPath, subFolder);
        Directory.CreateDirectory(targetDir);

        var finalPath = GetUniqueTargetPathInDir(targetDir, safeName);
        var tempPath = finalPath + ".tmp";

        try
        {
            await using (var fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                await contentStream.CopyToAsync(fs, ct);
            }

            File.Move(tempPath, finalPath, overwrite: false);
            var info = new FileInfo(finalPath);
            var relName = Path.GetRelativePath(Path.GetFullPath(SharedFolderPath), info.FullName).Replace('\\', '/');
            return new SharedFileInfo(
                relName,
                info.Length,
                new DateTimeOffset(info.LastWriteTimeUtc, TimeSpan.Zero));
        }
        catch
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            throw;
        }
    }

    public SharedFileInfo? ImportLocalFile(string sourcePath, bool autoSort = true)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || !File.Exists(sourcePath)) return null;
        EnsureFolderExists();
        var safeName = SanitizeFileName(Path.GetFileName(sourcePath));
        var subFolder = autoSort ? ResolveAutoSortSubfolder(safeName) : null;
        var targetDir = string.IsNullOrEmpty(subFolder)
            ? SharedFolderPath
            : Path.Combine(SharedFolderPath, subFolder);
        Directory.CreateDirectory(targetDir);

        var finalPath = GetUniqueTargetPathInDir(targetDir, safeName);
        File.Copy(sourcePath, finalPath, overwrite: false);
        var info = new FileInfo(finalPath);
        var relName = Path.GetRelativePath(Path.GetFullPath(SharedFolderPath), info.FullName).Replace('\\', '/');
        return new SharedFileInfo(relName, info.Length, new DateTimeOffset(info.LastWriteTimeUtc, TimeSpan.Zero));
    }

    public int CleanOldFiles(int maxAgeDays = 7)
    {
        if (!Directory.Exists(SharedFolderPath)) return 0;
        var cutoff = DateTime.UtcNow.AddDays(-Math.Max(1, maxAgeDays));
        int deleted = 0;
        try
        {
            foreach (var f in new DirectoryInfo(SharedFolderPath).EnumerateFiles("*", SearchOption.AllDirectories))
            {
                bool isTempOrDrop = f.Name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase) ||
                                    f.Name.StartsWith("AutoClip_", StringComparison.OrdinalIgnoreCase) ||
                                    f.Name.StartsWith("coredeck-screen-", StringComparison.OrdinalIgnoreCase);
                if (isTempOrDrop && f.LastWriteTimeUtc < cutoff)
                {
                    try
                    {
                        f.Delete();
                        deleted++;
                    }
                    catch { }
                }
            }
        }
        catch { }
        return deleted;
    }

    public string? ResolveExistingFilePath(string? rawFileName)
    {
        if (string.IsNullOrWhiteSpace(rawFileName)) return null;
        var trimmed = rawFileName.Trim().Replace('\\', '/');
        if (trimmed.Contains('\0') || trimmed.Contains(':') || trimmed.StartsWith('/')) return null;

        var segments = trimmed.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (segments.Length == 0) return null;

        foreach (var seg in segments)
        {
            if (seg is "." or "..") return null;
            if (!string.Equals(SanitizeFileName(seg), seg, StringComparison.Ordinal))
            {
                return null;
            }
        }

        var fullRoot = Path.GetFullPath(SharedFolderPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        var fullTarget = Path.GetFullPath(Path.Combine(fullRoot, Path.Combine(segments)));
        if (!fullTarget.StartsWith(fullRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        return File.Exists(fullTarget) ? fullTarget : null;
    }

    public bool DeleteFile(string? rawFileName)
    {
        var path = ResolveExistingFilePath(rawFileName);
        if (path is null) return false;
        try
        {
            File.Delete(path);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public int DeleteFiles(IEnumerable<string> rawFileNames)
    {
        int deleted = 0;
        foreach (var name in rawFileNames.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (DeleteFile(name)) deleted++;
        }
        return deleted;
    }

    private static string GetUniqueTargetPathInDir(string dir, string safeName)
    {
        var candidate = Path.Combine(dir, safeName);
        if (!File.Exists(candidate)) return candidate;

        var stem = Path.GetFileNameWithoutExtension(safeName);
        var ext = Path.GetExtension(safeName);
        for (int i = 1; i <= 999; i++)
        {
            var next = Path.Combine(dir, $"{stem} ({i}){ext}");
            if (!File.Exists(next)) return next;
        }

        return Path.Combine(dir, $"{stem}_{Guid.NewGuid().ToString("N")[..6]}{ext}");
    }
}
