using System.Diagnostics;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace CoreDeck.Agent.Core.Update;

public sealed record ReleaseUpdateInfo(
    string TagName,
    string NormalizedVersion,
    string DownloadUrl,
    string AssetName,
    string? ExpectedSha256,
    string? Sha256AssetUrl,
    string ReleaseUrl,
    string? ReleaseNotes,
    bool IsNewerThanCurrent);

public sealed record UpdateApplyResult(
    bool Success,
    string Message,
    bool Sha256Verified = false);

/// <summary>
/// Lightweight, zero-dependency GitHub Releases self-updater for CoreDeck Windows Agent.
/// - Queries latest release from nethralis/coredeck
/// - Verifies SHA-256 (from GitHub asset digest, companion .sha256 asset, or release notes)
/// - Extracts to temp staging directory and launches a clean detached PowerShell helper that
///   waits for the current Agent PID to exit, replaces files safely, restarts CoreDeck.Agent.exe,
///   and cleans up temporary files.
/// </summary>
public sealed class SelfUpdaterService
{
    public const string DefaultRepoOwner = "nethralis";
    public const string DefaultRepoName = "coredeck";
    public const string ExpectedWindowsAssetName = "CoreDeck-Windows-x64.zip";

    private static readonly Regex Sha256HexRegex = new(@"\b([a-fA-F0-9]{64})\b", RegexOptions.Compiled);

    private readonly HttpClient _http;
    private readonly string _currentVersion;
    private readonly string _repoOwner;
    private readonly string _repoName;

    public SelfUpdaterService(
        string currentVersion,
        HttpClient? httpClient = null,
        string repoOwner = DefaultRepoOwner,
        string repoName = DefaultRepoName)
    {
        _currentVersion = NormalizeVersionString(currentVersion);
        _repoOwner = repoOwner;
        _repoName = repoName;
        _http = httpClient ?? CreateDefaultHttpClient(_currentVersion);
    }

    private static HttpClient CreateDefaultHttpClient(string version)
    {
        var client = new HttpClient { Timeout = TimeSpan.FromSeconds(25) };
        client.DefaultRequestHeaders.UserAgent.ParseAdd($"CoreDeck-Agent/{version}");
        client.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
        return client;
    }

    public static string NormalizeVersionString(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "0.0.0";
        var cleaned = raw.Trim();
        if (cleaned.StartsWith("v", StringComparison.OrdinalIgnoreCase))
        {
            cleaned = cleaned[1..];
        }
        var plusIdx = cleaned.IndexOf('+');
        if (plusIdx > 0) cleaned = cleaned[..plusIdx];
        var dashIdx = cleaned.IndexOf('-');
        if (dashIdx > 0) cleaned = cleaned[..dashIdx];
        return cleaned;
    }

    /// <summary>
    /// Compares two SemVer strings (e.g. "v0.6.0" vs "0.5.4"). Returns > 0 if left > right.
    /// </summary>
    public static int CompareVersions(string? left, string? right)
    {
        var lParts = ParseVersionParts(left);
        var rParts = ParseVersionParts(right);
        for (int i = 0; i < 3; i++)
        {
            var cmp = lParts[i].CompareTo(rParts[i]);
            if (cmp != 0) return cmp;
        }
        return 0;
    }

    private static int[] ParseVersionParts(string? raw)
    {
        var norm = NormalizeVersionString(raw);
        var tokens = norm.Split('.', StringSplitOptions.RemoveEmptyEntries);
        var parts = new int[3];
        for (int i = 0; i < Math.Min(3, tokens.Length); i++)
        {
            int.TryParse(tokens[i], out parts[i]);
        }
        return parts;
    }

    /// <summary>
    /// Parses a GitHub Releases API JSON payload and extracts Windows ZIP URL and SHA-256 metadata.
    /// </summary>
    public static ReleaseUpdateInfo? ParseReleaseJson(string json, string currentVersion)
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;

        var tag = root.TryGetProperty("tag_name", out var tagEl) ? tagEl.GetString() : null;
        if (string.IsNullOrWhiteSpace(tag)) return null;

        var htmlUrl = root.TryGetProperty("html_url", out var urlEl)
            ? urlEl.GetString() ?? $"https://github.com/{DefaultRepoOwner}/{DefaultRepoName}/releases/tag/{tag}"
            : $"https://github.com/{DefaultRepoOwner}/{DefaultRepoName}/releases/tag/{tag}";
        var body = root.TryGetProperty("body", out var bodyEl) ? bodyEl.GetString() : null;

        string? zipUrl = null;
        string? zipName = null;
        string? expectedSha = null;
        string? shaAssetUrl = null;

