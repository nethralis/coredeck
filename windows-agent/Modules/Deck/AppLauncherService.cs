using System.Diagnostics;
using System.Text;
using Microsoft.Win32;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record WhitelistedAppInfo(
    string Id,
    string DisplayName,
    string[] Aliases,
    string[] ProcessNames);

public sealed record DiscoveredAppInfo(
    string Id,
    string DisplayName,
    string LaunchPath,
    string Source);

public sealed record AppActionResult(
    bool Ok,
    string Action,
    string AppId,
    string DisplayName,
    string Message);

public sealed record WebSearchResult(
    bool Ok,
    string Engine,
    string? Url,
    string Message);

/// <summary>
/// Safe Windows application launcher & HTTPS web search helper.
/// Supports built-in well-known apps plus dynamic discovery of installed Windows applications
/// (Start Menu .lnk, Registry App Paths, %LOCALAPPDATA%\Programs, WindowsApps, PATH) with fuzzy matching,
/// guarded by a strict security denylist blocking destructive/shell tools and injection characters.
/// Zero arbitrary command execution and zero shell interpolation.
/// </summary>
public sealed class AppLauncherService
{
    private static readonly char[] ForbiddenShellChars =
    {
        '&', '|', ';', '`', '$', '>', '<', '\r', '\n', '\0', '"', '\'', '(', ')', '%', '^', '!'
    };

    private static readonly HashSet<string> DangerousAppDenylist = new(StringComparer.OrdinalIgnoreCase)
    {
        "cmd", "cmd.exe", "command", "command.com",
        "powershell", "powershell.exe", "powershell_ise", "powershell_ise.exe",
        "pwsh", "pwsh.exe",
        "regedit", "regedit.exe", "reg", "reg.exe", "regsvr32", "regsvr32.exe",
        "diskpart", "diskpart.exe",
        "format", "format.com", "format.exe",
        "bcdedit", "bcdedit.exe",
        "wscript", "wscript.exe",
        "cscript", "cscript.exe",
        "mshta", "mshta.exe",
        "rundll32", "rundll32.exe",
        "schtasks", "schtasks.exe",
        "sc", "sc.exe",
        "net", "net.exe", "net1", "net1.exe", "netsh", "netsh.exe",
        "taskkill", "taskkill.exe",
        "shutdown", "shutdown.exe",
        "wmic", "wmic.exe",
        "certutil", "certutil.exe",
        "bitsadmin", "bitsadmin.exe",
        "msiexec", "msiexec.exe",
        "vssadmin", "vssadmin.exe",
        "wbadmin", "wbadmin.exe",
        "fsutil", "fsutil.exe",
        "bootrec", "bootrec.exe",
        "sfc", "sfc.exe",
        "dism", "dism.exe",
        "takeown", "takeown.exe",
        "icacls", "icacls.exe",
        "cipher", "cipher.exe",
        "mmc", "mmc.exe",
        "bash", "bash.exe", "wsl", "wsl.exe"
    };

    private static readonly object DiscoveryGate = new();
    private static IReadOnlyList<DiscoveredAppInfo>? _cachedDiscoveredApps;
    private static DateTimeOffset _discoveredAtUtc = DateTimeOffset.MinValue;
    private static readonly TimeSpan DiscoveryCacheTtl = TimeSpan.FromMinutes(2);

