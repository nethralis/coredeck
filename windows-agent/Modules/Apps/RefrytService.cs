using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Modules.Deck;
using Microsoft.Win32;
using NAudio.CoreAudioApi;
using Windows.Media;
using Windows.Media.Control;

namespace CoreDeck.Agent.Modules.Apps;

public sealed record RefrytTrackInfo(
    string VideoId,
    string Title,
    string Artist,
    string? Album,
    int DurationSec,
    string? ThumbnailUrl,
    long? PlayedAtUnix = null,
    int? ListenedSec = null);

public sealed record RefrytSnapshot(
    bool Installed,
    int CurrentIndex,
    double PositionSec,
    int VolumePercent,
    bool Muted,
    bool Shuffle,
    string Repeat,
    RefrytTrackInfo? NowPlaying,
    IReadOnlyList<RefrytTrackInfo> Queue,
    IReadOnlyList<RefrytTrackInfo> Liked,
    bool IsRunning = false,
    bool IsPlaying = false,
    string PlaybackStatus = "stopped",
    double DurationSec = 0,
    long PositionUpdatedAtMs = 0,
    bool SmtcConnected = false,
    bool CanSeek = false,
    bool PerAppVolumeAvailable = false,
    int? ProcessId = null,
    IReadOnlyList<RefrytTrackInfo>? Recent = null,
    int TotalQueueCount = 0,
    int TotalLikedCount = 0,
    int TotalRecentCount = 0);

public sealed record RefrytSmtcState(
    bool Connected,
    string? SourceAppUserModelId,
    bool IsPlaying,
    string PlaybackStatus,
    string? Title,
    string? Artist,
    string? Album,
    double PositionSec,
    double DurationSec,
    DateTimeOffset? LastUpdatedUtc,
    bool? Shuffle,
    string? Repeat,
    bool CanSeek);

public sealed record RefrytAudioSessionState(
    bool Available,
    int VolumePercent,
    bool Muted,
    int? Pid);

public sealed record RefrytActionResult(
    bool Ok,
    string Message,
    bool FallbackUsed = false,
    double? PositionSec = null,
    int? VolumePercent = null,
    bool? Muted = null,
    bool? IsRunning = null);

public interface IRefrytSmtcAdapter : IDisposable
{
    event Action? SessionStateChanged;
    Task<RefrytSmtcState> GetStateAsync(CancellationToken ct = default);
    Task<bool> TryTogglePlayPauseAsync(CancellationToken ct = default);
    Task<bool> TryPlayAsync(CancellationToken ct = default);
    Task<bool> TryPauseAsync(CancellationToken ct = default);
    Task<bool> TrySkipNextAsync(CancellationToken ct = default);
    Task<bool> TrySkipPreviousAsync(CancellationToken ct = default);
    Task<bool> TrySeekAsync(TimeSpan position, CancellationToken ct = default);
    Task<bool> TrySetShuffleAsync(bool enabled, CancellationToken ct = default);
    Task<bool> TrySetRepeatAsync(string repeatMode, CancellationToken ct = default);
    void ResetSession();
}

public interface IRefrytProcessProvider
{
    IReadOnlyList<int> GetRefrytProcessIds();
    IntPtr GetRefrytMainWindowHandle();
    string? FindExecutablePath();
    Task<(bool Ok, string Message)> LaunchAsync(string executablePath, CancellationToken ct = default);
    Task<(bool Ok, string Message)> CloseAllAsync(CancellationToken ct = default);
}

public interface IRefrytAudioSessionAdapter
{
    RefrytAudioSessionState GetSessionState(IReadOnlyList<int> refrytPids);
    bool SetSessionAudio(IReadOnlyList<int> refrytPids, int? volumePercent, bool? mute);
}

/// <summary>
/// Event-driven Refryt companion service combining:
/// - WinRT SMTC strictly scoped to refryt.exe (real-time playback state, timeline/seek, shuffle/repeat, zero global media key spam)
/// - Per-process WASAPI volume/mute scoped to refryt.exe (via AudioMixerService or direct WASAPI fallback)
/// - Full playback.json, liked.json, and plays.jsonl parsing (zero artificial 50/80 caps)
/// - Real-time running status + safe 1-tap launch/close to reclaim VRAM before gaming.
/// </summary>
public sealed class RefrytService : IDisposable
{
    private const uint WmAppCommand = 0x0319;
    private const int AppCommandMediaNextTrack = 11;
    private const int AppCommandMediaPreviousTrack = 12;
    private const int AppCommandMediaPlayPause = 14;
    private const int AppCommandMediaFastForward = 49;
    private const int AppCommandMediaRewind = 50;

    private readonly string _configDir;
    private readonly IRefrytSmtcAdapter _smtc;
    private readonly IRefrytProcessProvider _processProvider;
    private readonly IRefrytAudioSessionAdapter? _customAudioAdapter;
    private readonly Func<DateTimeOffset> _clock;
    private readonly object _gate = new();
    private AudioMixerService? _audioMixer;
    private FileSystemWatcher? _watcher;
    private System.Threading.Timer? _debounceTimer;
    private LocalApiHost? _apiHost;
    private bool _disposed;

    public RefrytService(
        string? configDir = null,
        AudioMixerService? audioMixer = null,
        IRefrytSmtcAdapter? smtcAdapter = null,
        IRefrytProcessProvider? processProvider = null,
        IRefrytAudioSessionAdapter? audioAdapter = null,
        Func<DateTimeOffset>? clock = null)
    {
        _configDir = configDir ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "refryt",
            "config");
        _audioMixer = audioMixer;
        _smtc = smtcAdapter ?? new WindowsRefrytSmtcAdapter();
        _processProvider = processProvider ?? new SystemRefrytProcessProvider();
        _customAudioAdapter = audioAdapter;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _smtc.SessionStateChanged += OnSmtcSessionStateChanged;
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    public void AttachAudioMixer(AudioMixerService audioMixer)
    {
        _audioMixer = audioMixer;
    }

    public void StartWatching()
    {
        if (_watcher is null && Directory.Exists(_configDir))
        {
            try
            {
                _watcher = new FileSystemWatcher(_configDir, "*.*")
                {
                    NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName,
                    EnableRaisingEvents = true
                };
                _watcher.Changed += OnConfigFileEvent;
                _watcher.Created += OnConfigFileEvent;
                _watcher.Renamed += OnConfigFileEvent;
            }
            catch { }
        }

        // Warm WinRT SMTC listener lazily in background (never blocks UI thread, 0% GPU).
        _ = Task.Run(async () =>
        {
            try
            {
                if (_processProvider.GetRefrytProcessIds().Count > 0)
                {
                    await _smtc.GetStateAsync();
                }
            }
            catch { }
        });
    }

