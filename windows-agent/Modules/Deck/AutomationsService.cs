using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record AutomationsConfig(
    bool AutoDucking,
    bool HandoffEnabled,
    bool AutoKillHang,
    bool AutoCloseDuplicateTabs,
    bool AutoFocusMonitor2,
    bool SmartReadLater,
    bool CloseAllUndo,
    bool AutoSortFiles,
    bool AutoCleanTemp,
    bool AutoClipScreenshots,
    bool ContextMenuSendTo);

public sealed record ReadLaterItem(
    string Id,
    string Url,
    string Title,
    DateTimeOffset SavedAtUtc);

public sealed record ClosedWindowRecord(
    string Title,
    string ProcessName,
    string? ExePath);

/// <summary>
/// Lightweight, toggle-driven Automations Engine for CoreDeck:
/// - Zero background CPU when active monitors (Auto-Ducking / Hang Detector) are OFF.
/// - Auto-Ducking lowers music apps to ~18% (NEVER mute) while Discord/Zoom/Meet/Teams are active,
///   and restores original volumes cleanly when the call ends.
/// - Hang Detector broadcasts a confirmation prompt to Android before ever killing a hung app.
/// - Smart Read Later persists links in SQLite app_prefs.
/// - Close All Undo tracks the last closed batch so "Restore All" relaunches them safely.
/// </summary>
public sealed class AutomationsService : IDisposable
{
    private const string PrefPrefix = "automation.";
    private const string ReadLaterPrefKey = "automation.read_later_json";

    /// <summary>
    /// 6 consecutive 2.5s ticks = 15 consecutive seconds hung before prompting "Tutup Paksa".
    /// Eliminates false positives during game shader compilation or brief UI freezes.
    /// </summary>
    public const int RequiredConsecutiveHungTicks = 6;
    public const double HangTickIntervalSeconds = 2.5;
    public const double HungNotifyCooldownSeconds = 45.0;

