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

    public IReadOnlyList<SharedFileInfo> ListFiles()
    {
        if (!Directory.Exists(SharedFolderPath))
        {
            return Array.Empty<SharedFileInfo>();
        }

        return new DirectoryInfo(SharedFolderPath)
            .EnumerateFiles()
            .Where(f => !f.Name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(50)
            .Select(f => new SharedFileInfo(
                f.Name,
                f.Length,
                new DateTimeOffset(f.LastWriteTimeUtc, TimeSpan.Zero)))
            .ToList();
    }

    public async Task<SharedFileInfo> SaveIncomingFileAsync(string? rawFileName, Stream contentStream, CancellationToken ct = default)
    {
        EnsureFolderExists();
        var safeName = SanitizeFileName(rawFileName);
        var finalPath = GetUniqueTargetPath(safeName);
        var tempPath = finalPath + ".tmp";

        try
        {
            await using (var fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                await contentStream.CopyToAsync(fs, ct);
            }

            File.Move(tempPath, finalPath, overwrite: false);
            var info = new FileInfo(finalPath);
            return new SharedFileInfo(
                info.Name,
                info.Length,
                new DateTimeOffset(info.LastWriteTimeUtc, TimeSpan.Zero));
        }
        catch
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            throw;
        }
    }

    public string? ResolveExistingFilePath(string? rawFileName)
    {
        if (string.IsNullOrWhiteSpace(rawFileName)) return null;
        var safeName = SanitizeFileName(rawFileName);
        if (!string.Equals(safeName, rawFileName.Trim(), StringComparison.Ordinal))
        {
            // Reject any path traversal attempt outright on download.
            return null;
        }

        var fullRoot = Path.GetFullPath(SharedFolderPath);
        var fullTarget = Path.GetFullPath(Path.Combine(fullRoot, safeName));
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

    private string GetUniqueTargetPath(string safeName)
    {
        var candidate = Path.Combine(SharedFolderPath, safeName);
        if (!File.Exists(candidate)) return candidate;

        var stem = Path.GetFileNameWithoutExtension(safeName);
        var ext = Path.GetExtension(safeName);
        for (int i = 1; i <= 999; i++)
        {
            var next = Path.Combine(SharedFolderPath, $"{stem} ({i}){ext}");
            if (!File.Exists(next)) return next;
        }

        return Path.Combine(SharedFolderPath, $"{stem}_{Guid.NewGuid().ToString("N")[..6]}{ext}");
    }
}