    private void OnConfigFileEvent(object sender, FileSystemEventArgs e)
    {
        if (!string.Equals(e.Name, "playback.json", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(e.Name, "liked.json", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(e.Name, "plays.jsonl", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        ScheduleBroadcast(240);
    }

    private void OnSmtcSessionStateChanged()
    {
        ScheduleBroadcast(160);
    }

    private void ScheduleBroadcast(int delayMs)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _debounceTimer?.Dispose();
            _debounceTimer = new System.Threading.Timer(_ => BroadcastUpdate(), null, delayMs, Timeout.Infinite);
        }
    }

    private void BroadcastUpdate()
    {
        if (_apiHost is null || _apiHost.ConnectedWebSocketCount == 0) return;
        try
        {
            var snap = GetSnapshot();
            var json = JsonSerializer.Serialize(new
            {
                type = "refryt_update",
                isRunning = snap.IsRunning,
                isPlaying = snap.IsPlaying,
                playbackStatus = snap.PlaybackStatus,
                currentIndex = snap.CurrentIndex,
                positionSec = snap.PositionSec,
                durationSec = snap.DurationSec,
                positionUpdatedAtMs = snap.PositionUpdatedAtMs,
                volumePercent = snap.VolumePercent,
                muted = snap.Muted,
                shuffle = snap.Shuffle,
                repeat = snap.Repeat,
                nowPlaying = snap.NowPlaying
            });
            _apiHost.BroadcastState(json);
        }
        catch { }
    }

    public RefrytSnapshot GetSnapshot()
    {
        return GetSnapshotAsync().GetAwaiter().GetResult();
    }

    public async Task<RefrytSnapshot> GetSnapshotAsync(CancellationToken ct = default)
    {
        var playbackPath = Path.Combine(_configDir, "playback.json");
        var likedPath = Path.Combine(_configDir, "liked.json");
        var playsPath = Path.Combine(_configDir, "plays.jsonl");

        var pids = _processProvider.GetRefrytProcessIds();
        var isRunning = pids.Count > 0;
        var exePath = _processProvider.FindExecutablePath();
        var installed = isRunning
            || !string.IsNullOrWhiteSpace(exePath)
            || (Directory.Exists(_configDir) && (File.Exists(playbackPath) || File.Exists(likedPath) || File.Exists(playsPath)));

        int persistedIdx = -1;
        double persistedPosSec = 0;
        int persistedVolPct = 50;
        bool persistedMuted = false;
        bool persistedShuffle = false;
        string persistedRepeat = "off";
        var queue = new List<RefrytTrackInfo>();
        var liked = new List<RefrytTrackInfo>();

        if (File.Exists(playbackPath))
        {
            try
            {
                using var fs = new FileStream(playbackPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                using var doc = JsonDocument.Parse(fs);
                var root = doc.RootElement;

                if (root.TryGetProperty("current", out var curEl) && curEl.ValueKind == JsonValueKind.Number)
                    persistedIdx = curEl.GetInt32();
                if (root.TryGetProperty("position", out var posEl) && posEl.ValueKind == JsonValueKind.Number)
                    persistedPosSec = Math.Max(0, posEl.GetDouble());
                if (root.TryGetProperty("volume", out var volEl) && volEl.ValueKind == JsonValueKind.Number)
                    persistedVolPct = Math.Clamp((int)Math.Round(volEl.GetDouble()), 0, 100);
                if (root.TryGetProperty("muted", out var mutEl) && (mutEl.ValueKind == JsonValueKind.True || mutEl.ValueKind == JsonValueKind.False))
                    persistedMuted = mutEl.GetBoolean();
                if (root.TryGetProperty("shuffle", out var shEl) && (shEl.ValueKind == JsonValueKind.True || shEl.ValueKind == JsonValueKind.False))
                    persistedShuffle = shEl.GetBoolean();
                if (root.TryGetProperty("repeat", out var repEl) && repEl.ValueKind == JsonValueKind.String)
                    persistedRepeat = NormalizeRepeatMode(repEl.GetString());

                if (root.TryGetProperty("queue", out var qEl) && qEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in qEl.EnumerateArray())
                    {
                        var track = ParseTrack(item);
                        if (track is not null) queue.Add(track);
                    }
                }
            }
            catch { }
        }

        if (File.Exists(likedPath))
        {
            try
            {
                using var fs = new FileStream(likedPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                using var doc = JsonDocument.Parse(fs);
                if (doc.RootElement.TryGetProperty("tracks", out var tEl) && tEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in tEl.EnumerateArray())
                    {
                        var track = ParseTrack(item);
                        if (track is not null) liked.Add(track);
                    }
                }
            }
            catch { }
        }

        var recent = ParsePlaysJsonlFile(playsPath);
        var nowUtc = _clock();

        // Strictly sanitize playback state when refryt.exe is NOT running (never show stale Playing!)
        if (!isRunning)
        {
            _smtc.ResetSession();
            var resolvedPersistedIdx = (persistedIdx >= 0 && persistedIdx < queue.Count)
                ? persistedIdx
                : (queue.Count > 0 ? 0 : -1);
            var lastKnownTrack = (resolvedPersistedIdx >= 0 && resolvedPersistedIdx < queue.Count)
                ? queue[resolvedPersistedIdx]
                : null;
            return new RefrytSnapshot(
                Installed: installed,
                CurrentIndex: resolvedPersistedIdx,
                PositionSec: persistedPosSec,
                VolumePercent: persistedVolPct,
                Muted: persistedMuted,
                Shuffle: persistedShuffle,
                Repeat: persistedRepeat,
                NowPlaying: lastKnownTrack,
                Queue: queue,
                Liked: liked,
                IsRunning: false,
                IsPlaying: false,
                PlaybackStatus: "stopped",
                DurationSec: lastKnownTrack?.DurationSec ?? 0,
                PositionUpdatedAtMs: nowUtc.ToUnixTimeMilliseconds(),
                SmtcConnected: false,
                CanSeek: false,
                PerAppVolumeAvailable: false,
                ProcessId: null,
                Recent: recent,
                TotalQueueCount: queue.Count,
                TotalLikedCount: liked.Count,
                TotalRecentCount: recent.Count);
        }

        // Refryt IS running: merge live SMTC state + live per-app WASAPI audio session!
        RefrytSmtcState smtc = EmptySmtcState;
        try
        {
            using var smtcCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            smtcCts.CancelAfter(400);
            smtc = await _smtc.GetStateAsync(smtcCts.Token);
        }
        catch { }

        var resolvedIdx = ResolveActiveQueueIndex(queue, persistedIdx, smtc.Title, smtc.Artist);
        RefrytTrackInfo? matchedTrack = (resolvedIdx >= 0 && resolvedIdx < queue.Count) ? queue[resolvedIdx] : null;

        if (smtc.Connected && !string.IsNullOrWhiteSpace(smtc.Title))
        {
            // Check if queue match agrees with SMTC title; if not, enrich from liked/recent or build from SMTC
            if (matchedTrack is null || !TitlesMatchLoosely(matchedTrack.Title, smtc.Title))
            {
                matchedTrack = FindMatchingTrack(liked, smtc.Title, smtc.Artist)
                    ?? FindMatchingTrack(recent, smtc.Title, smtc.Artist)
                    ?? new RefrytTrackInfo(
                        VideoId: string.Empty,
                        Title: smtc.Title.Trim(),
                        Artist: string.IsNullOrWhiteSpace(smtc.Artist) ? "Unknown Artist" : smtc.Artist.Trim(),
                        Album: string.IsNullOrWhiteSpace(smtc.Album) ? null : smtc.Album.Trim(),
                        DurationSec: smtc.DurationSec > 0 ? (int)Math.Round(smtc.DurationSec) : 0,
                        ThumbnailUrl: null);
            }
        }
        else if (matchedTrack is null && queue.Count > 0)
        {
            matchedTrack = queue[0];
            resolvedIdx = 0;
        }

        var isPlaying = smtc.Connected && smtc.IsPlaying;
        var playbackStatus = smtc.Connected ? smtc.PlaybackStatus : "paused";
        var durationSec = smtc.Connected && smtc.DurationSec > 0
            ? smtc.DurationSec
            : (matchedTrack?.DurationSec ?? 0);
        var effectivePos = smtc.Connected
            ? ComputeEffectivePositionSec(smtc.PositionSec, durationSec, isPlaying, smtc.LastUpdatedUtc, nowUtc)
            : persistedPosSec;

        var shuffle = smtc.Connected && smtc.Shuffle.HasValue ? smtc.Shuffle.Value : persistedShuffle;
        var repeat = smtc.Connected && !string.IsNullOrWhiteSpace(smtc.Repeat)
            ? NormalizeRepeatMode(smtc.Repeat)
            : persistedRepeat;

        // Per-app WASAPI volume strictly scoped to refryt.exe
        var audioState = ReadPerAppAudioState(pids);
        var volumePct = audioState.Available ? audioState.VolumePercent : persistedVolPct;
        var muted = audioState.Available ? audioState.Muted : persistedMuted;

        return new RefrytSnapshot(
            Installed: installed,
            CurrentIndex: resolvedIdx,
            PositionSec: Math.Round(effectivePos, 2),
            VolumePercent: volumePct,
            Muted: muted,
            Shuffle: shuffle,
            Repeat: repeat,
            NowPlaying: matchedTrack,
            Queue: queue,
            Liked: liked,
            IsRunning: true,
            IsPlaying: isPlaying,
            PlaybackStatus: playbackStatus,
            DurationSec: Math.Round(durationSec, 2),
            PositionUpdatedAtMs: nowUtc.ToUnixTimeMilliseconds(),
            SmtcConnected: smtc.Connected,
            CanSeek: smtc.Connected && smtc.CanSeek,
            PerAppVolumeAvailable: audioState.Available,
            ProcessId: audioState.Pid ?? pids[0],
            Recent: recent,
            TotalQueueCount: queue.Count,
            TotalLikedCount: liked.Count,
            TotalRecentCount: recent.Count);
    }

    public (bool Ok, string Message) JumpToQueueIndex(int targetIndex, InputService _)
    {
        var res = JumpToQueueIndexAsync(targetIndex).GetAwaiter().GetResult();
        return (res.Ok, res.Message);
    }

    public async Task<RefrytActionResult> JumpToQueueIndexAsync(int targetIndex, CancellationToken ct = default)
    {
        var snap = await GetSnapshotAsync(ct);
        if (!snap.Installed || snap.Queue.Count == 0)
        {
            return new RefrytActionResult(false, "Queue Refryt kosong atau Refryt belum ditemukan.", IsRunning: snap.IsRunning);
        }

        var clampedTarget = Math.Clamp(targetIndex, 0, snap.Queue.Count - 1);
        var targetTrack = snap.Queue[clampedTarget];

        if (!snap.IsRunning)
        {
            var updated = TryUpdatePlaybackJsonCurrentIndex(clampedTarget);
            if (!updated)
            {
                return new RefrytActionResult(false, "Refryt sedang tidak berjalan dan gagal memperbarui playback.json.", IsRunning: false);
            }
            var launch = await LaunchAsync(ct);
            return new RefrytActionResult(
                launch.Ok,
                launch.Ok ? $"Membuka Refryt di lagu {targetTrack.Title}." : launch.Message,
                IsRunning: launch.IsRunning);
        }

        var current = snap.CurrentIndex >= 0 ? snap.CurrentIndex : 0;
        var delta = clampedTarget - current;
        if (delta == 0)
        {
            if (!snap.IsPlaying)
            {
                await _smtc.TryPlayAsync(ct);
            }
            return new RefrytActionResult(true, $"Sudah memutar {targetTrack.Title}.", IsRunning: true);
        }

        var steps = Math.Min(Math.Abs(delta), 30);
        var forward = delta > 0;
        var anySent = false;

        for (int i = 0; i < steps; i++)
        {
            ct.ThrowIfCancellationRequested();
            var sent = forward
                ? await _smtc.TrySkipNextAsync(ct)
                : await _smtc.TrySkipPreviousAsync(ct);

            if (!sent)
            {
                sent = TrySendTargetedAppCommand(forward ? AppCommandMediaNextTrack : AppCommandMediaPreviousTrack);
            }

            if (!sent)
            {
                return new RefrytActionResult(
                    anySent,
                    anySent
                        ? $"Berpindah sebagian ke arah {targetTrack.Title} (SMTC tidak merespons penuh)."
                        : "SMTC Refryt belum siap menerima perintah pindah lagu.",
                    IsRunning: true);
            }

            anySent = true;
            if (i + 1 < steps)
            {
                await Task.Delay(110, ct);
            }
        }

        ScheduleBroadcast(180);
        return new RefrytActionResult(true, $"Berpindah ke {targetTrack.Title}.", IsRunning: true);
    }

    public async Task<RefrytActionResult> ControlAsync(
        string? action,
        bool? shuffleOverride = null,
        string? repeatOverride = null,
        CancellationToken ct = default)
    {
        var act = (action ?? string.Empty).Trim().ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(act))
        {
            return new RefrytActionResult(false, "Aksi Refryt tidak boleh kosong.");
        }

        if (act == "launch" || act == "open")
        {
            return await LaunchAsync(ct);
        }
        if (act == "close" || act == "stop_app")
        {
            return await CloseAsync(ct);
        }

        var pids = _processProvider.GetRefrytProcessIds();
        if (pids.Count == 0)
        {
            return new RefrytActionResult(false, "Refryt sedang tidak berjalan.", IsRunning: false);
        }

        switch (act)
        {
            case "play_pause":
            case "toggle":
            {
                var ok = await _smtc.TryTogglePlayPauseAsync(ct)
                    || TrySendTargetedAppCommand(AppCommandMediaPlayPause);
                if (ok) ScheduleBroadcast(120);
                return new RefrytActionResult(ok, ok ? "Play/Pause dikirim ke Refryt." : "Gagal mengirim Play/Pause ke Refryt.", IsRunning: true);
            }
            case "play":
            {
                var ok = await _smtc.TryPlayAsync(ct)
                    || await _smtc.TryTogglePlayPauseAsync(ct)
                    || TrySendTargetedAppCommand(AppCommandMediaPlayPause);
                if (ok) ScheduleBroadcast(120);
                return new RefrytActionResult(ok, ok ? "Memutar Refryt." : "Gagal memutar Refryt.", IsRunning: true);
            }
            case "pause":
            {
                var ok = await _smtc.TryPauseAsync(ct)
                    || await _smtc.TryTogglePlayPauseAsync(ct)
                    || TrySendTargetedAppCommand(AppCommandMediaPlayPause);
                if (ok) ScheduleBroadcast(120);
                return new RefrytActionResult(ok, ok ? "Refryt dijeda." : "Gagal menjeda Refryt.", IsRunning: true);
            }
            case "next":
            {
                var ok = await _smtc.TrySkipNextAsync(ct)
                    || TrySendTargetedAppCommand(AppCommandMediaNextTrack);
                if (ok) ScheduleBroadcast(150);
                return new RefrytActionResult(ok, ok ? "Lagu berikutnya." : "Gagal skip ke lagu berikutnya.", IsRunning: true);
            }
            case "prev":
            case "previous":
            {
                var ok = await _smtc.TrySkipPreviousAsync(ct)
                    || TrySendTargetedAppCommand(AppCommandMediaPreviousTrack);
                if (ok) ScheduleBroadcast(150);
                return new RefrytActionResult(ok, ok ? "Lagu sebelumnya." : "Gagal kembali ke lagu sebelumnya.", IsRunning: true);
            }
            case "shuffle":
            {
                var snap = await GetSnapshotAsync(ct);
                var nextShuffle = shuffleOverride ?? !snap.Shuffle;
                var ok = await _smtc.TrySetShuffleAsync(nextShuffle, ct);
                if (ok) ScheduleBroadcast(150);
                return new RefrytActionResult(
                    ok,
                    ok ? (nextShuffle ? "Shuffle aktif." : "Shuffle dimatikan.") : "SMTC Refryt menolak ubah Shuffle.",
                    IsRunning: true);
            }
            case "repeat":
            {
                var snap = await GetSnapshotAsync(ct);
                var targetRepeat = !string.IsNullOrWhiteSpace(repeatOverride)
                    ? NormalizeRepeatMode(repeatOverride)
                    : NextRepeatMode(snap.Repeat);
                var ok = await _smtc.TrySetRepeatAsync(targetRepeat, ct);
                if (ok) ScheduleBroadcast(150);
                return new RefrytActionResult(
                    ok,
                    ok ? $"Repeat: {targetRepeat}." : "SMTC Refryt menolak ubah Repeat.",
                    IsRunning: true);
            }
            case "seek_forward":
                return await SeekAsync(positionSec: null, deltaSec: 5.0, ct);
            case "seek_back":
                return await SeekAsync(positionSec: null, deltaSec: -5.0, ct);
            case "vol_up":
            {
                var cur = ReadPerAppAudioState(pids);
                var nextVol = Math.Clamp((cur.Available ? cur.VolumePercent : 50) + 5, 0, 100);
                return await SetVolumeAsync(nextVol, mute: false, toggleMute: false, ct);
            }
            case "vol_down":
            {
                var cur = ReadPerAppAudioState(pids);
                var nextVol = Math.Clamp((cur.Available ? cur.VolumePercent : 50) - 5, 0, 100);
                return await SetVolumeAsync(nextVol, mute: null, toggleMute: false, ct);
            }
            case "mute":
                return await SetVolumeAsync(volumePercent: null, mute: null, toggleMute: true, ct);
            default:
                return new RefrytActionResult(false, "Aksi Refryt tidak valid.", IsRunning: true);
        }
    }

    public async Task<RefrytActionResult> SeekAsync(double? positionSec, double? deltaSec = null, CancellationToken ct = default)
    {
        var pids = _processProvider.GetRefrytProcessIds();
        if (pids.Count == 0)
        {
            return new RefrytActionResult(false, "Refryt sedang tidak berjalan.", IsRunning: false);
        }

        var snap = await GetSnapshotAsync(ct);
        var duration = snap.DurationSec > 0 ? snap.DurationSec : (snap.NowPlaying?.DurationSec ?? 0);
        double targetSec;
        if (positionSec.HasValue)
        {
            targetSec = positionSec.Value;
        }
        else if (deltaSec.HasValue)
        {
            targetSec = snap.PositionSec + deltaSec.Value;
        }
        else
        {
            return new RefrytActionResult(false, "Posisi seek tidak valid.", IsRunning: true);
        }

        targetSec = duration > 0 ? Math.Clamp(targetSec, 0, duration) : Math.Max(0, targetSec);

        // Primary path: direct SMTC position seek
        if (snap.CanSeek)
        {
            var directOk = await _smtc.TrySeekAsync(TimeSpan.FromSeconds(targetSec), ct);
            if (directOk)
            {
                ScheduleBroadcast(120);
                return new RefrytActionResult(true, $"Posisi dipindah ke {FormatTime(targetSec)}.", FallbackUsed: false, PositionSec: Math.Round(targetSec, 2), IsRunning: true);
            }
        }

        // Fallback path: ±5s skip if direct seek isn't supported by SMTC session
        var direction = (deltaSec ?? (targetSec - snap.PositionSec)) >= 0 ? 1 : -1;
        var stepSec = direction > 0 ? 5.0 : -5.0;
        var fallbackTarget = duration > 0
            ? Math.Clamp(snap.PositionSec + stepSec, 0, duration)
            : Math.Max(0, snap.PositionSec + stepSec);

        var stepSeekOk = await _smtc.TrySeekAsync(TimeSpan.FromSeconds(fallbackTarget), ct);
        if (stepSeekOk)
        {
            ScheduleBroadcast(120);
            return new RefrytActionResult(
                true,
                $"Seek langsung tidak didukung; geser {(direction > 0 ? "+5" : "-5")} detik.",
                FallbackUsed: true,
                PositionSec: Math.Round(fallbackTarget, 2),
                IsRunning: true);
        }

        var appCmdOk = TrySendTargetedAppCommand(direction > 0 ? AppCommandMediaFastForward : AppCommandMediaRewind);
        if (appCmdOk)
        {
            ScheduleBroadcast(150);
            return new RefrytActionResult(
                true,
                $"Seek fallback {(direction > 0 ? "+5" : "-5")} detik dikirim ke Refryt.",
                FallbackUsed: true,
                PositionSec: Math.Round(fallbackTarget, 2),
                IsRunning: true);
        }

        return new RefrytActionResult(false, "Refryt belum mendukung seek pada sesi saat ini.", FallbackUsed: true, PositionSec: snap.PositionSec, IsRunning: true);
    }

    public Task<RefrytActionResult> SetVolumeAsync(
        int? volumePercent,
        bool? mute = null,
        bool toggleMute = false,
        CancellationToken ct = default)
    {
        var pids = _processProvider.GetRefrytProcessIds();
        if (pids.Count == 0)
        {
            return Task.FromResult(new RefrytActionResult(false, "Refryt sedang tidak berjalan.", IsRunning: false));
        }

        var current = ReadPerAppAudioState(pids);
        if (!current.Available)
        {
            return Task.FromResult(new RefrytActionResult(
                false,
                "Sesi audio Refryt belum aktif di Windows Volume Mixer (putar lagu sebentar dulu).",
                VolumePercent: current.VolumePercent,
                Muted: current.Muted,
                IsRunning: true));
        }

        int? clampedVol = volumePercent.HasValue ? Math.Clamp(volumePercent.Value, 0, 100) : null;
        bool? targetMute = toggleMute ? !current.Muted : mute;

        var ok = WritePerAppAudioState(pids, clampedVol, targetMute);
        if (!ok)
        {
            return Task.FromResult(new RefrytActionResult(
                false,
                "Gagal mengatur volume per-app Refryt.",
                VolumePercent: current.VolumePercent,
                Muted: current.Muted,
                IsRunning: true));
        }

        var updated = ReadPerAppAudioState(pids);
        ScheduleBroadcast(120);
        return Task.FromResult(new RefrytActionResult(
            true,
            updated.Muted ? "Refryt di-mute." : $"Volume Refryt {updated.VolumePercent}%.",
            VolumePercent: updated.VolumePercent,
            Muted: updated.Muted,
            IsRunning: true));
    }

    public async Task<RefrytActionResult> PlayTrackAsync(
        string? videoId,
        string? title,
        string? artist = null,
        CancellationToken ct = default)
    {
        var cleanVid = (videoId ?? string.Empty).Trim();
        var cleanTitle = (title ?? string.Empty).Trim();
        var cleanArtist = (artist ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(cleanVid) && string.IsNullOrWhiteSpace(cleanTitle))
        {
            return new RefrytActionResult(false, "Track tidak valid.");
        }

        var snap = await GetSnapshotAsync(ct);

        // 1. Check if track is already in the current queue -> direct jump!
        int queueIdx = FindTrackIndex(snap.Queue, cleanVid, cleanTitle, cleanArtist);
        if (queueIdx >= 0)
        {
            return await JumpToQueueIndexAsync(queueIdx, ct);
        }

        // 2. Otherwise locate full track metadata from Liked or Recent
        var track = FindTrackByIdOrTitle(snap.Liked, cleanVid, cleanTitle, cleanArtist)
            ?? FindTrackByIdOrTitle(snap.Recent ?? Array.Empty<RefrytTrackInfo>(), cleanVid, cleanTitle, cleanArtist)
            ?? (!string.IsNullOrWhiteSpace(cleanVid)
                ? new RefrytTrackInfo(cleanVid, string.IsNullOrWhiteSpace(cleanTitle) ? cleanVid : cleanTitle, string.IsNullOrWhiteSpace(cleanArtist) ? "Unknown Artist" : cleanArtist, null, 0, null)
                : null);

        if (track is null || string.IsNullOrWhiteSpace(track.VideoId))
        {
            return new RefrytActionResult(false, "Track tidak ditemukan di Queue, Liked, atau Recent.", IsRunning: snap.IsRunning);
        }

        // If Refryt is running, close gracefully first so Refryt flushes playback.json cleanly before we prepend the track.
        if (snap.IsRunning)
        {
            var closeRes = await CloseAsync(ct);
            if (!closeRes.Ok)
            {
                return new RefrytActionResult(false, $"Gagal memuat ulang Refryt untuk memutar {track.Title}: {closeRes.Message}", IsRunning: true);
            }
            await Task.Delay(250, ct);
        }

        var prepended = TryPrependTrackToPlaybackJson(track);
        if (!prepended)
        {
            return new RefrytActionResult(false, $"Gagal menambahkan {track.Title} ke queue Refryt.", IsRunning: false);
        }

        var launchRes = await LaunchAsync(ct);
        if (!launchRes.Ok)
        {
            return new RefrytActionResult(false, launchRes.Message, IsRunning: false);
        }

        // Briefly wait for SMTC session to appear and start playback
        for (int i = 0; i < 8; i++)
        {
            await Task.Delay(300, ct);
            var st = await _smtc.GetStateAsync(ct);
            if (st.Connected)
            {
                if (!st.IsPlaying)
                {
                    await _smtc.TryPlayAsync(ct);
                }
                break;
            }
        }

        ScheduleBroadcast(200);
        return new RefrytActionResult(true, $"Memutar {track.Title} di Refryt.", IsRunning: true);
    }

    public async Task<RefrytActionResult> LaunchAsync(CancellationToken ct = default)
    {
        if (_processProvider.GetRefrytProcessIds().Count > 0)
        {
            return new RefrytActionResult(true, "Refryt sudah berjalan.", IsRunning: true);
        }

        var exePath = _processProvider.FindExecutablePath();
        if (string.IsNullOrWhiteSpace(exePath))
        {
            return new RefrytActionResult(false, "Executable refryt.exe tidak ditemukan di PC.", IsRunning: false);
        }

        var (ok, msg) = await _processProvider.LaunchAsync(exePath, ct);
        if (ok)
        {
            ScheduleBroadcast(350);
        }
        return new RefrytActionResult(ok, msg, IsRunning: ok);
    }

    public async Task<RefrytActionResult> CloseAsync(CancellationToken ct = default)
    {
        if (_processProvider.GetRefrytProcessIds().Count == 0)
        {
            _smtc.ResetSession();
            return new RefrytActionResult(true, "Refryt sudah tertutup.", IsRunning: false);
        }

        var (ok, msg) = await _processProvider.CloseAllAsync(ct);
        _smtc.ResetSession();
        ScheduleBroadcast(180);
        return new RefrytActionResult(ok, msg, IsRunning: !ok && _processProvider.GetRefrytProcessIds().Count > 0);
    }

    // --- Pure testable helpers ---

    public static bool IsRefrytAumid(string? sourceAppUserModelId)
    {
        if (string.IsNullOrWhiteSpace(sourceAppUserModelId)) return false;
        return sourceAppUserModelId.Contains("refryt", StringComparison.OrdinalIgnoreCase);
    }

    public static double ComputeEffectivePositionSec(
        double basePositionSec,
        double durationSec,
        bool isPlaying,
        DateTimeOffset? lastUpdatedUtc,
        DateTimeOffset nowUtc)
    {
        var pos = Math.Max(0, basePositionSec);
        if (isPlaying && lastUpdatedUtc.HasValue && lastUpdatedUtc.Value.Year >= 2000)
        {
            var elapsed = (nowUtc - lastUpdatedUtc.Value).TotalSeconds;
            if (elapsed > 0 && elapsed < 86400)
            {
                pos += elapsed;
            }
        }
        if (durationSec > 0)
        {
            pos = Math.Clamp(pos, 0, durationSec);
        }
        return pos;
    }

    public static int ResolveActiveQueueIndex(
        IReadOnlyList<RefrytTrackInfo> queue,
        int persistedIndex,
        string? liveTitle,
        string? liveArtist)
    {
        if (queue.Count == 0) return -1;

        var clampedPersisted = (persistedIndex >= 0 && persistedIndex < queue.Count) ? persistedIndex : 0;
        if (string.IsNullOrWhiteSpace(liveTitle))
        {
            return clampedPersisted;
        }

        var targetTitle = NormalizeLookup(liveTitle);
        var targetArtist = NormalizeLookup(liveArtist);

        // 1. Exact title + artist match (pick closest to persistedIndex on duplicates)
        int bestExactBoth = -1;
        int bestExactBothDist = int.MaxValue;
        // 2. Exact title match (closest to persistedIndex)
        int bestTitle = -1;
        int bestTitleDist = int.MaxValue;
        // 3. Loose containment match (closest to persistedIndex)
        int bestLoose = -1;
        int bestLooseDist = int.MaxValue;

        for (int i = 0; i < queue.Count; i++)
        {
            var item = queue[i];
            var qTitle = NormalizeLookup(item.Title);
            if (string.IsNullOrEmpty(qTitle)) continue;
            var dist = Math.Abs(i - clampedPersisted);

            if (qTitle == targetTitle)
            {
                if (dist < bestTitleDist)
                {
                    bestTitleDist = dist;
                    bestTitle = i;
                }

                if (!string.IsNullOrEmpty(targetArtist))
                {
                    var qArtist = NormalizeLookup(item.Artist);
                    if (qArtist == targetArtist || qArtist.Contains(targetArtist, StringComparison.Ordinal) || targetArtist.Contains(qArtist, StringComparison.Ordinal))
                    {
                        if (dist < bestExactBothDist)
                        {
                            bestExactBothDist = dist;
                            bestExactBoth = i;
                        }
                    }
                }
            }
            else if (qTitle.Contains(targetTitle, StringComparison.Ordinal) || targetTitle.Contains(qTitle, StringComparison.Ordinal))
            {
                if (dist < bestLooseDist)
                {
                    bestLooseDist = dist;
                    bestLoose = i;
                }
            }
        }

        if (bestExactBoth >= 0) return bestExactBoth;
        if (bestTitle >= 0) return bestTitle;
        if (bestLoose >= 0) return bestLoose;
        return clampedPersisted;
    }

    public static string NormalizeRepeatMode(string? mode)
    {
        return (mode ?? string.Empty).Trim().ToLowerInvariant() switch
        {
            "one" or "track" => "one",
            "all" or "list" => "all",
            _ => "off"
        };
    }

    public static string NextRepeatMode(string? current)
    {
        return NormalizeRepeatMode(current) switch
        {
            "off" => "all",
            "all" => "one",
            _ => "off"
        };
    }

    public static IReadOnlyList<RefrytTrackInfo> ParsePlaysJsonlFile(string playsJsonlPath)
    {
        if (!File.Exists(playsJsonlPath)) return Array.Empty<RefrytTrackInfo>();
        try
        {
            using var fs = new FileStream(playsJsonlPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var reader = new StreamReader(fs);
            return ParsePlaysJsonlText(reader.ReadToEnd());
        }
        catch
        {
            return Array.Empty<RefrytTrackInfo>();
        }
    }

    public static IReadOnlyList<RefrytTrackInfo> ParsePlaysJsonlText(string jsonlText)
    {
        if (string.IsNullOrWhiteSpace(jsonlText)) return Array.Empty<RefrytTrackInfo>();

        var raw = new List<RefrytTrackInfo>();
        using var sr = new StringReader(jsonlText);
        string? line;
        while ((line = sr.ReadLine()) is not null)
        {
            if (string.IsNullOrWhiteSpace(line)) continue;
            try
            {
                using var doc = JsonDocument.Parse(line);
                var track = ParsePlayEntry(doc.RootElement);
                if (track is not null) raw.Add(track);
            }
            catch
            {
                // Skip malformed/partial line safely
            }
        }

        // Most recent first (reverse chronological order, deduplicated by videoId or title|artist)
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var deduped = new List<RefrytTrackInfo>(raw.Count);
        for (int i = raw.Count - 1; i >= 0; i--)
        {
            var item = raw[i];
            var key = !string.IsNullOrWhiteSpace(item.VideoId)
                ? $"v:{item.VideoId}"
                : $"t:{NormalizeLookup(item.Title)}|{NormalizeLookup(item.Artist)}";
            if (seen.Add(key))
            {
                deduped.Add(item);
            }
        }

        return deduped;
    }

    public static RefrytTrackInfo? ParsePlayEntry(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object) return null;

        // Compact plays.jsonl format: v, t, a:[{n,i}], al, d, c, at, l
        // Fallback to standard playback/liked keys if present.
        var vid = GetStringProp(el, "v") ?? GetStringProp(el, "video_id") ?? string.Empty;
        var title = GetStringProp(el, "t") ?? GetStringProp(el, "title") ?? string.Empty;
        if (string.IsNullOrWhiteSpace(title)) return null;

        string artist = ExtractArtists(el, "a", "n")
            ?? ExtractArtists(el, "artists", "name")
            ?? "Unknown Artist";

        string? album = GetStringProp(el, "al") ?? GetStringProp(el, "album");
        int dur = GetIntProp(el, "d") ?? GetIntProp(el, "duration") ?? 0;
        string? thumb = GetStringProp(el, "c") ?? GetStringProp(el, "thumbnail");
        long? playedAt = GetLongProp(el, "at");
        int? listened = GetIntProp(el, "l");

        return new RefrytTrackInfo(vid, title, artist, album, dur, thumb, playedAt, listened);
    }

    public static RefrytTrackInfo? ParseTrack(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object) return null;
        var vid = GetStringProp(el, "video_id") ?? GetStringProp(el, "v") ?? string.Empty;
        var title = GetStringProp(el, "title") ?? GetStringProp(el, "t") ?? string.Empty;
        if (string.IsNullOrWhiteSpace(title)) return null;

        string artist = ExtractArtists(el, "artists", "name")
            ?? ExtractArtists(el, "a", "n")
            ?? "Unknown Artist";

        string? album = GetStringProp(el, "album") ?? GetStringProp(el, "al");
        int dur = GetIntProp(el, "duration") ?? GetIntProp(el, "d") ?? 0;
        string? thumb = GetStringProp(el, "thumbnail") ?? GetStringProp(el, "c");

        return new RefrytTrackInfo(vid, title, artist, album, dur, thumb);
    }

