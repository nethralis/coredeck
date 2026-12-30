using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Modules.Apps;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase8V0230RefrytTests : IDisposable
{
    private readonly string _tempDir;

    public Phase8V0230RefrytTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"coredeck_refryt_test_{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempDir))
                Directory.Delete(_tempDir, recursive: true);
        }
        catch { }
    }

    private sealed class FakeSmtcAdapter : IRefrytSmtcAdapter
    {
        public event Action? SessionStateChanged;
        public RefrytSmtcState State { get; set; } = new(false, null, false, "stopped", null, null, null, 0, 0, null, null, null, false);
        public int ToggleCalls { get; private set; }
        public int PlayCalls { get; private set; }
        public int PauseCalls { get; private set; }
        public int NextCalls { get; private set; }
        public int PrevCalls { get; private set; }
        public int ResetCalls { get; private set; }
        public List<TimeSpan> SeekRequests { get; } = new();
        public List<bool> ShuffleRequests { get; } = new();
        public List<string> RepeatRequests { get; } = new();
        public Func<TimeSpan, bool>? SeekHandler { get; set; }

        public void RaiseChanged() => SessionStateChanged?.Invoke();

        public Task<RefrytSmtcState> GetStateAsync(CancellationToken ct = default) => Task.FromResult(State);
        public Task<bool> TryTogglePlayPauseAsync(CancellationToken ct = default) { ToggleCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TryPlayAsync(CancellationToken ct = default) { PlayCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TryPauseAsync(CancellationToken ct = default) { PauseCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TrySkipNextAsync(CancellationToken ct = default) { NextCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TrySkipPreviousAsync(CancellationToken ct = default) { PrevCalls++; return Task.FromResult(State.Connected); }

        public Task<bool> TrySeekAsync(TimeSpan position, CancellationToken ct = default)
        {
            SeekRequests.Add(position);
            if (SeekHandler is not null) return Task.FromResult(SeekHandler(position));
            return Task.FromResult(State.Connected && State.CanSeek);
        }

        public Task<bool> TrySetShuffleAsync(bool enabled, CancellationToken ct = default)
        {
            ShuffleRequests.Add(enabled);
            return Task.FromResult(State.Connected);
        }

        public Task<bool> TrySetRepeatAsync(string repeatMode, CancellationToken ct = default)
        {
            RepeatRequests.Add(repeatMode);
            return Task.FromResult(State.Connected);
        }

        public void ResetSession() => ResetCalls++;
        public void Dispose() { }
    }

    private sealed class FakeProcessProvider : IRefrytProcessProvider
    {
        public List<int> Pids { get; set; } = new();
        public IntPtr MainHwnd { get; set; } = IntPtr.Zero;
        public string? ExePath { get; set; } = @"C:\Program Files\refryt\refryt.exe";
        public int LaunchCalls { get; private set; }
        public int CloseCalls { get; private set; }

        public IReadOnlyList<int> GetRefrytProcessIds() => Pids.ToList();
        public IntPtr GetRefrytMainWindowHandle() => MainHwnd;
        public string? FindExecutablePath() => ExePath;

        public Task<(bool Ok, string Message)> LaunchAsync(string executablePath, CancellationToken ct = default)
        {
            LaunchCalls++;
            if (Pids.Count == 0) Pids.Add(4242);
            return Task.FromResult((true, "Refryt dibuka."));
        }

        public Task<(bool Ok, string Message)> CloseAllAsync(CancellationToken ct = default)
        {
            CloseCalls++;
            Pids.Clear();
            return Task.FromResult((true, "Refryt ditutup (VRAM dibebaskan)."));
        }
    }

    private sealed class FakeAudioAdapter : IRefrytAudioSessionAdapter
    {
        public bool Available { get; set; } = true;
        public int VolumePercent { get; set; } = 64;
        public bool Muted { get; set; }
        public int? LastPid { get; private set; }

        public RefrytAudioSessionState GetSessionState(IReadOnlyList<int> refrytPids)
        {
            if (!Available || refrytPids.Count == 0)
                return new RefrytAudioSessionState(false, 50, false, null);
            return new RefrytAudioSessionState(true, VolumePercent, Muted, refrytPids[0]);
        }

        public bool SetSessionAudio(IReadOnlyList<int> refrytPids, int? volumePercent, bool? mute)
        {
            if (!Available || refrytPids.Count == 0) return false;
            LastPid = refrytPids[0];
            if (volumePercent.HasValue) VolumePercent = Math.Clamp(volumePercent.Value, 0, 100);
            if (mute.HasValue) Muted = mute.Value;
            return true;
        }
    }

    [Fact]
    public void IsRefrytAumid_StrictlyMatchesRefrytOnly()
    {
        Assert.True(RefrytService.IsRefrytAumid("refryt.exe"));
        Assert.True(RefrytService.IsRefrytAumid(@"C:\Program Files\refryt\refryt.exe"));
        Assert.True(RefrytService.IsRefrytAumid("com.refryt.app"));

        Assert.False(RefrytService.IsRefrytAumid("chrome.exe"));
        Assert.False(RefrytService.IsRefrytAumid("Spotify.exe"));
        Assert.False(RefrytService.IsRefrytAumid("helium.exe"));
        Assert.False(RefrytService.IsRefrytAumid("msedge.exe"));
        Assert.False(RefrytService.IsRefrytAumid(""));
        Assert.False(RefrytService.IsRefrytAumid(null));
    }

    [Fact]
    public void ComputeEffectivePositionSec_AdvancesWhenPlaying_FreezesWhenPaused_AndClamps()
    {
        var t0 = new DateTimeOffset(2026, 12, 30, 10, 0, 0, TimeSpan.Zero);
        var tNow = t0.AddSeconds(12.5);

        // Playing: advances by 12.5s
        var playingPos = RefrytService.ComputeEffectivePositionSec(30.0, 200.0, isPlaying: true, t0, tNow);
        Assert.Equal(42.5, playingPos, 2);

        // Paused: stays frozen at 30.0s
        var pausedPos = RefrytService.ComputeEffectivePositionSec(30.0, 200.0, isPlaying: false, t0, tNow);
        Assert.Equal(30.0, pausedPos, 2);

        // Clamped at duration
        var clampedPos = RefrytService.ComputeEffectivePositionSec(195.0, 200.0, isPlaying: true, t0, tNow);
        Assert.Equal(200.0, clampedPos, 2);

        // Ignores invalid MinValue LastUpdatedTime
        var uninitPos = RefrytService.ComputeEffectivePositionSec(45.0, 200.0, isPlaying: true, DateTimeOffset.MinValue, tNow);
        Assert.Equal(45.0, uninitPos, 2);
    }

    [Fact]
    public void ParsePlaysJsonlText_ParsesFullCompactSchema_NewestFirst_Deduplicated_NoCap()
    {
        var sb = new StringBuilder();
        for (int i = 0; i < 120; i++)
        {
            sb.AppendLine(
                $$"""{"v":"vid{{i:D3}}","t":"Song {{i}}","a":[{"n":"Artist {{i}}","i":"UC{{i}}"}],"al":"Album {{i}}","d":{{180 + i}},"c":"https://img/{{i}}.jpg","at":{{1798500000 + i * 60}},"l":170,"s":"app"}""");
        }
        // Re-play vid005 at the very end + append a malformed line to prove resilience
        sb.AppendLine("""{"v":"vid005","t":"Song 5","a":[{"n":"Artist 5"}],"d":185,"c":"https://img/5.jpg","at":1798600000,"l":185,"s":"app"}""");
        sb.AppendLine("{broken json line");

        var parsed = RefrytService.ParsePlaysJsonlText(sb.ToString());

        Assert.Equal(120, parsed.Count); // Zero 50/80 cap, deduplicated vid005
        Assert.Equal("vid005", parsed[0].VideoId); // Most recent first!
        Assert.Equal(1798600000, parsed[0].PlayedAtUnix);
        Assert.Equal(185, parsed[0].ListenedSec);
        Assert.Equal("vid119", parsed[1].VideoId);
        Assert.Equal("Artist 119", parsed[1].Artist);
        Assert.Equal("Album 119", parsed[1].Album);
    }

    [Fact]
    public async Task GetSnapshotAsync_LoadsFullQueueAndLiked_Without50Or80Cap()
    {
        WriteSamplePlaybackJson(queueCount: 145, currentIndex: 12);
        WriteSampleLikedJson(likedCount: 135);

        var smtc = new FakeSmtcAdapter
        {
            State = new RefrytSmtcState(
                Connected: true,
                SourceAppUserModelId: "refryt.exe",
                IsPlaying: true,
                PlaybackStatus: "playing",
                Title: "Queue Track 12",
                Artist: "Queue Artist 12",
                Album: "Album 12",
                PositionSec: 40,
                DurationSec: 210,
                LastUpdatedUtc: new DateTimeOffset(2026, 12, 30, 10, 0, 0, TimeSpan.Zero),
                Shuffle: true,
                Repeat: "all",
                CanSeek: true)
        };
        var proc = new FakeProcessProvider { Pids = new List<int> { 9001 } };
        var audio = new FakeAudioAdapter { Available = true, VolumePercent = 72, Muted = false };
        var clockNow = new DateTimeOffset(2026, 12, 30, 10, 0, 10, TimeSpan.Zero);

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio, clock: () => clockNow);
        var snap = await svc.GetSnapshotAsync();

        Assert.True(snap.Installed);
        Assert.True(snap.IsRunning);
        Assert.True(snap.IsPlaying);
        Assert.Equal("playing", snap.PlaybackStatus);
        Assert.Equal(145, snap.Queue.Count);
        Assert.Equal(145, snap.TotalQueueCount);
        Assert.Equal(135, snap.Liked.Count);
        Assert.Equal(135, snap.TotalLikedCount);
        Assert.Equal(50.0, snap.PositionSec, 2); // 40 + 10s elapsed
        Assert.Equal(210.0, snap.DurationSec, 2);
        Assert.Equal(72, snap.VolumePercent);
        Assert.True(snap.PerAppVolumeAvailable);
        Assert.True(snap.Shuffle);
        Assert.Equal("all", snap.Repeat);
        Assert.Equal(12, snap.CurrentIndex);
        Assert.Equal("Queue Track 12", snap.NowPlaying?.Title);
    }

    [Fact]
    public async Task GetSnapshotAsync_SanitizesStoppedState_NeverShowsStalePlayingWhenClosed()
    {
        WriteSamplePlaybackJson(queueCount: 5, currentIndex: 2);
        var smtc = new FakeSmtcAdapter
        {
            // Even if SMTC had stale playing state, closed process MUST sanitize it!
            State = new RefrytSmtcState(true, "refryt.exe", true, "playing", "Queue Track 2", "Queue Artist 2", null, 55, 200, DateTimeOffset.UtcNow, false, "off", true)
        };
        var proc = new FakeProcessProvider { Pids = new List<int>() }; // NOT running

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc);
        var snap = await svc.GetSnapshotAsync();

        Assert.True(snap.Installed);
        Assert.False(snap.IsRunning);
        Assert.False(snap.IsPlaying);
        Assert.Equal("stopped", snap.PlaybackStatus);
        Assert.Equal("Queue Track 2", snap.NowPlaying?.Title); // Persisted last track readable, but never marked Playing
        Assert.False(snap.SmtcConnected);
        Assert.False(snap.CanSeek);
        Assert.False(snap.PerAppVolumeAvailable);
        Assert.Equal(5, snap.Queue.Count);
        Assert.True(smtc.ResetCalls >= 1);

        // Control while closed MUST NOT spam global keys
        var ctrl = await svc.ControlAsync("play_pause");
        Assert.False(ctrl.Ok);
        Assert.Equal(0, smtc.ToggleCalls);
    }

    [Fact]
    public async Task JumpToQueueIndexAsync_SyncsActiveIndexWithLiveSmtcTitle_BeforeStepping()
    {
        WriteSamplePlaybackJson(queueCount: 20, currentIndex: 1); // Stale playback.json says index 1
        var smtc = new FakeSmtcAdapter
        {
            // Live SMTC says Refryt is actually playing index 6!
            State = new RefrytSmtcState(true, "refryt.exe", true, "playing", "Queue Track 6", "Queue Artist 6", null, 15, 200, DateTimeOffset.UtcNow, false, "off", true)
        };
        var proc = new FakeProcessProvider { Pids = new List<int> { 7777 } };
        var audio = new FakeAudioAdapter();

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio);

        // Jumping to index 9 should send 9 - 6 = 3 SMTC Next skips (NOT 9 - 1 = 8!)
        var res = await svc.JumpToQueueIndexAsync(9);
        Assert.True(res.Ok);
        Assert.Equal(3, smtc.NextCalls);
        Assert.Equal(0, smtc.PrevCalls);
    }

    [Fact]
    public void ResolveActiveQueueIndex_PicksClosestDuplicateToPersistedIndex()
    {
        var queue = new List<RefrytTrackInfo>
        {
            new("v0", "Same Song", "Artist A", null, 180, null),
            new("v1", "Other", "Artist B", null, 180, null),
            new("v2", "Other 2", "Artist C", null, 180, null),
            new("v3", "Same Song", "Artist A", null, 180, null),
        };

        Assert.Equal(3, RefrytService.ResolveActiveQueueIndex(queue, persistedIndex: 2, "Same Song", "Artist A"));
        Assert.Equal(0, RefrytService.ResolveActiveQueueIndex(queue, persistedIndex: 0, "Same Song", "Artist A"));
    }

    [Fact]
    public async Task SeekAsync_UsesDirectSmtcSeek_AndFallsBackToPlusMinus5SecWhenUnsupported()
    {
        WriteSamplePlaybackJson(queueCount: 3, currentIndex: 0);
        var now = new DateTimeOffset(2026, 12, 30, 10, 0, 0, TimeSpan.Zero);
        var smtc = new FakeSmtcAdapter
        {
            State = new RefrytSmtcState(true, "refryt.exe", false, "paused", "Queue Track 0", "Queue Artist 0", null, 60, 240, now, false, "off", CanSeek: true)
        };
        var proc = new FakeProcessProvider { Pids = new List<int> { 5555 } };
        var audio = new FakeAudioAdapter();

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio, clock: () => now);

        // 1. Direct SMTC seek succeeds
        var direct = await svc.SeekAsync(positionSec: 125.0);
        Assert.True(direct.Ok);
        Assert.False(direct.FallbackUsed);
        Assert.Equal(125.0, direct.PositionSec);
        Assert.Single(smtc.SeekRequests);
        Assert.Equal(TimeSpan.FromSeconds(125.0), smtc.SeekRequests[0]);

        // 2. When CanSeek == false, falls back to +5s skip
        smtc.SeekRequests.Clear();
        smtc.State = smtc.State with { CanSeek = false };
        smtc.SeekHandler = ts => Math.Abs(ts.TotalSeconds - 65.0) < 0.01;
        var fallback = await svc.SeekAsync(positionSec: 150.0);
        Assert.True(fallback.Ok);
        Assert.True(fallback.FallbackUsed);
        Assert.Equal(65.0, fallback.PositionSec);
    }

    [Fact]
    public async Task ControlAsync_ShuffleAndRepeat_TargetSmtcStrictly()
    {
        WriteSamplePlaybackJson(queueCount: 3, currentIndex: 0);
        var smtc = new FakeSmtcAdapter
        {
            State = new RefrytSmtcState(true, "refryt.exe", true, "playing", "Queue Track 0", "Queue Artist 0", null, 10, 200, DateTimeOffset.UtcNow, Shuffle: false, Repeat: "off", CanSeek: true)
        };
        var proc = new FakeProcessProvider { Pids = new List<int> { 1234 } };
        var audio = new FakeAudioAdapter();

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio);

        var shRes = await svc.ControlAsync("shuffle");
        Assert.True(shRes.Ok);
        Assert.Single(smtc.ShuffleRequests);
        Assert.True(smtc.ShuffleRequests[0]);

        var repRes = await svc.ControlAsync("repeat");
        Assert.True(repRes.Ok);
        Assert.Single(smtc.RepeatRequests);
        Assert.Equal("all", smtc.RepeatRequests[0]);
        Assert.Equal("one", RefrytService.NextRepeatMode("all"));
        Assert.Equal("off", RefrytService.NextRepeatMode("one"));
    }

    [Fact]
    public async Task SetVolumeAsync_UsesPerAppSessionAndHandlesUnavailableSessionGracefully()
    {
        var smtc = new FakeSmtcAdapter();
        var proc = new FakeProcessProvider { Pids = new List<int> { 8888 } };
        var audio = new FakeAudioAdapter { Available = true, VolumePercent = 50, Muted = false };

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio);

        var volRes = await svc.SetVolumeAsync(volumePercent: 85, mute: false);
        Assert.True(volRes.Ok);
        Assert.Equal(85, volRes.VolumePercent);
        Assert.Equal(85, audio.VolumePercent);
        Assert.Equal(8888, audio.LastPid);

        var muteRes = await svc.SetVolumeAsync(volumePercent: null, toggleMute: true);
        Assert.True(muteRes.Ok);
        Assert.True(muteRes.Muted);
        Assert.True(audio.Muted);

        // Fallback when Refryt audio session not created yet
        audio.Available = false;
        var unavailableRes = await svc.SetVolumeAsync(volumePercent: 40);
        Assert.False(unavailableRes.Ok);
        Assert.Contains("Mixer", unavailableRes.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task LaunchAndCloseAsync_HandleSafeTransitionsAndMissingExecutable()
    {
        var smtc = new FakeSmtcAdapter();
        var proc = new FakeProcessProvider { Pids = new List<int>(), ExePath = null };

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc);

        // Missing executable fails safely
        var missing = await svc.LaunchAsync();
        Assert.False(missing.Ok);
        Assert.Equal(0, proc.LaunchCalls);

        // Valid executable launches
        proc.ExePath = @"C:\Program Files\refryt\refryt.exe";
        var launched = await svc.LaunchAsync();
        Assert.True(launched.Ok);
        Assert.Equal(1, proc.LaunchCalls);
        Assert.Single(proc.Pids);

        // Launch while already running is idempotent
        var secondLaunch = await svc.LaunchAsync();
        Assert.True(secondLaunch.Ok);
        Assert.Equal(1, proc.LaunchCalls);

        // Close resets SMTC and terminates Refryt
        var closed = await svc.CloseAsync();
        Assert.True(closed.Ok);
        Assert.Equal(1, proc.CloseCalls);
        Assert.Empty(proc.Pids);
        Assert.True(smtc.ResetCalls >= 1);
    }

    [Fact]
    public async Task PlayTrackAsync_PrependsLikedTrackToPlaybackJson_AndLaunchesWhenNotInQueue()
    {
        WriteSamplePlaybackJson(queueCount: 3, currentIndex: 1);
        WriteSampleLikedJson(likedCount: 2);

        var smtc = new FakeSmtcAdapter();
        var proc = new FakeProcessProvider { Pids = new List<int>(), ExePath = @"C:\Program Files\refryt\refryt.exe" };

        using var svc = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc);

        var res = await svc.PlayTrackAsync(videoId: "liked_vid_1", title: "Liked Track 1", artist: "Liked Artist 1");
        Assert.True(res.Ok);
        Assert.Equal(1, proc.LaunchCalls);

        // Verify playback.json was updated atomically with the liked track at queue[0] and current=0
        using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(_tempDir, "playback.json")));
        var root = doc.RootElement;
        Assert.Equal(0, root.GetProperty("current").GetInt32());
        var queue = root.GetProperty("queue");
        Assert.Equal(4, queue.GetArrayLength());
        Assert.Equal("liked_vid_1", queue[0].GetProperty("video_id").GetString());
        Assert.Equal("Liked Track 1", queue[0].GetProperty("title").GetString());
    }

    private void WriteSamplePlaybackJson(int queueCount, int currentIndex)
    {
        var queue = new List<object>(queueCount);
        for (int i = 0; i < queueCount; i++)
        {
            queue.Add(new
            {
                video_id = $"q_vid_{i}",
                title = $"Queue Track {i}",
                artists = new[] { new { name = $"Queue Artist {i}" } },
                album = $"Album {i}",
                duration = 210,
                thumbnail = $"https://img/q_{i}.jpg"
            });
        }

        var json = JsonSerializer.Serialize(new
        {
            version = 1,
            current = currentIndex,
            position = 12.5,
            volume = 55.0,
            muted = false,
            shuffle = false,
            repeat = "off",
            queue
        });
        File.WriteAllText(Path.Combine(_tempDir, "playback.json"), json);
    }

    private void WriteSampleLikedJson(int likedCount)
    {
        var tracks = new List<object>(likedCount);
        for (int i = 0; i < likedCount; i++)
        {
            tracks.Add(new
            {
                video_id = $"liked_vid_{i}",
                title = $"Liked Track {i}",
                artists = new[] { new { name = $"Liked Artist {i}" } },
                album = $"Liked Album {i}",
                duration = 195,
                thumbnail = $"https://img/l_{i}.jpg"
            });
        }

        var json = JsonSerializer.Serialize(new { version = 1, tracks });
        File.WriteAllText(Path.Combine(_tempDir, "liked.json"), json);
    }
}