    /// <summary>
    /// Returns true if the requested app name or target path is on the strict security denylist
    /// or contains shell injection / argument-smuggling characters.
    /// </summary>
    public static bool IsBlockedDangerousApp(string? rawNameOrPath)
    {
        if (string.IsNullOrWhiteSpace(rawNameOrPath)) return true;
        var clean = rawNameOrPath.Trim();
        if (clean.Length > 260) return true;
        if (clean.IndexOfAny(ForbiddenShellChars) >= 0) return true;
        if (clean.Any(char.IsControl)) return true;

        // Reject command-line flags / argument injection attempts (e.g. "cmd /c ...", "powershell -enc ...")
        var tokens = clean.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        foreach (var tok in tokens)
        {
            var t = tok.Trim().ToLowerInvariant();
            if (t.StartsWith('/') || t.StartsWith("--", StringComparison.Ordinal) ||
                t is "-c" or "-e" or "-enc" or "-encodedcommand" or "-command" or "-nop" or "-noprofile" or "-exec" or "-executionpolicy")
            {
                return true;
            }
            var baseTok = Path.GetFileNameWithoutExtension(t);
            if (DangerousAppDenylist.Contains(t) || DangerousAppDenylist.Contains(baseTok))
            {
                return true;
            }
        }

        // Also inspect filename if a full path was passed
        try
        {
            var fileName = Path.GetFileName(clean);
            var fileStem = Path.GetFileNameWithoutExtension(clean);
            if (DangerousAppDenylist.Contains(fileName) || DangerousAppDenylist.Contains(fileStem))
            {
                return true;
            }
        }
        catch
        {
            return true;
        }

        // Also block script extensions directly
        var ext = Path.GetExtension(clean).ToLowerInvariant();
        if (ext is ".bat" or ".cmd" or ".vbs" or ".vbe" or ".js" or ".jse" or ".wsf" or ".wsh" or ".ps1" or ".psm1" or ".hta" or ".scr" or ".pif" or ".com" or ".reg")
        {
            return true;
        }

        return false;
    }
    public static readonly IReadOnlyList<WhitelistedAppInfo> Whitelist = new[]
    {
        new WhitelistedAppInfo(
            "helium",
            "Helium Browser",
            new[] { "helium", "helium browser", "imput helium" },
            new[] { "helium", "chrome" }),
        new WhitelistedAppInfo(
            "chrome",
            "Google Chrome",
            new[] { "chrome", "google chrome", "krom" },
            new[] { "chrome" }),
        new WhitelistedAppInfo(
            "discord",
            "Discord",
            new[] { "discord", "dc", "diskord" },
            new[] { "discord", "discordptb", "discordcanary" }),
        new WhitelistedAppInfo(
            "spotify",
            "Spotify",
            new[] { "spotify", "musik", "music" },
            new[] { "spotify" }),
        new WhitelistedAppInfo(
            "vscode",
            "VS Code",
            new[] { "vscode", "vs code", "visual studio code", "code" },
            new[] { "code" }),
        new WhitelistedAppInfo(
            "antigravity",
            "Antigravity",
            new[] { "antigravity", "anti gravity", "agy" },
            new[] { "antigravity" }),
        new WhitelistedAppInfo(
            "explorer",
            "File Explorer",
            new[] { "explorer", "file explorer", "files", "folder" },
            new[] { "explorer" }),
        new WhitelistedAppInfo(
            "settings",
            "Windows Settings",
            new[] { "settings", "setting", "pengaturan", "windows settings" },
            new[] { "systemsettings" }),
        new WhitelistedAppInfo(
            "obs",
            "OBS Studio",
            new[] { "obs", "obs studio" },
            new[] { "obs64", "obs32" })
    };