    // --- Private Helpers ---

    private static readonly RefrytSmtcState EmptySmtcState = new(
        Connected: false,
        SourceAppUserModelId: null,
        IsPlaying: false,
        PlaybackStatus: "stopped",
        Title: null,
        Artist: null,
        Album: null,
        PositionSec: 0,
        DurationSec: 0,
        LastUpdatedUtc: null,
        Shuffle: null,
        Repeat: null,
        CanSeek: false);

    private RefrytAudioSessionState ReadPerAppAudioState(IReadOnlyList<int> refrytPids)
    {
        if (refrytPids.Count == 0)
        {
            return new RefrytAudioSessionState(false, 50, false, null);
        }

        if (_customAudioAdapter is not null)
        {
            return _customAudioAdapter.GetSessionState(refrytPids);
        }

        if (_audioMixer is not null)
        {
            try
            {
                var mixerSnap = _audioMixer.GetSnapshot();
                var pidSet = new HashSet<int>(refrytPids);
                AudioAppSessionInfo? match = null;
                foreach (var s in mixerSnap.Sessions)
                {
                    if (pidSet.Contains(s.Pid) || s.Name.Contains("refryt", StringComparison.OrdinalIgnoreCase))
                    {
                        if (match is null || (s.IsActive && !match.IsActive))
                        {
                            match = s;
                        }
                    }
                }
                if (match is not null)
                {
                    return new RefrytAudioSessionState(true, match.VolumePercent, match.Muted, match.Pid);
                }
            }
            catch { }
        }

        // Direct WASAPI per-process lookup fallback (strictly scoped to refrytPids, never Master Volume)
        return ReadWasapiSessionByPids(refrytPids);
    }