    private static readonly HashSet<string> VoiceCallProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "discord", "discordptb", "discordcanary", "zoom", "teams", "ms-teams", "webex", "skype"
    };

    private static readonly HashSet<string> MusicProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "spotify", "vlc", "foobar2000", "musicbee", "itunes", "applemusic", "chrome", "msedge", "firefox"
    };

    private readonly AppDbStore _db;
    private readonly AudioMixerService _audio;
    private readonly WindowManagerService _windows;
    private readonly InputService _input;
    private readonly FileTransferService _files;
    private LocalApiHost? _apiHost;

    private readonly object _gate = new();
    private readonly Dictionary<int, int> _duckedOriginalVolumes = new();
    private readonly Dictionary<int, DateTimeOffset> _reportedHungPids = new();
    private readonly Dictionary<long, int> _consecutiveHungTicksByHwnd = new();
    private List<ClosedWindowRecord> _lastClosedBatch = new();
    private System.Threading.Timer? _bgTimer;
    private bool _disposed;

    public AutomationsService(
        AppDbStore db,
        AudioMixerService audio,
        WindowManagerService windows,
        InputService input,
        FileTransferService files)
    {
        _db = db;
        _audio = audio;
        _windows = windows;
        _input = input;
        _files = files;

        SyncBackgroundTimer();
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    public AutomationsConfig GetConfig()
    {
        return new AutomationsConfig(
            AutoDucking: GetBool("autoDucking", false),
            HandoffEnabled: GetBool("handoffEnabled", true),
            AutoKillHang: GetBool("autoKillHang", false),
            AutoCloseDuplicateTabs: GetBool("autoCloseDuplicateTabs", false),
            AutoFocusMonitor2: GetBool("autoFocusMonitor2", false),
            SmartReadLater: GetBool("smartReadLater", true),
            CloseAllUndo: GetBool("closeAllUndo", true),
            AutoSortFiles: GetBool("autoSortFiles", true),
            AutoCleanTemp: GetBool("autoCleanTemp", true),
            AutoClipScreenshots: GetBool("autoClipScreenshots", true),
            ContextMenuSendTo: WindowsContextMenuService.IsRegistered());
    }

    public AutomationsConfig UpdateConfig(
        bool? autoDucking = null,
        bool? handoffEnabled = null,
        bool? autoKillHang = null,
        bool? autoCloseDuplicateTabs = null,
        bool? autoFocusMonitor2 = null,
        bool? smartReadLater = null,
        bool? closeAllUndo = null,
        bool? autoSortFiles = null,
        bool? autoCleanTemp = null,
        bool? autoClipScreenshots = null,
        bool? contextMenuSendTo = null)
    {
        if (autoDucking.HasValue)
        {
            SetBool("autoDucking", autoDucking.Value);
            if (!autoDucking.Value) RestoreAllDuckedVolumes();
        }
        if (handoffEnabled.HasValue) SetBool("handoffEnabled", handoffEnabled.Value);
        if (autoKillHang.HasValue) SetBool("autoKillHang", autoKillHang.Value);
        if (autoCloseDuplicateTabs.HasValue) SetBool("autoCloseDuplicateTabs", autoCloseDuplicateTabs.Value);
        if (autoFocusMonitor2.HasValue) SetBool("autoFocusMonitor2", autoFocusMonitor2.Value);
        if (smartReadLater.HasValue) SetBool("smartReadLater", smartReadLater.Value);
        if (closeAllUndo.HasValue) SetBool("closeAllUndo", closeAllUndo.Value);
        if (autoSortFiles.HasValue) SetBool("autoSortFiles", autoSortFiles.Value);
        if (autoCleanTemp.HasValue) SetBool("autoCleanTemp", autoCleanTemp.Value);
        if (autoClipScreenshots.HasValue) SetBool("autoClipScreenshots", autoClipScreenshots.Value);
        if (contextMenuSendTo.HasValue) WindowsContextMenuService.SetRegistered(contextMenuSendTo.Value);

        SyncBackgroundTimer();
        return GetConfig();
    }

    public void RunStartupMaintenance()
    {
        var cfg = GetConfig();
        if (cfg.AutoCleanTemp)
        {
            _files.CleanOldFiles(maxAgeDays: 7);
        }
    }

    // --- Close All Undo (Restore All) ---
    public void RecordClosedBatch(IEnumerable<WindowItemInfo> closedWindows)
    {
        if (!GetConfig().CloseAllUndo) return;
        var list = closedWindows
            .Where(w => !w.IsProtected && !string.IsNullOrWhiteSpace(w.ExePath))
            .GroupBy(w => w.ExePath!, StringComparer.OrdinalIgnoreCase)
            .Select(g => new ClosedWindowRecord(g.First().Title, g.First().ProcessName, g.Key))
            .ToList();

        lock (_gate)
        {
            _lastClosedBatch = list;
        }
    }

    public IReadOnlyList<ClosedWindowRecord> GetLastClosedBatch()
    {
        lock (_gate) return _lastClosedBatch.ToList();
    }

    public (int RestoredCount, string Message) RestoreLastClosedBatch()
    {
        List<ClosedWindowRecord> batch;
        lock (_gate)
        {
            batch = _lastClosedBatch.ToList();
            _lastClosedBatch.Clear();
        }

        if (batch.Count == 0)
        {
            return (0, "Tidak ada daftar aplikasi Close All yang bisa dikembalikan.");
        }

        int restored = 0;
        foreach (var item in batch)
        {
            if (string.IsNullOrWhiteSpace(item.ExePath) || !File.Exists(item.ExePath)) continue;
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = item.ExePath,
                    WorkingDirectory = Path.GetDirectoryName(item.ExePath) ?? string.Empty,
                    UseShellExecute = true
                });
                restored++;
            }
            catch { }
        }

        return (restored, restored > 0
            ? $"Berhasil membuka ulang {restored} aplikasi."
            : "Gagal membuka ulang aplikasi sebelumnya.");
    }

    // --- Auto-Close Duplicate Tabs / Windows ---
    public (int ClosedCount, string Message) CloseDuplicateBrowserWindows()
    {
        var windows = _windows.ListActiveWindows()
            .Where(w => !w.IsProtected &&
                        (string.Equals(w.ProcessName, "chrome", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(w.ProcessName, "helium", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(w.ProcessName, "msedge", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(w.ProcessName, "firefox", StringComparison.OrdinalIgnoreCase)))
            .ToList();

        var seenTitles = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        int closed = 0;

        foreach (var w in windows)
        {
            var normalizedTitle = (w.Title ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(normalizedTitle)) continue;

            if (!seenTitles.Add(normalizedTitle))
            {
                var (ok, _) = _windows.CloseWindowPolitely(w.Hwnd);
                if (ok) closed++;
            }
        }

        if (closed > 0)
        {
            return (closed, $"Menutup {closed} window/tab browser duplikat.");
        }

        return (0, "Tidak ditemukan tab/window browser duplikat yang identik.");
    }

    // --- Smart Read Later ---
    public IReadOnlyList<ReadLaterItem> ListReadLater()
    {
        var raw = _db.GetPref(ReadLaterPrefKey);
        if (string.IsNullOrWhiteSpace(raw)) return Array.Empty<ReadLaterItem>();
        try
        {
            return JsonSerializer.Deserialize<List<ReadLaterItem>>(raw) ?? new List<ReadLaterItem>();
        }
        catch
        {
            return Array.Empty<ReadLaterItem>();
        }
    }

    public (bool Ok, ReadLaterItem? Item, string Message) AddReadLater(string? rawUrl, string? rawTitle = null)
    {
        if (!AppLauncherService.TryValidateSafeHttpsUrl(rawUrl, out var uri) || uri is null)
        {
            return (false, null, "Hanya URL https:// valid yang bisa disimpan ke Read Later.");
        }

        var list = ListReadLater().ToList();
        var existing = list.FirstOrDefault(i => string.Equals(i.Url, uri.AbsoluteUri, StringComparison.OrdinalIgnoreCase));
        if (existing is not null)
        {
            return (true, existing, "Link sudah ada di daftar Read Later.");
        }

        var title = string.IsNullOrWhiteSpace(rawTitle) ? uri.Host : rawTitle.Trim();
        if (title.Length > 100) title = title[..100];

        var item = new ReadLaterItem(Guid.NewGuid().ToString("N")[..10], uri.AbsoluteUri, title, DateTimeOffset.UtcNow);
        list.Insert(0, item);
        if (list.Count > 40) list.RemoveRange(40, list.Count - 40);

        _db.SetPref(ReadLaterPrefKey, JsonSerializer.Serialize(list));
        return (true, item, "Tersimpan ke Read Later.");
    }

    public bool RemoveReadLater(string? id)
    {
        if (string.IsNullOrWhiteSpace(id)) return false;
        var list = ListReadLater().ToList();
        var removed = list.RemoveAll(i => string.Equals(i.Id, id.Trim(), StringComparison.OrdinalIgnoreCase)) > 0;
        if (removed)
        {
            _db.SetPref(ReadLaterPrefKey, JsonSerializer.Serialize(list));
        }
        return removed;
    }

    // --- Confirmed Kill Hung App ---
    public (bool Ok, string Message) KillHungProcessConfirmed(int pid)
    {
        if (pid <= 4 || pid == Environment.ProcessId)
        {
            return (false, "Proses sistem/CoreDeck dilindungi whitelist.");
        }
        try
        {
            using var proc = Process.GetProcessById(pid);
            if (WindowManagerService.IsProtectedProcess(proc.ProcessName))
            {
                return (false, $"Proses {proc.ProcessName} dilindungi whitelist.");
            }
            var name = proc.ProcessName;
            proc.Kill(entireProcessTree: false);
            lock (_gate) _reportedHungPids.Remove(pid);
            return (true, $"Aplikasi hang '{name}' berhasil ditutup.");
        }
        catch (Exception ex)
        {
            return (false, $"Gagal menutup aplikasi: {ex.Message}");
        }
    }

    // --- Auto-Ducking + Hang Detector lightweight tick (ONLY runs when either toggle is ON!) ---
    private void SyncBackgroundTimer()
    {
        var cfg = GetConfig();
        bool needTimer = cfg.AutoDucking || cfg.AutoKillHang;
        lock (_gate)
        {
            if (needTimer && _bgTimer is null && !_disposed)
            {
                _bgTimer = new System.Threading.Timer(_ => RunBackgroundTick(), null, TimeSpan.FromSeconds(2), TimeSpan.FromMilliseconds(2500));
            }
            else if (!needTimer && _bgTimer is not null)
            {
                _bgTimer.Dispose();
                _bgTimer = null;
            }
        }
    }

    private void RunBackgroundTick()
    {
        if (_disposed) return;
        var cfg = GetConfig();
        if (cfg.AutoDucking)
        {
            try { TickAutoDucking(); } catch { }
        }
        if (cfg.AutoKillHang)
        {
            try { TickHangDetector(); } catch { }
        }
    }

    private void TickAutoDucking()
    {
        var snap = _audio.GetSnapshot();
        bool voiceCallActive = snap.Sessions.Any(s =>
            s.IsActive && !s.Muted &&
            (VoiceCallProcesses.Contains(s.Name) ||
             s.Name.Contains("Discord", StringComparison.OrdinalIgnoreCase) ||
             s.Name.Contains("Zoom", StringComparison.OrdinalIgnoreCase) ||
             s.Name.Contains("Meet", StringComparison.OrdinalIgnoreCase) ||
             s.Name.Contains("Teams", StringComparison.OrdinalIgnoreCase)));

        if (voiceCallActive)
        {
            foreach (var session in snap.Sessions)
            {
                if (!session.IsActive || session.Pid <= 0) continue;
                bool isVoiceApp = VoiceCallProcesses.Contains(session.Name) ||
                                  session.Name.Contains("Discord", StringComparison.OrdinalIgnoreCase) ||
                                  session.Name.Contains("Zoom", StringComparison.OrdinalIgnoreCase) ||
                                  session.Name.Contains("Meet", StringComparison.OrdinalIgnoreCase) ||
                                  session.Name.Contains("Teams", StringComparison.OrdinalIgnoreCase);
                if (isVoiceApp) continue;

                bool isMusicApp = MusicProcesses.Any(m => session.Name.Contains(m, StringComparison.OrdinalIgnoreCase));
                if (!isMusicApp) continue;

                lock (_gate)
                {
                    if (!_duckedOriginalVolumes.ContainsKey(session.Pid) && session.VolumePercent > 20)
                    {
                        _duckedOriginalVolumes[session.Pid] = session.VolumePercent;
                        // Duck smoothly to 18% (NEVER mute!)
                        _audio.SetAppAudio(session.Pid, volumePercent: 18, mute: null);
                    }
                }
            }
        }
        else
        {
            RestoreAllDuckedVolumes();
        }
    }

    private void RestoreAllDuckedVolumes()
    {
        List<KeyValuePair<int, int>> toRestore;
        lock (_gate)
        {
            if (_duckedOriginalVolumes.Count == 0) return;
            toRestore = _duckedOriginalVolumes.ToList();
            _duckedOriginalVolumes.Clear();
        }

        foreach (var (pid, originalVol) in toRestore)
        {
            try { _audio.SetAppAudio(pid, volumePercent: originalVol, mute: null); } catch { }
        }
    }

    private void TickHangDetector()
    {
        if (_apiHost is null || _apiHost.ConnectedWebSocketCount == 0) return;

        var toNotify = EvaluateHangDetectorTick(
            _windows.ListActiveWindows(),
            hwnd => IsHungAppWindow(new IntPtr(hwnd)),
            DateTimeOffset.UtcNow);

        foreach (var w in toNotify)
        {
            var payload = JsonSerializer.Serialize(new
            {
                type = "hung_app_detected",
                pid = w.Pid,
                hwnd = w.Hwnd,
                processName = w.ProcessName,
                title = w.Title
            });
            _apiHost.BroadcastState(payload);
        }
    }

    /// <summary>
    /// Evaluates one 2.5s hang-detector tick:
    /// - Pauses completely (and clears transient counters) while a game is active.
    /// - Skips protected processes and known game executables (e.g. WuWa, Genshin, StarRail).
    /// - Requires at least 6 consecutive hung ticks (15s) before alerting, resetting immediately if the window responds.
    /// </summary>
    public IReadOnlyList<WindowItemInfo> EvaluateHangDetectorTick(
        IEnumerable<WindowItemInfo> activeWindows,
        Func<long, bool> isHungProbe,
        DateTimeOffset nowUtc,
        bool? isGameActiveOverride = null)
    {
        bool gameActive = isGameActiveOverride ?? GamingCompanionService.IsGameActive();
        if (gameActive)
        {
            lock (_gate)
            {
                _consecutiveHungTicksByHwnd.Clear();
            }
            return Array.Empty<WindowItemInfo>();
        }

        var windows = activeWindows as IList<WindowItemInfo> ?? activeWindows.ToList();
        var activeHwnds = new HashSet<long>();
        var alerts = new List<WindowItemInfo>();

        foreach (var w in windows)
        {
            if (w.Hwnd == 0) continue;
            activeHwnds.Add(w.Hwnd);

            if (w.IsProtected || GamingCompanionService.IsKnownGameProcess(w.ProcessName))
            {
                lock (_gate) _consecutiveHungTicksByHwnd.Remove(w.Hwnd);
                continue;
            }

            bool isHung;
            try
            {
                isHung = isHungProbe(w.Hwnd);
            }
            catch
            {
                isHung = false;
            }

            if (!isHung)
            {
                lock (_gate) _consecutiveHungTicksByHwnd.Remove(w.Hwnd);
                continue;
            }

            bool shouldNotify = false;
            lock (_gate)
            {
                var nextCount = _consecutiveHungTicksByHwnd.TryGetValue(w.Hwnd, out var prev) ? prev + 1 : 1;
                _consecutiveHungTicksByHwnd[w.Hwnd] = nextCount;

                if (nextCount >= RequiredConsecutiveHungTicks &&
                    (!_reportedHungPids.TryGetValue(w.Pid, out var lastAt) ||
                     (nowUtc - lastAt).TotalSeconds >= HungNotifyCooldownSeconds))
                {
                    _reportedHungPids[w.Pid] = nowUtc;
                    shouldNotify = true;
                }
            }

            if (shouldNotify)
            {
                alerts.Add(w);
            }
        }

        // Prune counters for windows that were closed since the last tick
        lock (_gate)
        {
            if (_consecutiveHungTicksByHwnd.Count > 0)
            {
                var staleHwnds = _consecutiveHungTicksByHwnd.Keys.Where(h => !activeHwnds.Contains(h)).ToList();
                foreach (var h in staleHwnds)
                {
                    _consecutiveHungTicksByHwnd.Remove(h);
                }
            }
        }

        return alerts;
    }

    private bool GetBool(string key, bool defaultVal)
    {
        var raw = _db.GetPref(PrefPrefix + key);
        return bool.TryParse(raw, out var b) ? b : defaultVal;
    }

    private void SetBool(string key, bool val)
    {
        _db.SetPref(PrefPrefix + key, val ? "true" : "false");
    }

    [DllImport("user32.dll")]
    private static extern bool IsHungAppWindow(IntPtr hWnd);

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        lock (_gate)
        {
            _bgTimer?.Dispose();
            _bgTimer = null;
        }
        RestoreAllDuckedVolumes();
    }
}