    /// <summary>
    /// Distinguishes Helium Browser (whose Chromium executable is `imput\Helium\Application\chrome.exe`)
    /// strictly from Google Chrome (`Google\Chrome\Application\chrome.exe`).
    /// </summary>
    public static bool IsHeliumWindow(WindowItemInfo window)
    {
        if (string.Equals(window.ProcessName, "helium", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        if (!string.IsNullOrWhiteSpace(window.ExePath))
        {
            if (window.ExePath.Contains(@"\Helium\", StringComparison.OrdinalIgnoreCase) ||
                window.ExePath.Contains(@"/Helium/", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            if (window.ExePath.Contains(@"\Google\Chrome\", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
        }
        return !string.IsNullOrWhiteSpace(window.Title) &&
               (window.Title.EndsWith(" - Helium", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(window.Title, "Helium", StringComparison.OrdinalIgnoreCase));
    }

    public static bool MatchesWindow(WhitelistedAppInfo app, WindowItemInfo window)
    {
        if (string.Equals(app.Id, "helium", StringComparison.OrdinalIgnoreCase))
        {
            return IsHeliumWindow(window);
        }

        if (string.Equals(app.Id, "chrome", StringComparison.OrdinalIgnoreCase))
        {
            return string.Equals(window.ProcessName, "chrome", StringComparison.OrdinalIgnoreCase) &&
                   !IsHeliumWindow(window);
        }

        return app.ProcessNames.Any(p =>
            string.Equals(window.ProcessName, p, StringComparison.OrdinalIgnoreCase));
    }

    public static WhitelistedAppInfo? ResolveWhitelistedApp(string? rawName)
    {
        if (string.IsNullOrWhiteSpace(rawName) || IsBlockedDangerousApp(rawName)) return null;
        var clean = rawName.Trim().ToLowerInvariant();
        foreach (var app in Whitelist)
        {
            if (string.Equals(app.Id, clean, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(app.DisplayName, clean, StringComparison.OrdinalIgnoreCase) ||
                app.Aliases.Any(a => string.Equals(a, clean, StringComparison.OrdinalIgnoreCase)))
            {
                return app;
            }
        }
        // Soft contains match only against known aliases
        foreach (var app in Whitelist)
        {
            if (app.Aliases.Any(a => clean.Contains(a, StringComparison.OrdinalIgnoreCase)))
            {
                return app;
            }
        }
        return null;
    }

    /// <summary>
    /// Dynamically discovers installed Windows apps across Start Menu (.lnk in User + Common Programs),
    /// Registry App Paths (HKCU/HKLM), %LOCALAPPDATA%\Programs, WindowsApps, and PATH.
    /// Automatically excludes all denylisted dangerous shell/admin tools and uninstallers.
    /// </summary>
    public static IReadOnlyList<DiscoveredAppInfo> DiscoverInstalledApps(bool forceRefresh = false)
    {
        lock (DiscoveryGate)
        {
            if (!forceRefresh &&
                _cachedDiscoveredApps is not null &&
                DateTimeOffset.UtcNow - _discoveredAtUtc < DiscoveryCacheTtl)
            {
                return _cachedDiscoveredApps;
            }
        }

        var results = new List<DiscoveredAppInfo>();
        var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void TryAdd(string name, string launchPath, string source)
        {
            var cleanName = (name ?? string.Empty).Trim();
            if (string.IsNullOrWhiteSpace(cleanName) || string.IsNullOrWhiteSpace(launchPath)) return;
            if (IsBlockedDangerousApp(cleanName) || IsBlockedDangerousApp(launchPath)) return;
            if (cleanName.Contains("uninstall", StringComparison.OrdinalIgnoreCase) ||
                cleanName.Contains("updater", StringComparison.OrdinalIgnoreCase) ||
                cleanName.Contains("crashpad", StringComparison.OrdinalIgnoreCase) ||
                cleanName.Contains("setup", StringComparison.OrdinalIgnoreCase) && cleanName.Contains("unins", StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            if (!File.Exists(launchPath)) return;

            var id = NormalizeAppId(cleanName);
            if (string.IsNullOrWhiteSpace(id)) return;
            var dedupKey = $"{id}|{launchPath.ToLowerInvariant()}";
            if (!seenKeys.Add(dedupKey)) return;

            results.Add(new DiscoveredAppInfo(id, cleanName, launchPath, source));
        }

        // 1. Start Menu .lnk shortcuts (User + Common)
        var startMenuDirs = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Microsoft", "Windows", "Start Menu", "Programs"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonStartMenu), "Programs")
        };
        foreach (var dir in startMenuDirs)
        {
            ScanDirectoryForFiles(dir, "*.lnk", maxDepth: 3, (filePath) =>
            {
                var name = Path.GetFileNameWithoutExtension(filePath);
                TryAdd(name, filePath, "start_menu");
            });
        }

        // 2. Registry App Paths (HKCU + HKLM)
        foreach (var hive in new[] { Registry.CurrentUser, Registry.LocalMachine })
        {
            try
            {
                using var appPaths = hive.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths");
                if (appPaths is null) continue;
                foreach (var subName in appPaths.GetSubKeyNames())
                {
                    if (IsBlockedDangerousApp(subName)) continue;
                    try
                    {
                        using var sub = appPaths.OpenSubKey(subName);
                        var rawVal = (sub?.GetValue(null) as string)?.Trim().Trim('"');
                        if (string.IsNullOrWhiteSpace(rawVal)) continue;
                        var expanded = Environment.ExpandEnvironmentVariables(rawVal);
                        var display = Path.GetFileNameWithoutExtension(subName);
                        TryAdd(display, expanded, "registry_app_paths");
                    }
                    catch { }
                }
            }
            catch { }
        }

        // 3. %LOCALAPPDATA%\Programs & %LOCALAPPDATA%\Microsoft\WindowsApps
        var localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!string.IsNullOrWhiteSpace(localApp))
        {
            ScanDirectoryForFiles(Path.Combine(localApp, "Programs"), "*.exe", maxDepth: 2, (filePath) =>
            {
                var stem = Path.GetFileNameWithoutExtension(filePath);
                TryAdd(stem, filePath, "local_programs");
            });

            ScanDirectoryForFiles(Path.Combine(localApp, "Microsoft", "WindowsApps"), "*.exe", maxDepth: 0, (filePath) =>
            {
                var stem = Path.GetFileNameWithoutExtension(filePath);
                TryAdd(stem, filePath, "windows_apps");
            });
        }

        // 4. Safe user executables on PATH (skipping Windows\System32 & SysWOW64 dangerous binaries)
        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        var winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        foreach (var rawDir in pathEnv.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            var dir = rawDir.Trim().Trim('"');
            if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir)) continue;
            if (!string.IsNullOrWhiteSpace(winDir) &&
                dir.StartsWith(winDir, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            ScanDirectoryForFiles(dir, "*.exe", maxDepth: 0, (filePath) =>
            {
                var stem = Path.GetFileNameWithoutExtension(filePath);
                TryAdd(stem, filePath, "path");
            });
        }

        lock (DiscoveryGate)
        {
            _cachedDiscoveredApps = results;
            _discoveredAtUtc = DateTimeOffset.UtcNow;
        }
        return results;
    }

    private static void ScanDirectoryForFiles(string rootDir, string searchPattern, int maxDepth, Action<string> onFile)
    {
        if (string.IsNullOrWhiteSpace(rootDir) || !Directory.Exists(rootDir)) return;
        var queue = new Queue<(string Dir, int Depth)>();
        queue.Enqueue((rootDir, 0));
        int visited = 0;

        while (queue.Count > 0 && visited < 400)
        {
            var (dir, depth) = queue.Dequeue();
            visited++;

            IEnumerable<string> files;
            try { files = Directory.EnumerateFiles(dir, searchPattern); }
            catch { continue; }

            foreach (var f in files)
            {
                onFile(f);
            }

            if (depth >= maxDepth) continue;

            IEnumerable<string> subDirs;
            try { subDirs = Directory.EnumerateDirectories(dir); }
            catch { continue; }

            foreach (var sub in subDirs)
            {
                var name = Path.GetFileName(sub);
                if (name.StartsWith('.') ||
                    name.Equals("node_modules", StringComparison.OrdinalIgnoreCase) ||
                    name.Equals("resources", StringComparison.OrdinalIgnoreCase) ||
                    name.Equals("locales", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                queue.Enqueue((sub, depth + 1));
            }
        }
    }

    public static DiscoveredAppInfo? FindBestDiscoveredApp(
        string? rawName,
        IEnumerable<DiscoveredAppInfo>? candidatesOverride = null)
    {
        if (string.IsNullOrWhiteSpace(rawName) || IsBlockedDangerousApp(rawName)) return null;

        var query = NormalizeFuzzyText(rawName);
        if (string.IsNullOrWhiteSpace(query)) return null;

        var candidates = candidatesOverride ?? DiscoverInstalledApps();
        DiscoveredAppInfo? best = null;
        double bestScore = 0;

        foreach (var app in candidates)
        {
            if (IsBlockedDangerousApp(app.DisplayName) || IsBlockedDangerousApp(app.LaunchPath)) continue;
            var score = ComputeFuzzyAppScore(query, app.DisplayName, app.Id, app.Source);
            if (score > bestScore)
            {
                bestScore = score;
                best = app;
            }
        }

        return bestScore >= 65.0 ? best : null;
    }

    private static double ComputeFuzzyAppScore(string normQuery, string displayName, string appId, string source)
    {
        var normName = NormalizeFuzzyText(displayName);
        if (string.IsNullOrWhiteSpace(normName)) return 0;

        double baseScore = 0;
        if (normName == normQuery || appId == normQuery)
        {
            baseScore = 100.0;
        }
        else if (normName.StartsWith(normQuery, StringComparison.Ordinal) ||
                 normQuery.StartsWith(normName, StringComparison.Ordinal))
        {
            baseScore = 88.0;
        }
        else if (normName.Contains(normQuery, StringComparison.Ordinal))
        {
            baseScore = 80.0;
        }
        else if (normQuery.Length >= 4 && normName.Length >= 4 && normQuery.Contains(normName, StringComparison.Ordinal))
        {
            baseScore = 74.0;
        }
        else
        {
            var qTokens = normQuery.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            var nTokens = normName.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (qTokens.Length > 0 && nTokens.Length > 0)
            {
                int matched = 0;
                foreach (var qt in qTokens)
                {
                    if (nTokens.Any(nt => nt == qt || (qt.Length >= 3 && nt.StartsWith(qt, StringComparison.Ordinal))))
                    {
                        matched++;
                    }
                }
                if (matched > 0)
                {
                    baseScore = 50.0 + (double)matched / Math.Max(qTokens.Length, nTokens.Length) * 40.0;
                }
            }

            // Tight character subsequence / typo tolerance for single-word app names like "refryt"
            if (baseScore < 65.0 && normQuery.Length >= 4 && Math.Abs(normQuery.Length - normName.Length) <= 2)
            {
                var dist = LevenshteinDistance(normQuery, normName);
                if (dist == 1) baseScore = Math.Max(baseScore, 78.0);
                else if (dist == 2 && normQuery.Length >= 6) baseScore = Math.Max(baseScore, 68.0);
            }
        }

        if (baseScore <= 0) return 0;

        // Prefer Start Menu shortcuts & Registry App Paths slightly over raw PATH binaries
        double sourceBonus = source switch
        {
            "start_menu" => 4.0,
            "registry_app_paths" => 3.0,
            "local_programs" => 2.5,
            "windows_apps" => 2.0,
            _ => 0.0
        };
        return baseScore + sourceBonus;
    }

    private static string NormalizeAppId(string raw)
    {
        var norm = NormalizeFuzzyText(raw);
        return norm.Replace(' ', '-');
    }

    private static string NormalizeFuzzyText(string? s)
    {
        if (string.IsNullOrWhiteSpace(s)) return string.Empty;
        var sb = new StringBuilder(s.Length);
        foreach (var ch in s.ToLowerInvariant())
        {
            if (char.IsLetterOrDigit(ch)) sb.Append(ch);
            else if (sb.Length > 0 && sb[^1] != ' ') sb.Append(' ');
        }
        return sb.ToString().Trim();
    }

    private static int LevenshteinDistance(string a, string b)
    {
        var n = a.Length;
        var m = b.Length;
        var prev = new int[m + 1];
        var curr = new int[m + 1];
        for (int j = 0; j <= m; j++) prev[j] = j;
        for (int i = 1; i <= n; i++)
        {
            curr[0] = i;
            for (int j = 1; j <= m; j++)
            {
                int cost = a[i - 1] == b[j - 1] ? 0 : 1;
                curr[j] = Math.Min(Math.Min(curr[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost);
            }
            (prev, curr) = (curr, prev);
        }
        return prev[m];
    }

    private static bool MatchesRunningWindowFuzzy(string rawQuery, WindowItemInfo window)
    {
        var q = NormalizeFuzzyText(rawQuery);
        if (string.IsNullOrWhiteSpace(q)) return false;
        var proc = NormalizeFuzzyText(window.ProcessName);
        var title = NormalizeFuzzyText(window.Title);
        return proc == q ||
               (!string.IsNullOrEmpty(proc) && (proc.StartsWith(q, StringComparison.Ordinal) || q.StartsWith(proc, StringComparison.Ordinal))) ||
               (!string.IsNullOrEmpty(title) && title.Contains(q, StringComparison.Ordinal));
    }

    public static AppActionResult ExecuteAppAction(
        string? rawApp,
        string? rawAction,
        WindowManagerService windows,
        bool isEn = false)
    {
        var action = (rawAction ?? "open").Trim().ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(rawApp))
        {
            return new AppActionResult(
                Ok: false,
                Action: action,
                AppId: string.Empty,
                DisplayName: string.Empty,
                Message: isEn ? "Application name is empty." : "Nama aplikasi kosong.");
        }

        if (IsBlockedDangerousApp(rawApp))
        {
            return new AppActionResult(
                Ok: false,
                Action: action,
                AppId: string.Empty,
                DisplayName: rawApp.Trim(),
                Message: isEn
                    ? $"'{rawApp.Trim()}' is blocked by CoreDeck's security policy."
                    : $"Aplikasi '{rawApp.Trim()}' diblokir oleh kebijakan keamanan CoreDeck.");
        }

        // 1. Check built-in known apps first (guarantees strict Helium vs Chrome disambiguation!)
        var app = ResolveWhitelistedApp(rawApp);
        if (app is not null)
        {
            if (action == "close")
            {
                if (app.Id == "explorer")
                {
                    return new AppActionResult(
                        Ok: false,
                        Action: "close",
                        AppId: app.Id,
                        DisplayName: app.DisplayName,
                        Message: isEn
                            ? "File Explorer is protected to keep the Windows desktop stable."
                            : "File Explorer dilindungi agar desktop Windows tetap stabil.");
                }

                var matching = windows.ListActiveWindows()
                    .Where(w => !w.IsProtected && MatchesWindow(app, w))
                    .ToList();

                if (matching.Count == 0)
                {
                    return new AppActionResult(
                        Ok: false,
                        Action: "close",
                        AppId: app.Id,
                        DisplayName: app.DisplayName,
                        Message: isEn ? $"{app.DisplayName} is not currently open." : $"{app.DisplayName} sedang tidak terbuka.");
                }

                int closed = 0;
                foreach (var w in matching)
                {
                    var (ok, _) = windows.CloseWindowPolitely(w.Hwnd);
                    if (ok) closed++;
                }

                return new AppActionResult(
                    Ok: closed > 0,
                    Action: "close",
                    AppId: app.Id,
                    DisplayName: app.DisplayName,
                    Message: closed > 0
                        ? (isEn ? $"Closed {app.DisplayName}." : $"{app.DisplayName} ditutup dengan sopan.")
                        : (isEn ? $"Failed to close {app.DisplayName}." : $"Gagal menutup {app.DisplayName}."));
            }

            // Action: focus or open (focus existing window first if already running!)
            var openWindow = windows.ListActiveWindows()
                .FirstOrDefault(w => MatchesWindow(app, w));

            if (openWindow is not null)
            {
                windows.FocusWindow(openWindow.Hwnd);
                return new AppActionResult(
                    Ok: true,
                    Action: "focus",
                    AppId: app.Id,
                    DisplayName: app.DisplayName,
                    Message: isEn ? $"Focused {app.DisplayName}." : $"{app.DisplayName} difokuskan ke depan.");
            }

            if (action == "focus")
            {
                return new AppActionResult(
                    Ok: false,
                    Action: "focus",
                    AppId: app.Id,
                    DisplayName: app.DisplayName,
                    Message: isEn ? $"{app.DisplayName} is not open on this PC." : $"{app.DisplayName} belum terbuka di PC.");
            }

            var launched = TryLaunchWhitelistedApp(app.Id);
            return new AppActionResult(
                Ok: launched,
                Action: "open",
                AppId: app.Id,
                DisplayName: app.DisplayName,
                Message: launched
                    ? (isEn ? $"Opened {app.DisplayName}." : $"{app.DisplayName} berhasil dibuka.")
                    : (isEn ? $"{app.DisplayName} was not found on this PC." : $"{app.DisplayName} tidak ditemukan di PC ini."));
        }

        // 2. Dynamic installed Windows app support (safe denylist already verified above!)
        var activeWindows = windows.ListActiveWindows();
        if (action == "close")
        {
            var matchedWins = activeWindows
                .Where(w => !w.IsProtected && MatchesRunningWindowFuzzy(rawApp, w))
                .ToList();
            if (matchedWins.Count == 0)
            {
                return new AppActionResult(
                    Ok: false,
                    Action: "close",
                    AppId: NormalizeAppId(rawApp),
                    DisplayName: rawApp.Trim(),
                    Message: isEn ? $"{rawApp.Trim()} is not currently open." : $"{rawApp.Trim()} sedang tidak terbuka.");
            }
            int closed = 0;
            foreach (var w in matchedWins)
            {
                var (ok, _) = windows.CloseWindowPolitely(w.Hwnd);
                if (ok) closed++;
            }
            var label = string.IsNullOrWhiteSpace(matchedWins[0].ProcessName) ? rawApp.Trim() : matchedWins[0].ProcessName;
            return new AppActionResult(
                Ok: closed > 0,
                Action: "close",
                AppId: NormalizeAppId(label),
                DisplayName: label,
                Message: closed > 0
                    ? (isEn ? $"Closed {label}." : $"{label} berhasil ditutup.")
                    : (isEn ? $"Failed to close {label}." : $"Gagal menutup {label}."));
        }

        var runningMatch = activeWindows.FirstOrDefault(w => MatchesRunningWindowFuzzy(rawApp, w));
        if (runningMatch is not null)
        {
            windows.FocusWindow(runningMatch.Hwnd);
            var label = string.IsNullOrWhiteSpace(runningMatch.ProcessName) ? rawApp.Trim() : runningMatch.ProcessName;
            return new AppActionResult(
                Ok: true,
                Action: "focus",
                AppId: NormalizeAppId(label),
                DisplayName: label,
                Message: isEn ? $"Focused {label}." : $"{label} difokuskan ke depan.");
        }

        if (action == "focus")
        {
            return new AppActionResult(
                Ok: false,
                Action: "focus",
                AppId: NormalizeAppId(rawApp),
                DisplayName: rawApp.Trim(),
                Message: isEn ? $"{rawApp.Trim()} is not open on this PC." : $"{rawApp.Trim()} belum terbuka di PC.");
        }

        var discovered = FindBestDiscoveredApp(rawApp);
        if (discovered is null)
        {
            // Force one cache refresh in case app was recently installed
            discovered = FindBestDiscoveredApp(rawApp, DiscoverInstalledApps(forceRefresh: true));
        }

        if (discovered is null)
        {
            return new AppActionResult(
                Ok: false,
                Action: "open",
                AppId: NormalizeAppId(rawApp),
                DisplayName: rawApp.Trim(),
                Message: isEn
                    ? $"Could not find installed app '{rawApp.Trim()}' on this PC."
                    : $"Aplikasi '{rawApp.Trim()}' tidak ditemukan terpasang di PC ini.");
        }

        var started = TryStartFirstExisting(new[] { discovered.LaunchPath });
        return new AppActionResult(
            Ok: started,
            Action: "open",
            AppId: discovered.Id,
            DisplayName: discovered.DisplayName,
            Message: started
                ? (isEn ? $"Opened {discovered.DisplayName}." : $"{discovered.DisplayName} berhasil dibuka.")
                : (isEn ? $"Failed to open {discovered.DisplayName}." : $"Gagal membuka {discovered.DisplayName}."));
    }

    public static bool TryBuildSafeSearchUrl(string? rawEngine, string? rawQuery, out Uri? safeUri, out string normalizedEngine)
    {
        safeUri = null;
        normalizedEngine = (rawEngine ?? "google").Trim().ToLowerInvariant() switch
        {
            "youtube" or "yt" => "youtube",
            _ => "google"
        };

        var query = (rawQuery ?? string.Empty).Trim();
        if (query.Length > 256)
        {
            return false;
        }

        string urlString;
        if (string.IsNullOrWhiteSpace(query))
        {
            // Allow opening YouTube homepage directly (e.g. "open YouTube"), while rejecting blank Google searches
            if (normalizedEngine != "youtube")
            {
                return false;
            }
            urlString = "https://www.youtube.com/";
        }
        else
        {
            var encoded = Uri.EscapeDataString(query);
            urlString = normalizedEngine == "youtube"
                ? $"https://www.youtube.com/results?search_query={encoded}"
                : $"https://www.google.com/search?q={encoded}";
        }

        if (!Uri.TryCreate(urlString, UriKind.Absolute, out var uri)) return false;
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        if (!string.Equals(uri.Host, "www.google.com", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(uri.Host, "www.youtube.com", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        safeUri = uri;
        return true;
    }

    /// <summary>
    /// Resolves the browser executable to launch URLs with:
    /// - Explicitly respects "chrome" when the user specifically asks for Chrome ("di Chrome").
    /// - Otherwise ALWAYS prioritizes Helium Browser (`imput\Helium\Application\chrome.exe`) if installed.
    /// - Returns null to fall back to OS default browser only when neither targeted exe exists.
    /// </summary>
    public static string? ResolveUrlBrowserExecutable(string? preferredBrowser = null)
    {
        var pref = (preferredBrowser ?? string.Empty).Trim().ToLowerInvariant();
        if (pref is "chrome" or "google chrome")
        {
            var chromeExe = FindChromeExecutable();
            if (!string.IsNullOrWhiteSpace(chromeExe)) return chromeExe;
        }

        var heliumExe = FindHeliumExecutable();
        if (!string.IsNullOrWhiteSpace(heliumExe)) return heliumExe;

        return null;
    }

    /// <summary>
    /// Strictly validates arbitrary HTTPS URLs: allows any valid `https://` URL with a real host
    /// while blocking `file://`, `javascript:`, `data:`, `vbscript:`, `http://`, or control chars.
    /// </summary>
    public static bool TryValidateSafeHttpsUrl(string? rawUrl, out Uri? safeUri)
    {
        safeUri = null;
        if (string.IsNullOrWhiteSpace(rawUrl)) return false;
        var clean = rawUrl.Trim();
        if (clean.Length > 2048 || clean.Any(char.IsControl)) return false;

        if (!Uri.TryCreate(clean, UriKind.Absolute, out var uri)) return false;
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        if (string.IsNullOrWhiteSpace(uri.Host) || uri.Host.Contains(' ')) return false;
        if (uri.IsFile || uri.IsUnc) return false;

        safeUri = uri;
        return true;
    }

    public static WebSearchResult OpenUrl(string? rawUrl, string? preferredBrowser = null, bool isEn = false)
    {
        if (!TryValidateSafeHttpsUrl(rawUrl, out var uri) || uri is null)
        {
            return new WebSearchResult(false, "url", null,
                isEn ? "Invalid URL (only https:// links are allowed)." : "URL tidak valid (hanya https:// yang diizinkan).");
        }

        try
        {
            LaunchUriInPreferredBrowser(uri, preferredBrowser);
            return new WebSearchResult(true, "url", uri.AbsoluteUri,
                isEn ? $"Opened {uri.Host} in browser." : $"Membuka {uri.Host} di browser.");
        }
        catch (Exception ex)
        {
            return new WebSearchResult(false, "url", uri.AbsoluteUri,
                isEn ? $"Failed to open URL: {ex.Message}" : $"Gagal membuka URL: {ex.Message}");
        }
    }

    private static void LaunchUriInPreferredBrowser(Uri uri, string? preferredBrowser)
    {
        var browserExe = ResolveUrlBrowserExecutable(preferredBrowser);
        if (!string.IsNullOrWhiteSpace(browserExe) && File.Exists(browserExe))
        {
            var psi = new ProcessStartInfo
            {
                FileName = browserExe,
                WorkingDirectory = Path.GetDirectoryName(browserExe) ?? string.Empty,
                UseShellExecute = false
            };
            psi.ArgumentList.Add(uri.AbsoluteUri);
            Process.Start(psi);
        }
        else
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = uri.AbsoluteUri,
                UseShellExecute = true
            });
        }
    }

    public static WebSearchResult OpenSearchUrl(string? engine, string? query, string? preferredBrowser = null, bool isEn = false)
    {
        if (!TryBuildSafeSearchUrl(engine, query, out var uri, out var normalizedEngine) || uri is null)
        {
            return new WebSearchResult(false, normalizedEngine, null,
                isEn ? "Invalid search query." : "Kata kunci pencarian tidak valid.");
        }

        try
        {
            LaunchUriInPreferredBrowser(uri, preferredBrowser);

            var cleanQuery = (query ?? string.Empty).Trim();
            var msg = string.IsNullOrEmpty(cleanQuery)
                ? (normalizedEngine == "youtube"
                    ? (isEn ? "Opened YouTube." : "Membuka YouTube.")
                    : (isEn ? "Opened Google." : "Membuka Google."))
                : (normalizedEngine == "youtube"
                    ? (isEn ? $"Opened YouTube search for '{cleanQuery}'." : $"Membuka pencarian YouTube untuk '{cleanQuery}'.")
                    : (isEn ? $"Opened Google search for '{cleanQuery}'." : $"Membuka pencarian Google untuk '{cleanQuery}'."));

            return new WebSearchResult(
                Ok: true,
                Engine: normalizedEngine,
                Url: uri.AbsoluteUri,
                Message: msg);
        }
        catch (Exception ex)
        {
            return new WebSearchResult(false, normalizedEngine, uri.AbsoluteUri,
                isEn ? $"Failed to open browser: {ex.Message}" : $"Gagal membuka browser: {ex.Message}");
        }
    }

    private static bool TryLaunchWhitelistedApp(string appId)
    {
        var localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var roamingApp = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var progFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var progFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        var winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);

        return appId switch
        {
            "helium" => TryLaunchHelium(localApp, roamingApp, progFiles, progFilesX86),
            "chrome" => TryStartFirstExisting(new[]
            {
                Path.Combine(progFiles, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(progFilesX86, "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(localApp, "Google", "Chrome", "Application", "chrome.exe")
            }),
            "discord" => TryLaunchDiscord(localApp),
            "spotify" => TryStartFirstExisting(new[]
            {
                Path.Combine(roamingApp, "Spotify", "Spotify.exe"),
                Path.Combine(localApp, "Microsoft", "WindowsApps", "Spotify.exe")
            }) || TryStartSafeUri("spotify:"),
            "vscode" => TryStartFirstExisting(new[]
            {
                Path.Combine(localApp, "Programs", "Microsoft VS Code", "Code.exe"),
                Path.Combine(progFiles, "Microsoft VS Code", "Code.exe")
            }),
            "antigravity" => TryStartFirstExisting(new[]
            {
                Path.Combine(localApp, "Programs", "Antigravity", "Antigravity.exe"),
                Path.Combine(progFiles, "Antigravity", "Antigravity.exe")
            }),
            "explorer" => TryStartFirstExisting(new[] { Path.Combine(winDir, "explorer.exe") }),
            "settings" => TryStartSafeUri("ms-settings:"),
            "obs" => TryStartFirstExisting(new[]
            {
                Path.Combine(progFiles, "obs-studio", "bin", "64bit", "obs64.exe"),
                Path.Combine(progFilesX86, "obs-studio", "bin", "64bit", "obs64.exe")
            }),
            _ => false
        };
    }

    public static string? FindChromeExecutable()
    {
        var localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var progFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var progFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        foreach (var p in new[]
        {
            Path.Combine(progFiles, "Google", "Chrome", "Application", "chrome.exe"),
            Path.Combine(progFilesX86, "Google", "Chrome", "Application", "chrome.exe"),
            Path.Combine(localApp, "Google", "Chrome", "Application", "chrome.exe")
        })
        {
            if (File.Exists(p)) return p;
        }
        return null;
    }

    public static string? FindHeliumExecutable()
    {
        var localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var progFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var progFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);

        var candidates = new List<string>
        {
            Path.Combine(localApp, "imput", "Helium", "Application", "chrome.exe"),
            Path.Combine(localApp, "imput", "Helium", "Application", "helium.exe"),
            Path.Combine(localApp, "Programs", "Helium", "helium.exe"),
            Path.Combine(localApp, "Programs", "Helium", "chrome.exe"),
            Path.Combine(progFiles, "Helium", "Application", "helium.exe"),
            Path.Combine(progFiles, "Helium", "Application", "chrome.exe"),
            Path.Combine(progFilesX86, "Helium", "Application", "helium.exe")
        };

        try
        {
            foreach (var root in new[] { Registry.CurrentUser, Registry.LocalMachine })
            {
                using var key = root.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\helium.exe");
                var regPath = key?.GetValue(null) as string;
                if (!string.IsNullOrWhiteSpace(regPath))
                {
                    candidates.Insert(0, regPath.Trim('"'));
                }
            }
        }
        catch { }

        foreach (var c in candidates)
        {
            if (!string.IsNullOrWhiteSpace(c) && File.Exists(c)) return c;
        }
        return null;
    }

    private static bool TryLaunchHelium(string localApp, string roamingApp, string progFiles, string progFilesX86)
    {
        var exe = FindHeliumExecutable();
        if (!string.IsNullOrWhiteSpace(exe) && TryStartFirstExisting(new[] { exe }))
        {
            return true;
        }

        return TryStartFirstExisting(new[]
        {
            Path.Combine(roamingApp, "Microsoft", "Windows", "Start Menu", "Programs", "Helium.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonStartMenu), "Programs", "Helium.lnk")
        });
    }

    private static bool TryLaunchDiscord(string localApp)
    {
        var updateExe = Path.Combine(localApp, "Discord", "Update.exe");
        if (File.Exists(updateExe))
        {
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = updateExe,
                    Arguments = "--processStart Discord.exe",
                    WorkingDirectory = Path.GetDirectoryName(updateExe) ?? string.Empty,
                    UseShellExecute = false
                });
                return true;
            }
            catch { }
        }

        // Fallback: latest app-* folder
        var discordDir = Path.Combine(localApp, "Discord");
        if (Directory.Exists(discordDir))
        {
            var exe = Directory.EnumerateDirectories(discordDir, "app-*")
                .OrderByDescending(d => d, StringComparer.OrdinalIgnoreCase)
                .Select(d => Path.Combine(d, "Discord.exe"))
                .FirstOrDefault(File.Exists);
            if (exe is not null) return TryStartFirstExisting(new[] { exe });
        }

        return false;
    }

    private static bool TryStartFirstExisting(IEnumerable<string> paths)
    {
        foreach (var path in paths)
        {
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) continue;
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = path,
                    WorkingDirectory = Path.GetDirectoryName(path) ?? string.Empty,
                    UseShellExecute = true
                });
                return true;
            }
            catch { }
        }
        return false;
    }

    private static bool TryStartSafeUri(string uri)
    {
        if (uri is not ("ms-settings:" or "spotify:")) return false;
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = uri,
                UseShellExecute = true
            });
            return true;
        }
        catch
        {
            return false;
        }
    }
}