    private bool WritePerAppAudioState(IReadOnlyList<int> refrytPids, int? volumePercent, bool? mute)
    {
        if (refrytPids.Count == 0) return false;

        if (_customAudioAdapter is not null)
        {
            return _customAudioAdapter.SetSessionAudio(refrytPids, volumePercent, mute);
        }

        if (_audioMixer is not null)
        {
            var anyUpdated = false;
            foreach (var pid in refrytPids)
            {
                if (_audioMixer.SetAppAudio(pid, volumePercent, mute))
                {
                    anyUpdated = true;
                }
            }
            if (anyUpdated) return true;
        }

        return WriteWasapiSessionByPids(refrytPids, volumePercent, mute);
    }

    private static RefrytAudioSessionState ReadWasapiSessionByPids(IReadOnlyList<int> refrytPids)
    {
        try
        {
            var pidSet = new HashSet<int>(refrytPids);
            using var enumerator = new MMDeviceEnumerator();
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            var sessions = device.AudioSessionManager.Sessions;
            RefrytAudioSessionState? best = null;
            bool bestActive = false;

            for (int i = 0; i < sessions.Count; i++)
            {
                using var session = sessions[i];
                var pid = (int)session.GetProcessID;
                if (!pidSet.Contains(pid)) continue;
                var isActive = session.State == NAudio.CoreAudioApi.Interfaces.AudioSessionState.AudioSessionStateActive;
                var vol = Math.Clamp((int)Math.Round(session.SimpleAudioVolume.Volume * 100f), 0, 100);
                var muted = session.SimpleAudioVolume.Mute;
                if (best is null || (isActive && !bestActive))
                {
                    best = new RefrytAudioSessionState(true, vol, muted, pid);
                    bestActive = isActive;
                }
            }

            return best ?? new RefrytAudioSessionState(false, 50, false, null);
        }
        catch
        {
            return new RefrytAudioSessionState(false, 50, false, null);
        }
    }