        if (root.TryGetProperty("assets", out var assetsEl) && assetsEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var asset in assetsEl.EnumerateArray())
            {
                var name = asset.TryGetProperty("name", out var nameEl) ? nameEl.GetString() ?? string.Empty : string.Empty;
                var dl = asset.TryGetProperty("browser_download_url", out var dlEl) ? dlEl.GetString() : null;
                if (string.IsNullOrWhiteSpace(dl)) continue;

                if (string.Equals(name, ExpectedWindowsAssetName, StringComparison.OrdinalIgnoreCase) ||
                    (zipUrl is null && name.Contains("Windows", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)))
                {
                    zipUrl = dl;
                    zipName = name;

                    // GitHub REST API v2025+ exposes asset.digest as "sha256:<64-hex>"
                    if (asset.TryGetProperty("digest", out var digestEl))
                    {
                        var digest = digestEl.GetString();
                        expectedSha ??= ExtractSha256FromText(digest);
                    }
                }
                else if (name.Equals($"{ExpectedWindowsAssetName}.sha256", StringComparison.OrdinalIgnoreCase) ||
                         name.Equals("SHA256SUMS.txt", StringComparison.OrdinalIgnoreCase) ||
                         (name.Contains("Windows", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".sha256", StringComparison.OrdinalIgnoreCase)))
                {
                    shaAssetUrl = dl;
                }
            }
        }

        if (string.IsNullOrWhiteSpace(zipUrl) || string.IsNullOrWhiteSpace(zipName))
        {
            return null;
        }

        if (expectedSha is null && !string.IsNullOrWhiteSpace(body))
        {
            expectedSha = ExtractSha256ForAssetFromBody(body, zipName);
        }

        var normalized = NormalizeVersionString(tag);
        var isNewer = CompareVersions(normalized, currentVersion) > 0;

        return new ReleaseUpdateInfo(
            TagName: tag,
            NormalizedVersion: normalized,
            DownloadUrl: zipUrl,
            AssetName: zipName,
            ExpectedSha256: expectedSha,
            Sha256AssetUrl: shaAssetUrl,
            ReleaseUrl: htmlUrl,
            ReleaseNotes: body,
            IsNewerThanCurrent: isNewer);
    }

    public static string? ExtractSha256FromText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var match = Sha256HexRegex.Match(text);
        return match.Success ? match.Groups[1].Value.ToLowerInvariant() : null;
    }

    public static string? ExtractSha256ForAssetFromBody(string body, string assetName)
    {
        foreach (var line in body.Split('\n'))
        {
            if (line.Contains(assetName, StringComparison.OrdinalIgnoreCase) ||
                line.Contains("sha256", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("sha-256", StringComparison.OrdinalIgnoreCase))
            {
                var found = ExtractSha256FromText(line);
                if (found is not null) return found;
            }
        }
        return null;
    }

    public static string ComputeFileSha256(string filePath)
    {
        using var stream = File.OpenRead(filePath);
        var hash = SHA256.HashData(stream);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static bool VerifyFileSha256(string filePath, string expectedHex)
    {
        var normalizedExpected = ExtractSha256FromText(expectedHex);
        if (normalizedExpected is null) return false;
        var actual = ComputeFileSha256(filePath);
        return string.Equals(actual, normalizedExpected, StringComparison.OrdinalIgnoreCase);
    }

    public async Task<ReleaseUpdateInfo?> CheckLatestReleaseAsync(CancellationToken ct = default)
    {
        var apiUrl = $"https://api.github.com/repos/{_repoOwner}/{_repoName}/releases/latest";
        using var response = await _http.GetAsync(apiUrl, ct);
        if (!response.IsSuccessStatusCode)
        {
            throw new HttpRequestException($"GitHub API returned {(int)response.StatusCode}");
        }

        var json = await response.Content.ReadAsStringAsync(ct);
        var info = ParseReleaseJson(json, _currentVersion);
        if (info is null) return null;

        // If release has a companion .sha256 / SHA256SUMS.txt asset and digest wasn't already parsed, fetch it now
        if (info.ExpectedSha256 is null && !string.IsNullOrWhiteSpace(info.Sha256AssetUrl))
        {
            try
            {
                var shaText = await _http.GetStringAsync(info.Sha256AssetUrl, ct);
                var extracted = ExtractSha256ForAssetFromBody(shaText, info.AssetName) ?? ExtractSha256FromText(shaText);
                if (extracted is not null)
                {
                    info = info with { ExpectedSha256 = extracted };
                }
            }
            catch
            {
                // Keep proceeding safely if optional checksum sidecar fails to download.
            }
        }

        return info;
    }

    /// <summary>
    /// Downloads the release ZIP, verifies SHA-256 if available, extracts to a staging folder,
    /// writes a self-cleaning PowerShell updater script, and launches it detached so the caller
    /// can exit cleanly and be replaced + restarted automatically.
    /// </summary>
    public async Task<UpdateApplyResult> DownloadAndStageUpdateAsync(
        ReleaseUpdateInfo release,
        string? installDirOverride = null,
        CancellationToken ct = default)
    {
        var installDir = string.IsNullOrWhiteSpace(installDirOverride)
            ? AppContext.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            : installDirOverride.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

        var stagingRoot = Path.Combine(
            Path.GetTempPath(),
            $"CoreDeck-Update-{release.NormalizedVersion}-{Guid.NewGuid():N}");
        var zipPath = Path.Combine(stagingRoot, release.AssetName);
        var extractDir = Path.Combine(stagingRoot, "extracted");
        Directory.CreateDirectory(extractDir);

        try
        {
            using (var resp = await _http.GetAsync(release.DownloadUrl, HttpCompletionOption.ResponseHeadersRead, ct))
            {
                resp.EnsureSuccessStatusCode();
                await using var src = await resp.Content.ReadAsStreamAsync(ct);
                await using var dst = File.Create(zipPath);
                await src.CopyToAsync(dst, ct);
            }

            bool shaVerified = false;
            if (!string.IsNullOrWhiteSpace(release.ExpectedSha256))
            {
                if (!VerifyFileSha256(zipPath, release.ExpectedSha256))
                {
                    TryDeleteDirectory(stagingRoot);
                    return new UpdateApplyResult(
                        false,
                        "Verifikasi SHA-256 gagal! File update dibatalkan demi keamanan.");
                }
                shaVerified = true;
            }

            ZipFile.ExtractToDirectory(zipPath, extractDir, overwriteFiles: true);
            var stagedExe = Path.Combine(extractDir, "CoreDeck.Agent.exe");
            if (!File.Exists(stagedExe))
            {
                TryDeleteDirectory(stagingRoot);
                return new UpdateApplyResult(
                    false,
                    "Archive update tidak berisi CoreDeck.Agent.exe yang valid.");
            }

            var currentPid = Environment.ProcessId;
            var scriptPath = Path.Combine(stagingRoot, "apply-update.ps1");
            var scriptContent = BuildUpdaterPowerShellScript(
                targetPid: currentPid,
                sourceDir: extractDir,
                installDir: installDir,
                stagingRoot: stagingRoot);
            await File.WriteAllTextAsync(scriptPath, scriptContent, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), ct);

            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{scriptPath}\"",
                UseShellExecute = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            Process.Start(psi);

            return new UpdateApplyResult(
                true,
                shaVerified
                    ? $"Update v{release.NormalizedVersion} lolos verifikasi SHA-256. Agent akan restart otomatis..."
                    : $"Update v{release.NormalizedVersion} siap dipasang. Agent akan restart otomatis...",
                Sha256Verified: shaVerified);
        }
        catch (Exception ex)
        {
            TryDeleteDirectory(stagingRoot);
            return new UpdateApplyResult(false, $"Gagal menyiapkan update: {ex.Message}");
        }
    }

    public static string BuildUpdaterPowerShellScript(
        int targetPid,
        string sourceDir,
        string installDir,
        string stagingRoot)
    {
        static string EscapePs(string s) => s.Replace("'", "''");
        var src = EscapePs(sourceDir);
        var dst = EscapePs(installDir);
        var root = EscapePs(stagingRoot);

        return $$"""
            $ErrorActionPreference = 'SilentlyContinue'
            $targetPid = {{targetPid}}
            $src = '{{src}}'
            $dst = '{{dst}}'
            $stagingRoot = '{{root}}'

            # 1. Wait gracefully for the old CoreDeck.Agent process to close (up to 15s)
            for ($i = 0; $i -lt 60; $i++) {
              $proc = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
              if (-not $proc) { break }
              Start-Sleep -Milliseconds 250
            }
            $stillAlive = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
            if ($stillAlive) {
              Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
              Start-Sleep -Milliseconds 600
            }

            # 2. Replace files cleanly with retry for brief handle release
            if (-not (Test-Path $dst)) { New-Item -ItemType Directory -Path $dst -Force | Out-Null }
            for ($attempt = 1; $attempt -le 8; $attempt++) {
              $failed = $false
              try {
                Copy-Item -Path (Join-Path $src '*') -Destination $dst -Recurse -Force -ErrorAction Stop
              } catch {
                $failed = $true
              }
              if (-not $failed) { break }
              Start-Sleep -Milliseconds 500
            }

            # 3. Relaunch updated CoreDeck.Agent.exe
            $exe = Join-Path $dst 'CoreDeck.Agent.exe'
            if (Test-Path $exe) {
              Start-Process -FilePath $exe -WorkingDirectory $dst
            }

            # 4. Clean up temporary staging folder
            Start-Sleep -Seconds 2
            Remove-Item -Path $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
            """;
    }

    private static void TryDeleteDirectory(string path)
    {
        try
        {
            if (Directory.Exists(path)) Directory.Delete(path, recursive: true);
        }
        catch
        {
            // Ignore temp cleanup failures.
        }
    }
}
