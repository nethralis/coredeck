using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Serialization;
using System.Windows.Forms;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record WindowItemInfo(
    long Hwnd,
    int Pid,
    string Title,
    string ProcessName,
    bool IsMinimized,
    bool IsMaximized,
    bool IsProtected,
    string? IconBase64,
    [property: JsonIgnore] string? ExePath = null);

public sealed record BatchCloseResult(int ClosedCount, int SkippedProtectedCount);

public sealed record ForegroundWindowMeta(
    long Hwnd,
    string ProcessName,
    string AppName,
    string Title);

/// <summary>
/// On-demand Window Manager (Alt+Tab) using EnumWindows + polite WM_CLOSE.
/// Enforces a hard safety whitelist so CoreDeck and Windows Explorer/Taskbar can never be closed in bulk.
/// </summary>
public sealed class WindowManagerService
{
    private const int GwlExStyle = -20;
    private const long WsExToolWindow = 0x00000080L;
    private const int DwmwaCloaked = 14;
    private const int SwMinimize = 6;
    private const int SwMaximize = 3;
    private const int SwRestore = 9;
    private const int SwShow = 5;
    private const uint WmClose = 0x0010;
    private const int MaxIconCacheEntries = 64;

    private static readonly HashSet<string> ProtectedProcessNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CoreDeck.Agent",
        "explorer",
        "SearchHost",
        "StartMenuExperienceHost",
        "ShellExperienceHost",
        "TextInputHost",
        "LockApp",
        "dwm",
        "csrss"
    };

    private static readonly HashSet<string> ProtectedClassNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "Progman",
        "WorkerW"
    };

    private readonly ConcurrentDictionary<string, string> _iconCache = new(StringComparer.OrdinalIgnoreCase);

    public static bool IsProtectedProcess(string? processName, string? className = null)
    {
        if (!string.IsNullOrWhiteSpace(processName) && ProtectedProcessNames.Contains(processName.Trim()))
        {
            return true;
        }
        if (!string.IsNullOrWhiteSpace(className) && ProtectedClassNames.Contains(className.Trim()))
        {
            return true;
        }
        return false;
    }

    public IReadOnlyList<WindowItemInfo> ListActiveWindows()
    {
        var items = new List<WindowItemInfo>();
        var currentPid = Environment.ProcessId;

        EnumWindows((hWnd, _) =>
        {
            if (!IsWindowVisible(hWnd)) return true;

            var exStyle = GetWindowLongPtr(hWnd, GwlExStyle).ToInt64();
            if ((exStyle & WsExToolWindow) != 0) return true;

            if (IsCloakedWindow(hWnd)) return true;

            var titleLen = GetWindowTextLength(hWnd);
            if (titleLen <= 0) return true;

            var sb = new StringBuilder(titleLen + 1);
            GetWindowText(hWnd, sb, sb.Capacity);
            var title = sb.ToString().Trim();
            if (string.IsNullOrEmpty(title)) return true;

            var classSb = new StringBuilder(128);
            GetClassName(hWnd, classSb, classSb.Capacity);
            var className = classSb.ToString();
            if (ProtectedClassNames.Contains(className)) return true;

            GetWindowThreadProcessId(hWnd, out var pidUint);
            var pid = (int)pidUint;
            var (procName, exePath) = ResolveProcessMeta(pid);

            var isProtected = pid == currentPid || IsProtectedProcess(procName, className);
            var iconBase64 = ExtractCachedIconBase64(exePath);

            items.Add(new WindowItemInfo(
                hWnd.ToInt64(),
                pid,
                title,
                procName,
                IsIconic(hWnd),
                IsZoomed(hWnd),
                isProtected,
                iconBase64,
                exePath));

            return true;
        }, IntPtr.Zero);

        return items;
    }

    public bool FocusWindow(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        if (!IsWindow(hWnd)) return false;

        if (IsIconic(hWnd))
        {
            ShowWindow(hWnd, SwRestore);
        }
        else
        {
            ShowWindow(hWnd, SwShow);
        }

        BringWindowToTop(hWnd);
        return SetForegroundWindow(hWnd);
    }

    public bool MinimizeWindow(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        return IsWindow(hWnd) && ShowWindow(hWnd, SwMinimize);
    }

    public bool ToggleMaximizeWindow(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        if (!IsWindow(hWnd)) return false;
        return ShowWindow(hWnd, IsZoomed(hWnd) ? SwRestore : SwMaximize);
    }

    public bool MaximizeWindow(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        return IsWindow(hWnd) && ShowWindow(hWnd, SwMaximize);
    }

    public bool RestoreWindow(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        return IsWindow(hWnd) && ShowWindow(hWnd, SwRestore);
    }

    /// <summary>
    /// Moves the foreground window (or first active window matching [appQuery]) onto the target
    /// monitor [displayIndex] (0-based, e.g. 0 = Monitor 1, 1 = Monitor 2) using Win32 MoveWindow.
    /// Restores maximized windows before moving and re-maximizes cleanly on the destination monitor.
    /// </summary>
    public (bool Ok, string Message) MoveWindowToMonitor(string? appQuery, int displayIndex)
    {
        var screens = Screen.AllScreens;
        if (screens.Length == 0)
        {
            return (false, "Monitor tidak terdeteksi.");
        }
        var targetIdx = Math.Clamp(displayIndex, 0, screens.Length - 1);
        if (displayIndex >= screens.Length)
        {
            return (false, $"Monitor {displayIndex + 1} belum aktif (saat ini ada {screens.Length} monitor).");
        }

        long targetHwnd = 0;
        string targetLabel = "window aktif";
        if (!string.IsNullOrWhiteSpace(appQuery))
        {
            var q = appQuery.Trim();
            var match = ListActiveWindows().FirstOrDefault(w =>
                w.ProcessName.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                w.Title.Contains(q, StringComparison.OrdinalIgnoreCase));
            if (match is null)
            {
                return (false, $"Window '{q}' tidak ditemukan.");
            }
            targetHwnd = match.Hwnd;
            targetLabel = match.ProcessName;
        }
        else
        {
            var fg = GetForegroundWindowMeta();
            if (fg.Hwnd == 0) return (false, "Tidak ada window aktif.");
            targetHwnd = fg.Hwnd;
            targetLabel = fg.AppName;
        }

        var hWnd = new IntPtr(targetHwnd);
        if (!IsWindow(hWnd)) return (false, $"Window '{targetLabel}' sudah tertutup.");

        var wasMaximized = IsZoomed(hWnd);
        if (wasMaximized || IsIconic(hWnd))
        {
            ShowWindow(hWnd, SwRestore);
        }

        var workArea = screens[targetIdx].WorkingArea;
        int w = Math.Max(640, (int)(workArea.Width * 0.82));
        int h = Math.Max(420, (int)(workArea.Height * 0.82));
        if (GetWindowRect(hWnd, out var curRect))
        {
            var curW = curRect.Right - curRect.Left;
            var curH = curRect.Bottom - curRect.Top;
            if (curW > 200 && curH > 150)
            {
                w = Math.Min(curW, workArea.Width);
                h = Math.Min(curH, workArea.Height);
            }
        }
        int x = workArea.Left + Math.Max(0, (workArea.Width - w) / 2);
        int y = workArea.Top + Math.Max(0, (workArea.Height - h) / 2);

        var moved = MoveWindow(hWnd, x, y, w, h, true);
        if (moved && wasMaximized)
        {
            ShowWindow(hWnd, SwMaximize);
        }
        BringWindowToTop(hWnd);
        SetForegroundWindow(hWnd);
        return (moved, moved
            ? $"{targetLabel} udah dipindah ke Monitor {targetIdx + 1}."
            : $"Gagal mindahin {targetLabel} ke Monitor {targetIdx + 1}.");
    }

    /// <summary>
    /// Executes minimize / maximize / restore / focus / close on either the active foreground window
    /// or the first active window matching [appQuery] (by process name or title).
    /// </summary>
    public (bool Ok, string Message) ExecuteWindowAction(string action, string? appQuery = null)
    {
        var act = (action ?? string.Empty).Trim().ToLowerInvariant();
        long targetHwnd = 0;
        string targetLabel = "window aktif";

        if (!string.IsNullOrWhiteSpace(appQuery))
        {
            var q = appQuery.Trim();
            var match = ListActiveWindows().FirstOrDefault(w =>
                w.Title.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                w.ProcessName.Contains(q, StringComparison.OrdinalIgnoreCase));
            if (match is null)
            {
                return (false, $"Window '{q}' tidak ditemukan.");
            }
            targetHwnd = match.Hwnd;
            targetLabel = string.IsNullOrWhiteSpace(match.Title) ? match.ProcessName : match.ProcessName;
        }
        else
        {
            var fg = GetForegroundWindowMeta();
            if (fg.Hwnd == 0) return (false, "Tidak ada window aktif.");
            targetHwnd = fg.Hwnd;
            targetLabel = fg.AppName;
        }

        switch (act)
        {
            case "minimize":
            case "min":
                return (MinimizeWindow(targetHwnd), $"{targetLabel} diminimize.");
            case "maximize":
            case "max":
                return (MaximizeWindow(targetHwnd), $"{targetLabel} dimaximize.");
            case "restore":
            case "unmaximize":
                return (RestoreWindow(targetHwnd), $"{targetLabel} dikembalikan ukurannya.");
            case "focus":
            case "show":
                return (FocusWindow(targetHwnd), $"{targetLabel} difokuskan.");
            case "close":
            {
                var (closed, wasProtected) = CloseWindowPolitely(targetHwnd);
                if (wasProtected) return (false, $"{targetLabel} dilindungi sistem.");
                return (closed, closed ? $"{targetLabel} ditutup." : $"Gagal menutup {targetLabel}.");
            }
            default:
                return (false, $"Aksi window '{action}' tidak dikenal.");
        }
    }

    public (bool Closed, bool WasProtected) CloseWindowPolitely(long hwndValue)
    {
        var hWnd = new IntPtr(hwndValue);
        if (!IsWindow(hWnd)) return (false, false);

        if (IsHandleProtected(hWnd))
        {
            return (false, true);
        }

        var posted = PostMessage(hWnd, WmClose, IntPtr.Zero, IntPtr.Zero);
        return (posted, false);
    }

    public BatchCloseResult CloseBatchPolitely(IReadOnlyList<long> hwndValues)
    {
        int closed = 0;
        int skipped = 0;

        foreach (var val in hwndValues.Distinct())
        {
            var (ok, wasProtected) = CloseWindowPolitely(val);
            if (wasProtected) skipped++;
            else if (ok) closed++;
        }

        return new BatchCloseResult(closed, skipped);
    }

    private static bool IsHandleProtected(IntPtr hWnd)
    {
        var classSb = new StringBuilder(128);
        GetClassName(hWnd, classSb, classSb.Capacity);

        GetWindowThreadProcessId(hWnd, out var pidUint);
        var pid = (int)pidUint;
        if (pid == Environment.ProcessId) return true;

        var (procName, _) = ResolveProcessMeta(pid);
        return IsProtectedProcess(procName, classSb.ToString());
    }

    private static (string ProcessName, string? ExePath) ResolveProcessMeta(int pid)
    {
        try
        {
            using var proc = Process.GetProcessById(pid);
            string? path = null;
            try { path = proc.MainModule?.FileName; } catch { }
            return (proc.ProcessName, path);
        }
        catch
        {
            return ($"pid:{pid}", null);
        }
    }

    private string? ExtractCachedIconBase64(string? exePath)
    {
        if (string.IsNullOrWhiteSpace(exePath)) return null;
        if (_iconCache.TryGetValue(exePath, out var cached)) return cached;

        try
        {
            using var icon = Icon.ExtractAssociatedIcon(exePath);
            if (icon is null) return null;

            using var bmp = new Bitmap(24, 24);
            using (var g = Graphics.FromImage(bmp))
            {
                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                g.DrawIcon(icon, new Rectangle(0, 0, 24, 24));
            }

            using var ms = new MemoryStream();
            bmp.Save(ms, ImageFormat.Png);
            var b64 = Convert.ToBase64String(ms.ToArray());

            if (_iconCache.Count >= MaxIconCacheEntries)
            {
                _iconCache.Clear();
            }
            _iconCache[exePath] = b64;
            return b64;
        }
        catch
        {
            return null;
        }
    }

    private static bool IsCloakedWindow(IntPtr hWnd)
    {
        try
        {
            var hr = DwmGetWindowAttribute(hWnd, DwmwaCloaked, out int cloaked, sizeof(int));
            return hr == 0 && cloaked != 0;
        }
        catch
        {
            return false;
        }
    }

    public ForegroundWindowMeta GetForegroundWindowMeta()
    {
        try
        {
            var hWnd = GetForegroundWindow();
            if (hWnd == IntPtr.Zero)
            {
                return new ForegroundWindowMeta(0, "Desktop", "Desktop", "Desktop");
            }

            var titleLen = GetWindowTextLength(hWnd);
            var sb = new StringBuilder(Math.Max(1, titleLen + 1));
            if (titleLen > 0)
            {
                GetWindowText(hWnd, sb, sb.Capacity);
            }
            var title = sb.ToString().Trim();

            GetWindowThreadProcessId(hWnd, out var pidUint);
            var (procName, exePath) = ResolveProcessMeta((int)pidUint);

            string appName = procName;
            if (!string.IsNullOrWhiteSpace(exePath) &&
                (exePath.Contains(@"\Helium\", StringComparison.OrdinalIgnoreCase) ||
                 exePath.Contains(@"/Helium/", StringComparison.OrdinalIgnoreCase)))
            {
                appName = "Helium";
            }
            else if (string.Equals(procName, "chrome", StringComparison.OrdinalIgnoreCase))
            {
                appName = "Chrome";
            }
            else if (string.Equals(procName, "msedge", StringComparison.OrdinalIgnoreCase))
            {
                appName = "Edge";
            }
            else if (string.Equals(procName, "code", StringComparison.OrdinalIgnoreCase))
            {
                appName = "VS Code";
            }
            else if (string.Equals(procName, "explorer", StringComparison.OrdinalIgnoreCase))
            {
                appName = "Explorer";
            }

            return new ForegroundWindowMeta(
                hWnd.ToInt64(),
                procName,
                string.IsNullOrWhiteSpace(appName) ? "Windows" : appName,
                string.IsNullOrWhiteSpace(title) ? appName : title);
        }
        catch
        {
            return new ForegroundWindowMeta(0, "Windows", "Windows", "Windows");
        }
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool IsZoomed(IntPtr hWnd);
    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll", SetLastError = true)] private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtr")] private static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);
}