    private static bool WriteWasapiSessionByPids(IReadOnlyList<int> refrytPids, int? volumePercent, bool? mute)
    {
        try
        {
            var pidSet = new HashSet<int>(refrytPids);
            using var enumerator = new MMDeviceEnumerator();
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            var sessions = device.AudioSessionManager.Sessions;
            var updated = false;

            for (int i = 0; i < sessions.Count; i++)
            {
                using var session = sessions[i];
                var pid = (int)session.GetProcessID;
                if (!pidSet.Contains(pid)) continue;
                if (volumePercent.HasValue)
                {
                    session.SimpleAudioVolume.Volume = Math.Clamp(volumePercent.Value, 0, 100) / 100f;
                }
                if (mute.HasValue)
                {
                    session.SimpleAudioVolume.Mute = mute.Value;
                }
                updated = true;
            }
            return updated;
        }
        catch
        {
            return false;
        }
    }

    private bool TrySendTargetedAppCommand(int appCommand)
    {
        var hwnd = _processProvider.GetRefrytMainWindowHandle();
        if (hwnd == IntPtr.Zero) return false;
        return PostMessage(hwnd, WmAppCommand, hwnd, (IntPtr)(appCommand << 16));
    }

    private bool TryUpdatePlaybackJsonCurrentIndex(int targetIndex)
    {
        var playbackPath = Path.Combine(_configDir, "playback.json");
        if (!File.Exists(playbackPath)) return false;
        try
        {
            var text = File.ReadAllText(playbackPath);
            var root = JsonNode.Parse(text)?.AsObject();
            if (root is null) return false;
            root["current"] = targetIndex;
            root["position"] = 0.0;
            WriteJsonAtomically(playbackPath, root);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private bool TryPrependTrackToPlaybackJson(RefrytTrackInfo track)
    {
        try
        {
            Directory.CreateDirectory(_configDir);
            var playbackPath = Path.Combine(_configDir, "playback.json");
            JsonObject root;
            if (File.Exists(playbackPath))
            {
                root = JsonNode.Parse(File.ReadAllText(playbackPath))?.AsObject() ?? new JsonObject();
            }
            else
            {
                root = new JsonObject
                {
                    ["version"] = 1,
                    ["repeat"] = "off",
                    ["shuffle"] = false,
                    ["volume"] = 50.0,
                    ["muted"] = false
                };
            }

            var queueNode = root["queue"] as JsonArray ?? new JsonArray();
            var artistArray = new JsonArray();
            foreach (var part in track.Artist.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                artistArray.Add(new JsonObject { ["name"] = part });
            }
            if (artistArray.Count == 0)
            {
                artistArray.Add(new JsonObject { ["name"] = "Unknown Artist" });
            }

            var trackObj = new JsonObject
            {
                ["video_id"] = track.VideoId,
                ["title"] = track.Title,
                ["artists"] = artistArray,
                ["duration"] = track.DurationSec
            };
            if (!string.IsNullOrWhiteSpace(track.Album)) trackObj["album"] = track.Album;
            if (!string.IsNullOrWhiteSpace(track.ThumbnailUrl)) trackObj["thumbnail"] = track.ThumbnailUrl;

            queueNode.Insert(0, trackObj);
            root["queue"] = queueNode;
            root["current"] = 0;
            root["position"] = 0.0;

            WriteJsonAtomically(playbackPath, root);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static void WriteJsonAtomically(string path, JsonNode node)
    {
        var tmp = path + ".coredeck.tmp";
        File.WriteAllText(tmp, node.ToJsonString(new JsonSerializerOptions { WriteIndented = false }));
        File.Move(tmp, path, overwrite: true);
    }

    private static int FindTrackIndex(IReadOnlyList<RefrytTrackInfo> list, string videoId, string title, string artist)
    {
        if (!string.IsNullOrWhiteSpace(videoId))
        {
            for (int i = 0; i < list.Count; i++)
            {
                if (string.Equals(list[i].VideoId, videoId, StringComparison.OrdinalIgnoreCase))
                    return i;
            }
        }
        var normTitle = NormalizeLookup(title);
        var normArtist = NormalizeLookup(artist);
        if (string.IsNullOrEmpty(normTitle)) return -1;

        int fallback = -1;
        for (int i = 0; i < list.Count; i++)
        {
            if (NormalizeLookup(list[i].Title) == normTitle)
            {
                if (string.IsNullOrEmpty(normArtist) || NormalizeLookup(list[i].Artist) == normArtist)
                    return i;
                if (fallback < 0) fallback = i;
            }
        }
        return fallback;
    }

    private static RefrytTrackInfo? FindTrackByIdOrTitle(IReadOnlyList<RefrytTrackInfo> list, string videoId, string title, string artist)
    {
        var idx = FindTrackIndex(list, videoId, title, artist);
        return idx >= 0 ? list[idx] : null;
    }

    private static RefrytTrackInfo? FindMatchingTrack(IReadOnlyList<RefrytTrackInfo> list, string title, string? artist)
    {
        var normTitle = NormalizeLookup(title);
        if (string.IsNullOrEmpty(normTitle)) return null;
        var normArtist = NormalizeLookup(artist);

        RefrytTrackInfo? titleOnly = null;
        foreach (var item in list)
        {
            if (NormalizeLookup(item.Title) != normTitle) continue;
            if (!string.IsNullOrEmpty(normArtist) && NormalizeLookup(item.Artist).Contains(normArtist, StringComparison.Ordinal))
            {
                return item;
            }
            titleOnly ??= item;
        }
        return titleOnly;
    }

    private static bool TitlesMatchLoosely(string a, string b)
    {
        var na = NormalizeLookup(a);
        var nb = NormalizeLookup(b);
        if (string.IsNullOrEmpty(na) || string.IsNullOrEmpty(nb)) return false;
        return na == nb || na.Contains(nb, StringComparison.Ordinal) || nb.Contains(na, StringComparison.Ordinal);
    }

    private static string NormalizeLookup(string? s)
    {
        if (string.IsNullOrWhiteSpace(s)) return string.Empty;
        return string.Join(' ', s.Trim().ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    private static string? GetStringProp(JsonElement el, string name)
    {
        return el.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString()
            : null;
    }

    private static int? GetIntProp(JsonElement el, string name)
    {
        if (!el.TryGetProperty(name, out var prop) || prop.ValueKind != JsonValueKind.Number) return null;
        if (prop.TryGetInt32(out var iv)) return iv;
        if (prop.TryGetDouble(out var dv)) return (int)Math.Round(dv);
        return null;
    }

    private static long? GetLongProp(JsonElement el, string name)
    {
        if (!el.TryGetProperty(name, out var prop) || prop.ValueKind != JsonValueKind.Number) return null;
        if (prop.TryGetInt64(out var lv)) return lv;
        return null;
    }

    private static string? ExtractArtists(JsonElement el, string arrayProp, string nameProp)
    {
        if (!el.TryGetProperty(arrayProp, out var aEl) || aEl.ValueKind != JsonValueKind.Array) return null;
        var names = new List<string>();
        foreach (var a in aEl.EnumerateArray())
        {
            if (a.ValueKind == JsonValueKind.Object &&
                a.TryGetProperty(nameProp, out var nEl) &&
                nEl.ValueKind == JsonValueKind.String)
            {
                var n = nEl.GetString()?.Trim();
                if (!string.IsNullOrWhiteSpace(n)) names.Add(n);
            }
            else if (a.ValueKind == JsonValueKind.String)
            {
                var n = a.GetString()?.Trim();
                if (!string.IsNullOrWhiteSpace(n)) names.Add(n);
            }
        }
        return names.Count > 0 ? string.Join(", ", names) : null;
    }

    private static string FormatTime(double sec)
    {
        var total = Math.Max(0, (int)Math.Round(sec));
        return $"{total / 60}:{total % 60:00}";
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _smtc.SessionStateChanged -= OnSmtcSessionStateChanged;
        _smtc.Dispose();
        lock (_gate)
        {
            _debounceTimer?.Dispose();
            _debounceTimer = null;
        }
        _watcher?.Dispose();
        _watcher = null;
    }
}

/// <summary>
/// WinRT GlobalSystemMediaTransportControlsSessionManager adapter strictly scoped to refryt.exe.
/// 0% GPU / D3cold-safe, cached & async-safe with zero UI thread blocking.
/// </summary>
internal sealed class WindowsRefrytSmtcAdapter : IRefrytSmtcAdapter
{
    private readonly SemaphoreSlim _initLock = new(1, 1);
    private readonly object _sessionGate = new();
    private GlobalSystemMediaTransportControlsSessionManager? _manager;
    private GlobalSystemMediaTransportControlsSession? _session;
    private bool _disposed;

    public event Action? SessionStateChanged;

    private async Task<GlobalSystemMediaTransportControlsSession?> EnsureRefrytSessionAsync(CancellationToken ct)
    {
        if (_disposed) return null;

        if (_manager is null)
        {
            await _initLock.WaitAsync(ct);
            try
            {
                if (_manager is null && !_disposed)
                {
                    _manager = await GlobalSystemMediaTransportControlsSessionManager.RequestAsync().AsTask(ct);
                    _manager.SessionsChanged += OnSessionsChanged;
                }
            }
            catch
            {
                return null;
            }
            finally
            {
                _initLock.Release();
            }
        }

        lock (_sessionGate)
        {
            if (_session is not null && RefrytService.IsRefrytAumid(_session.SourceAppUserModelId))
            {
                return _session;
            }
        }

        return RebindRefrytSession();
    }

    private GlobalSystemMediaTransportControlsSession? RebindRefrytSession()
    {
        var manager = _manager;
        if (manager is null || _disposed) return null;

        GlobalSystemMediaTransportControlsSession? found = null;
        try
        {
            var sessions = manager.GetSessions();
            foreach (var s in sessions)
            {
                if (RefrytService.IsRefrytAumid(s.SourceAppUserModelId))
                {
                    found = s;
                    break;
                }
            }
        }
        catch { }

        lock (_sessionGate)
        {
            if (!ReferenceEquals(_session, found))
            {
                DetachSessionLocked();
                _session = found;
                if (_session is not null)
                {
                    try
                    {
                        _session.PlaybackInfoChanged += OnSessionEvent;
                        _session.MediaPropertiesChanged += OnSessionEvent;
                        _session.TimelinePropertiesChanged += OnSessionEvent;
                    }
                    catch { }
                }
            }
            return _session;
        }
    }

    private void DetachSessionLocked()
    {
        if (_session is null) return;
        try
        {
            _session.PlaybackInfoChanged -= OnSessionEvent;
            _session.MediaPropertiesChanged -= OnSessionEvent;
            _session.TimelinePropertiesChanged -= OnSessionEvent;
        }
        catch { }
        _session = null;
    }

    private void OnSessionsChanged(GlobalSystemMediaTransportControlsSessionManager sender, SessionsChangedEventArgs args)
    {
        RebindRefrytSession();
        SessionStateChanged?.Invoke();
    }

    private void OnSessionEvent(GlobalSystemMediaTransportControlsSession sender, object args)
    {
        SessionStateChanged?.Invoke();
    }

    public async Task<RefrytSmtcState> GetStateAsync(CancellationToken ct = default)
    {
        var session = await EnsureRefrytSessionAsync(ct);
        if (session is null)
        {
            return new RefrytSmtcState(false, null, false, "stopped", null, null, null, 0, 0, null, null, null, false);
        }

        try
        {
            var playback = session.GetPlaybackInfo();
            var timeline = session.GetTimelineProperties();
            GlobalSystemMediaTransportControlsSessionMediaProperties? media = null;
            try
            {
                media = await session.TryGetMediaPropertiesAsync().AsTask(ct);
            }
            catch { }

            var status = playback?.PlaybackStatus ?? GlobalSystemMediaTransportControlsSessionPlaybackStatus.Stopped;
            var isPlaying = status == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
            var statusStr = status switch
            {
                GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing => "playing",
                GlobalSystemMediaTransportControlsSessionPlaybackStatus.Paused => "paused",
                GlobalSystemMediaTransportControlsSessionPlaybackStatus.Changing => "paused",
                _ => "stopped"
            };

            string? repeatStr = playback?.AutoRepeatMode switch
            {
                MediaPlaybackAutoRepeatMode.Track => "one",
                MediaPlaybackAutoRepeatMode.List => "all",
                MediaPlaybackAutoRepeatMode.None => "off",
                _ => null
            };

            var posSec = timeline is not null ? Math.Max(0, timeline.Position.TotalSeconds) : 0;
            var endSec = timeline is not null ? Math.Max(0, timeline.EndTime.TotalSeconds) : 0;
            DateTimeOffset? updatedUtc = timeline is not null && timeline.LastUpdatedTime.Year >= 2000
                ? timeline.LastUpdatedTime.ToUniversalTime()
                : null;
            var canSeek = playback?.Controls?.IsPlaybackPositionEnabled == true;

            return new RefrytSmtcState(
                Connected: true,
                SourceAppUserModelId: session.SourceAppUserModelId,
                IsPlaying: isPlaying,
                PlaybackStatus: statusStr,
                Title: media?.Title,
                Artist: media?.Artist,
                Album: media?.AlbumTitle,
                PositionSec: posSec,
                DurationSec: endSec,
                LastUpdatedUtc: updatedUtc,
                Shuffle: playback?.IsShuffleActive,
                Repeat: repeatStr,
                CanSeek: canSeek);
        }
        catch
        {
            ResetSession();
            return new RefrytSmtcState(false, null, false, "stopped", null, null, null, 0, 0, null, null, null, false);
        }
    }

    public async Task<bool> TryTogglePlayPauseAsync(CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TryTogglePlayPauseAsync().AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TryPlayAsync(CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TryPlayAsync().AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TryPauseAsync(CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TryPauseAsync().AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TrySkipNextAsync(CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TrySkipNextAsync().AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TrySkipPreviousAsync(CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TrySkipPreviousAsync().AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TrySeekAsync(TimeSpan position, CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TryChangePlaybackPositionAsync(Math.Max(0, position.Ticks)).AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TrySetShuffleAsync(bool enabled, CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        try { return await s.TryChangeShuffleActiveAsync(enabled).AsTask(ct); } catch { return false; }
    }

    public async Task<bool> TrySetRepeatAsync(string repeatMode, CancellationToken ct = default)
    {
        var s = await EnsureRefrytSessionAsync(ct);
        if (s is null) return false;
        var mode = RefrytService.NormalizeRepeatMode(repeatMode) switch
        {
            "one" => MediaPlaybackAutoRepeatMode.Track,
            "all" => MediaPlaybackAutoRepeatMode.List,
            _ => MediaPlaybackAutoRepeatMode.None
        };
        try { return await s.TryChangeAutoRepeatModeAsync(mode).AsTask(ct); } catch { return false; }
    }

    public void ResetSession()
    {
        lock (_sessionGate)
        {
            DetachSessionLocked();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        lock (_sessionGate)
        {
            DetachSessionLocked();
        }
        if (_manager is not null)
        {
            try { _manager.SessionsChanged -= OnSessionsChanged; } catch { }
            _manager = null;
        }
        _initLock.Dispose();
    }
}

internal sealed class SystemRefrytProcessProvider : IRefrytProcessProvider
{
    public IReadOnlyList<int> GetRefrytProcessIds()
    {
        var pids = new List<int>();
        try
        {
            foreach (var p in Process.GetProcessesByName("refryt"))
            {
                using (p)
                {
                    if (!p.HasExited) pids.Add(p.Id);
                }
            }
        }
        catch { }
        return pids;
    }

    public IntPtr GetRefrytMainWindowHandle()
    {
        try
        {
            foreach (var p in Process.GetProcessesByName("refryt"))
            {
                using (p)
                {
                    if (!p.HasExited && p.MainWindowHandle != IntPtr.Zero)
                    {
                        return p.MainWindowHandle;
                    }
                }
            }
        }
        catch { }
        return IntPtr.Zero;
    }

    public string? FindExecutablePath()
    {
        var candidates = new List<string>
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "refryt", "refryt.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "refryt", "refryt.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "refryt", "refryt.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "refryt", "refryt.exe"),
        };

        foreach (var path in candidates)
        {
            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path)) return path;
        }

        // Registry Uninstall keys (HKLM & HKCU)
        var regPath = TryFindFromUninstallRegistry();
        if (!string.IsNullOrWhiteSpace(regPath) && File.Exists(regPath)) return regPath;

        // Start Menu .lnk fallback
        var startMenuCandidates = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms), "refryt", "refryt.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), "refryt", "refryt.lnk"),
        };
        foreach (var lnk in startMenuCandidates)
        {
            if (File.Exists(lnk)) return lnk;
        }

        return null;
    }

    private static string? TryFindFromUninstallRegistry()
    {
        var roots = new[] { Registry.LocalMachine, Registry.CurrentUser };
        var subKeys = new[]
        {
            @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
            @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
        };

        foreach (var root in roots)
        {
            foreach (var sub in subKeys)
            {
                try
                {
                    using var key = root.OpenSubKey(sub);
                    if (key is null) continue;
                    foreach (var name in key.GetSubKeyNames())
                    {
                        using var appKey = key.OpenSubKey(name);
                        if (appKey is null) continue;
                        var displayName = appKey.GetValue("DisplayName")?.ToString();
                        if (string.IsNullOrWhiteSpace(displayName) || !displayName.Contains("refryt", StringComparison.OrdinalIgnoreCase))
                            continue;

                        var installLoc = appKey.GetValue("InstallLocation")?.ToString()?.Trim('"');
                        if (!string.IsNullOrWhiteSpace(installLoc))
                        {
                            var exe = Path.Combine(installLoc, "refryt.exe");
                            if (File.Exists(exe)) return exe;
                        }

                        var displayIcon = appKey.GetValue("DisplayIcon")?.ToString()?.Split(',')[0].Trim('"');
                        if (!string.IsNullOrWhiteSpace(displayIcon) && displayIcon.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) && File.Exists(displayIcon))
                        {
                            return displayIcon;
                        }
                    }
                }
                catch { }
            }
        }
        return null;
    }

    public async Task<(bool Ok, string Message)> LaunchAsync(string executablePath, CancellationToken ct = default)
    {
        try
        {
            var psi = new ProcessStartInfo(executablePath)
            {
                UseShellExecute = true,
                WorkingDirectory = Path.GetDirectoryName(executablePath) ?? string.Empty
            };
            Process.Start(psi);

            for (int i = 0; i < 10; i++)
            {
                await Task.Delay(200, ct);
                if (GetRefrytProcessIds().Count > 0)
                {
                    return (true, "Refryt dibuka.");
                }
            }
            return (true, "Perintah buka Refryt dikirim.");
        }
        catch (Exception ex)
        {
            return (false, $"Gagal membuka Refryt: {ex.Message}");
        }
    }

    public async Task<(bool Ok, string Message)> CloseAllAsync(CancellationToken ct = default)
    {
        var procs = Process.GetProcessesByName("refryt");
        if (procs.Length == 0)
        {
            return (true, "Refryt sudah tertutup.");
        }

        try
        {
            // 1. Graceful close first so Refryt flushes playback.json cleanly
            foreach (var p in procs)
            {
                try
                {
                    if (!p.HasExited) p.CloseMainWindow();
                }
                catch { }
            }

            var deadline = Environment.TickCount64 + 2500;
            while (Environment.TickCount64 < deadline)
            {
                ct.ThrowIfCancellationRequested();
                if (procs.All(p =>
                {
                    try { return p.HasExited; } catch { return true; }
                }))
                {
                    return (true, "Refryt ditutup (VRAM dibebaskan).");
                }
                await Task.Delay(120, ct);
            }

            // 2. Fallback kill for any lingering refryt process
            foreach (var p in procs)
            {
                try
                {
                    if (!p.HasExited)
                    {
                        p.Kill(entireProcessTree: true);
                        p.WaitForExit(1500);
                    }
                }
                catch { }
            }

            return (true, "Refryt ditutup (VRAM dibebaskan).");
        }
        catch (Exception ex)
        {
            return (false, $"Gagal menutup Refryt: {ex.Message}");
        }
        finally
        {
            foreach (var p in procs)
            {
                try { p.Dispose(); } catch { }
            }
        }
    }
}
