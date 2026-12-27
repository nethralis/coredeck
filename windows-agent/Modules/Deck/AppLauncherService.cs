using System.Diagnostics;
using Microsoft.Win32;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record WhitelistedAppInfo(
    string Id,
    string DisplayName,
    string[] Aliases,
    string[] ProcessNames);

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
/// Strictly whitelisted Windows application launcher & safe HTTPS web search helper.
/// Zero arbitrary command execution and zero shell interpolation.
/// </summary>
public sealed class AppLauncherService
{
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
        if (string.IsNullOrWhiteSpace(rawName)) return null;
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

    public static AppActionResult ExecuteAppAction(
        string? rawApp,
        string? rawAction,
        WindowManagerService windows)
    {
        var app = ResolveWhitelistedApp(rawApp);
        if (app is null)
        {
            return new AppActionResult(
                Ok: false,
                Action: rawAction ?? "open",
                AppId: string.Empty,
                DisplayName: rawApp ?? string.Empty,
                Message: $"Aplikasi '{rawApp}' tidak ada dalam whitelist aman CoreDeck.");
        }

        var action = (rawAction ?? "open").Trim().ToLowerInvariant();
        if (action == "close")
        {
            if (app.Id == "explorer")
            {
                return new AppActionResult(
                    Ok: false,
                    Action: "close",
                    AppId: app.Id,
                    DisplayName: app.DisplayName,
                    Message: "File Explorer dilindungi whitelist agar desktop Windows tetap stabil.");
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
                    Message: $"{app.DisplayName} sedang tidak terbuka.");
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
                    ? $"{app.DisplayName} ditutup dengan sopan."
                    : $"Gagal menutup {app.DisplayName}.");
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
                Message: $"{app.DisplayName} difokuskan ke depan.");
        }

        if (action == "focus")
        {
            return new AppActionResult(
                Ok: false,
                Action: "focus",
                AppId: app.Id,
                DisplayName: app.DisplayName,
                Message: $"{app.DisplayName} belum terbuka di PC.");
        }

        var launched = TryLaunchWhitelistedApp(app.Id);
        return new AppActionResult(
            Ok: launched,
            Action: "open",
            AppId: app.Id,
            DisplayName: app.DisplayName,
            Message: launched
                ? $"{app.DisplayName} berhasil dibuka."
                : $"{app.DisplayName} tidak ditemukan di PC ini.");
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

    public static WebSearchResult OpenUrl(string? rawUrl, string? preferredBrowser = null)
    {
        if (!TryValidateSafeHttpsUrl(rawUrl, out var uri) || uri is null)
        {
            return new WebSearchResult(false, "url", null, "URL tidak valid (hanya https:// yang diizinkan).");
        }

        try
        {
            LaunchUriInPreferredBrowser(uri, preferredBrowser);
            return new WebSearchResult(true, "url", uri.AbsoluteUri, $"Membuka {uri.Host} di browser.");
        }
        catch (Exception ex)
        {
            return new WebSearchResult(false, "url", uri.AbsoluteUri, $"Gagal membuka URL: {ex.Message}");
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

    public static WebSearchResult OpenSearchUrl(string? engine, string? query, string? preferredBrowser = null)
    {
        if (!TryBuildSafeSearchUrl(engine, query, out var uri, out var normalizedEngine) || uri is null)
        {
            return new WebSearchResult(false, normalizedEngine, null, "Kata kunci pencarian tidak valid.");
        }

        try
        {
            LaunchUriInPreferredBrowser(uri, preferredBrowser);

            var cleanQuery = (query ?? string.Empty).Trim();
            var msg = string.IsNullOrEmpty(cleanQuery)
                ? (normalizedEngine == "youtube" ? "Membuka YouTube." : "Membuka Google.")
                : (normalizedEngine == "youtube"
                    ? $"Membuka pencarian YouTube untuk '{cleanQuery}'."
                    : $"Membuka pencarian Google untuk '{cleanQuery}'.");

            return new WebSearchResult(
                Ok: true,
                Engine: normalizedEngine,
                Url: uri.AbsoluteUri,
                Message: msg);
        }
        catch (Exception ex)
        {
            return new WebSearchResult(false, normalizedEngine, uri.AbsoluteUri, $"Gagal membuka browser: {ex.Message}");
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
