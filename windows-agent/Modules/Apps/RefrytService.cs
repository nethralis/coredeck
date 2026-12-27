using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Modules.Deck;

namespace CoreDeck.Agent.Modules.Apps;

public sealed record RefrytTrackInfo(
    string VideoId,
    string Title,
    string Artist,
    string? Album,
    int DurationSec,
    string? ThumbnailUrl);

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
    IReadOnlyList<RefrytTrackInfo> Liked);

/// <summary>
/// Event-driven Refryt companion reader watching %APPDATA%\refryt\config\playback.json & liked.json
/// via FileSystemWatcher (zero polling, 0% idle CPU).
/// </summary>
public sealed class RefrytService : IDisposable
{
    private readonly string _configDir;
    private readonly object _gate = new();
    private FileSystemWatcher? _watcher;
    private System.Threading.Timer? _debounceTimer;
    private LocalApiHost? _apiHost;
    private bool _disposed;

    public RefrytService(string? configDir = null)
    {
        _configDir = configDir ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "refryt",
            "config");
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    public void StartWatching()
    {
        if (_watcher is not null || !Directory.Exists(_configDir)) return;
        try
        {
            _watcher = new FileSystemWatcher(_configDir, "*.json")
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

    private void OnConfigFileEvent(object sender, FileSystemEventArgs e)
    {
        if (!string.Equals(e.Name, "playback.json", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(e.Name, "liked.json", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        lock (_gate)
        {
            if (_disposed) return;
            _debounceTimer?.Dispose();
            _debounceTimer = new System.Threading.Timer(_ => BroadcastUpdate(), null, 280, Timeout.Infinite);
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
                currentIndex = snap.CurrentIndex,
                nowPlaying = snap.NowPlaying
            });
            _apiHost.BroadcastState(json);
        }
        catch { }
    }

    public RefrytSnapshot GetSnapshot()
    {
        var playbackPath = Path.Combine(_configDir, "playback.json");
        var likedPath = Path.Combine(_configDir, "liked.json");
        bool installed = Directory.Exists(_configDir) && (File.Exists(playbackPath) || File.Exists(likedPath));

        int currentIdx = -1;
        double positionSec = 0;
        int volumePct = 50;
        bool muted = false;
        bool shuffle = false;
        string repeat = "off";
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
                    currentIdx = curEl.GetInt32();
                if (root.TryGetProperty("position", out var posEl) && posEl.ValueKind == JsonValueKind.Number)
                    positionSec = posEl.GetDouble();
                if (root.TryGetProperty("volume", out var volEl) && volEl.ValueKind == JsonValueKind.Number)
                    volumePct = Math.Clamp((int)Math.Round(volEl.GetDouble()), 0, 100);
                if (root.TryGetProperty("muted", out var mutEl) && (mutEl.ValueKind == JsonValueKind.True || mutEl.ValueKind == JsonValueKind.False))
                    muted = mutEl.GetBoolean();
                if (root.TryGetProperty("shuffle", out var shEl) && (shEl.ValueKind == JsonValueKind.True || shEl.ValueKind == JsonValueKind.False))
                    shuffle = shEl.GetBoolean();
                if (root.TryGetProperty("repeat", out var repEl) && repEl.ValueKind == JsonValueKind.String)
                    repeat = repEl.GetString() ?? "off";

                if (root.TryGetProperty("queue", out var qEl) && qEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in qEl.EnumerateArray())
                    {
                        var track = ParseTrack(item);
                        if (track is not null) queue.Add(track);
                        if (queue.Count >= 50) break;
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
                        if (liked.Count >= 80) break;
                    }
                }
            }
            catch { }
        }

        RefrytTrackInfo? nowPlaying = (currentIdx >= 0 && currentIdx < queue.Count)
            ? queue[currentIdx]
            : (queue.Count > 0 ? queue[0] : null);

        return new RefrytSnapshot(
            installed,
            currentIdx,
            positionSec,
            volumePct,
            muted,
            shuffle,
            repeat,
            nowPlaying,
            queue,
            liked);
    }

    public (bool Ok, string Message) JumpToQueueIndex(int targetIndex, InputService input)
    {
        var snap = GetSnapshot();
        if (!snap.Installed || snap.Queue.Count == 0)
        {
            return (false, "Queue Refryt kosong atau Refryt belum ditemukan.");
        }

        var clampedTarget = Math.Clamp(targetIndex, 0, snap.Queue.Count - 1);
        var current = snap.CurrentIndex >= 0 ? snap.CurrentIndex : 0;
        var delta = clampedTarget - current;
        if (delta == 0)
        {
            return (true, $"Sudah memutar {snap.Queue[clampedTarget].Title}.");
        }

        var steps = Math.Min(Math.Abs(delta), 15);
        var key = delta > 0 ? "MEDIA_NEXT" : "MEDIA_PREV";
        for (int i = 0; i < steps; i++)
        {
            input.SendKeyCombo(new[] { key });
            if (i + 1 < steps) Thread.Sleep(110);
        }

        return (true, $"Berpindah ke {snap.Queue[clampedTarget].Title}.");
    }

    public static RefrytTrackInfo? ParseTrack(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object) return null;
        var vid = el.TryGetProperty("video_id", out var vEl) && vEl.ValueKind == JsonValueKind.String
            ? vEl.GetString() ?? string.Empty
            : string.Empty;
        var title = el.TryGetProperty("title", out var tEl) && tEl.ValueKind == JsonValueKind.String
            ? tEl.GetString() ?? string.Empty
            : string.Empty;
        if (string.IsNullOrWhiteSpace(title)) return null;

        string artist = "Unknown Artist";
        if (el.TryGetProperty("artists", out var aEl) && aEl.ValueKind == JsonValueKind.Array)
        {
            var names = new List<string>();
            foreach (var a in aEl.EnumerateArray())
            {
                if (a.ValueKind == JsonValueKind.Object &&
                    a.TryGetProperty("name", out var nEl) &&
                    nEl.ValueKind == JsonValueKind.String)
                {
                    var n = nEl.GetString()?.Trim();
                    if (!string.IsNullOrWhiteSpace(n)) names.Add(n);
                }
            }
            if (names.Count > 0) artist = string.Join(", ", names);
        }

        string? album = el.TryGetProperty("album", out var alEl) && alEl.ValueKind == JsonValueKind.String
            ? alEl.GetString()
            : null;
        int dur = el.TryGetProperty("duration", out var dEl) && dEl.ValueKind == JsonValueKind.Number
            ? dEl.GetInt32()
            : 0;
        string? thumb = el.TryGetProperty("thumbnail", out var thEl) && thEl.ValueKind == JsonValueKind.String
            ? thEl.GetString()
            : null;

        return new RefrytTrackInfo(vid, title, artist, album, dur, thumb);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        lock (_gate)
        {
            _debounceTimer?.Dispose();
            _debounceTimer = null;
        }
        _watcher?.Dispose();
        _watcher = null;
    }
}
