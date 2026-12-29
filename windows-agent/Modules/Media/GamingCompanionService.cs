using System.Diagnostics;
using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Media;

public sealed record GamingCompanionStatus(
    bool IsGameActive,
    string? ActiveGameProcessName,
    bool IsFullscreenD3d,
    bool SuppressBackgroundPolling);

/// <summary>
/// Lightweight, zero-dGPU-wake foreground game detector for CoreDeck Gaming Companion Mode.
/// Uses cached Win32 GetForegroundWindow + GetWindowThreadProcessId + SHQueryUserNotificationState
/// (strictly D3cold-safe: zero DXGI/NVML/WMI polling, zero heavy background timers).
/// </summary>
public sealed class GamingCompanionService
{
    private const double CacheTtlMs = 750.0;
    private const double SameHwndProcessCacheTtlMs = 2000.0;

    private static readonly HashSet<string> KnownGameProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "Client-Win64-Shipping",
        "WutheringWaves",
        "Wuthering Waves",
        "GenshinImpact",
        "YuanShen",
        "StarRail",
        "ZenlessZoneZero",
        "Valorant-Win64-Shipping",
        "VALORANT-Win64-Shipping",
        "cs2",
        "csgo",
        "dota2",
        "eldenring",
        "Cyberpunk2077",
        "GTA5",
        "GTA5_Enhanced",
        "League of Legends",
        "FortniteClient-Win64-Shipping",
        "r5apex",
        "Overwatch",
        "HonkaiImpact3rd",
        "BH3",
        "Endfield",
        "Palworld-Win64-Shipping",
        "MonsterHunterWilds",
        "BlackMythWukong-Win64-Shipping",
        "b1-Win64-Shipping",
        "PathOfExileSteam",
        "PathOfExile_x64",
        "Minecraft.Windows"
    };

    private static readonly object Gate = new();
    private static long _lastEvalTicks;
    private static long _lastHwndResolvedTicks;
    private static IntPtr _lastHwnd;
    private static string? _lastHwndProcessName;
    private static GamingCompanionStatus _cachedStatus = new(false, null, false, false);

    // Optional deterministic override for unit tests (null = live Win32 detection)
    private static bool? _testOverrideActive;
    private static string? _testOverrideProcessName;

    public static bool IsKnownGameProcess(string? processName)
    {
        if (string.IsNullOrWhiteSpace(processName)) return false;
        var clean = processName.Trim();
        if (clean.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
        {
            clean = clean[..^4].Trim();
        }
        if (clean.Length == 0) return false;

        if (KnownGameProcesses.Contains(clean)) return true;

        // Unreal Engine 4/5 shipping game binaries consistently end with -Win64-Shipping
        if (clean.EndsWith("-Win64-Shipping", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        return false;
    }

    /// <summary>
    /// Pure evaluation helper combining foreground process name and D3D fullscreen state.
    /// </summary>
    public static GamingCompanionStatus EvaluateForeground(string? foregroundProcessName, bool isFullscreenD3d)
    {
        var cleanName = string.IsNullOrWhiteSpace(foregroundProcessName) ? null : foregroundProcessName.Trim();
        if (cleanName is not null && cleanName.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
        {
            cleanName = cleanName[..^4].Trim();
        }

        bool knownGame = IsKnownGameProcess(cleanName);
        bool active = knownGame || isFullscreenD3d;
        string? activeProcess = knownGame ? cleanName : (isFullscreenD3d ? cleanName : null);

        return new GamingCompanionStatus(
            IsGameActive: active,
            ActiveGameProcessName: activeProcess,
            IsFullscreenD3d: isFullscreenD3d,
            SuppressBackgroundPolling: active);
    }

    public static GamingCompanionStatus GetStatus()
    {
        lock (Gate)
        {
            if (_testOverrideActive.HasValue)
            {
                var active = _testOverrideActive.Value;
                var proc = active ? _testOverrideProcessName : null;
                return new GamingCompanionStatus(active, proc, false, active);
            }

            var now = Stopwatch.GetTimestamp();
            if (_lastEvalTicks != 0 && Stopwatch.GetElapsedTime(_lastEvalTicks, now).TotalMilliseconds < CacheTtlMs)
            {
                return _cachedStatus;
            }

            var fgHwnd = GetForegroundWindowSafe();
            string? procName = null;
            if (fgHwnd != IntPtr.Zero)
            {
                if (fgHwnd == _lastHwnd &&
                    _lastHwndResolvedTicks != 0 &&
                    Stopwatch.GetElapsedTime(_lastHwndResolvedTicks, now).TotalMilliseconds < SameHwndProcessCacheTtlMs)
                {
                    procName = _lastHwndProcessName;
                }
                else
                {
                    procName = ResolveProcessNameByHwnd(fgHwnd);
                    _lastHwnd = fgHwnd;
                    _lastHwndProcessName = procName;
                    _lastHwndResolvedTicks = now;
                }
            }
            else
            {
                _lastHwnd = IntPtr.Zero;
                _lastHwndProcessName = null;
            }

            bool isFullscreen = SecondScreenService.IsFullscreenGameRunning();
            _cachedStatus = EvaluateForeground(procName, isFullscreen);
            _lastEvalTicks = now;
            return _cachedStatus;
        }
    }

    public static bool IsGameActive() => GetStatus().IsGameActive;

    public static string? GetActiveGameProcessName() => GetStatus().ActiveGameProcessName;

    public static bool ShouldSuppressBackgroundPolling() => GetStatus().SuppressBackgroundPolling;

    /// <summary>
    /// Clears cached Win32 foreground state so the next query refreshes immediately.
    /// </summary>
    public static void InvalidateCache()
    {
        lock (Gate)
        {
            _lastEvalTicks = 0;
            _lastHwndResolvedTicks = 0;
            _lastHwnd = IntPtr.Zero;
            _lastHwndProcessName = null;
        }
    }

    /// <summary>
    /// Sets or clears a deterministic test override (pass null to restore live Win32 detection).
    /// </summary>
    public static void SetTestOverride(bool? isGameActive, string? gameProcessName = null)
    {
        lock (Gate)
        {
            _testOverrideActive = isGameActive;
            _testOverrideProcessName = gameProcessName;
            _lastEvalTicks = 0;
        }
    }

    private static IntPtr GetForegroundWindowSafe()
    {
        try
        {
            return GetForegroundWindow();
        }
        catch
        {
            return IntPtr.Zero;
        }
    }

    private static string? ResolveProcessNameByHwnd(IntPtr hWnd)
    {
        try
        {
            if (hWnd == IntPtr.Zero) return null;
            GetWindowThreadProcessId(hWnd, out var pidUint);
            var pid = (int)pidUint;
            if (pid <= 4) return null;

            using var proc = Process.GetProcessById(pid);
            return proc.ProcessName;
        }
        catch
        {
            return null;
        }
    }

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
}
