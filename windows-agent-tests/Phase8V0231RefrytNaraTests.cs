using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase8V0231RefrytNaraTests : IDisposable
{
    private readonly string _tempDir;

    public Phase8V0231RefrytNaraTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"coredeck_refryt_nara_v0231_{Guid.NewGuid():N}");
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
        public List<TimeSpan> SeekRequests { get; } = new();
        public List<bool> ShuffleRequests { get; } = new();
        public List<string> RepeatRequests { get; } = new();

        public void RaiseChanged() => SessionStateChanged?.Invoke();
        public Task<RefrytSmtcState> GetStateAsync(CancellationToken ct = default) => Task.FromResult(State);
        public Task<bool> TryTogglePlayPauseAsync(CancellationToken ct = default) { ToggleCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TryPlayAsync(CancellationToken ct = default) { PlayCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TryPauseAsync(CancellationToken ct = default) { PauseCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TrySkipNextAsync(CancellationToken ct = default) { NextCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TrySkipPreviousAsync(CancellationToken ct = default) { PrevCalls++; return Task.FromResult(State.Connected); }
        public Task<bool> TrySeekAsync(TimeSpan position, CancellationToken ct = default) { SeekRequests.Add(position); return Task.FromResult(State.Connected && State.CanSeek); }
        public Task<bool> TrySetShuffleAsync(bool enabled, CancellationToken ct = default) { ShuffleRequests.Add(enabled); return Task.FromResult(State.Connected); }
        public Task<bool> TrySetRepeatAsync(string repeatMode, CancellationToken ct = default) { RepeatRequests.Add(repeatMode); return Task.FromResult(State.Connected); }
        public void ResetSession() { }
        public void Dispose() { }
    }

    private sealed class FakeProcessProvider : IRefrytProcessProvider
    {
        public List<int> Pids { get; set; } = new();
        public string? ExePath { get; set; } = @"C:\Program Files\refryt\refryt.exe";
        public int LaunchCalls { get; private set; }
        public int CloseCalls { get; private set; }

        public IReadOnlyList<int> GetRefrytProcessIds() => Pids.ToList();
        public IntPtr GetRefrytMainWindowHandle() => IntPtr.Zero;
        public string? FindExecutablePath() => ExePath;

        public Task<(bool Ok, string Message)> LaunchAsync(string executablePath, CancellationToken ct = default)
        {
            LaunchCalls++;
            if (Pids.Count == 0) Pids.Add(5150);
            return Task.FromResult((true, "Refryt dibuka."));
        }

        public Task<(bool Ok, string Message)> CloseAllAsync(CancellationToken ct = default)
        {
            CloseCalls++;
            Pids.Clear();
            return Task.FromResult((true, "Refryt ditutup."));
        }
    }

    private sealed class FakeAudioAdapter : IRefrytAudioSessionAdapter
    {
        public bool Available { get; set; } = true;
        public int VolumePercent { get; set; } = 60;
        public bool Muted { get; set; }

        public RefrytAudioSessionState GetSessionState(IReadOnlyList<int> refrytPids)
        {
            if (!Available || refrytPids.Count == 0)
                return new RefrytAudioSessionState(false, 50, false, null);
            return new RefrytAudioSessionState(true, VolumePercent, Muted, refrytPids[0]);
        }

        public bool SetSessionAudio(IReadOnlyList<int> refrytPids, int? volumePercent, bool? mute)
        {
            if (!Available || refrytPids.Count == 0) return false;
            if (volumePercent.HasValue) VolumePercent = Math.Clamp(volumePercent.Value, 0, 100);
            if (mute.HasValue) Muted = mute.Value;
            return true;
        }
    }

    private (NaraLiveProxyService Proxy, RefrytService Refryt, FakeSmtcAdapter Smtc, FakeProcessProvider Proc, FakeAudioAdapter Audio, NaraAssistantService Nara)
        CreateHarness(bool running = true, bool playing = true)
    {
        WriteSampleLibrary();
        var now = new DateTimeOffset(2026, 12, 30, 12, 0, 0, TimeSpan.Zero);
        var smtc = new FakeSmtcAdapter
        {
            State = new RefrytSmtcState(
                Connected: running,
                SourceAppUserModelId: "refryt.exe",
                IsPlaying: running && playing,
                PlaybackStatus: !running ? "stopped" : (playing ? "playing" : "paused"),
                Title: "Exit Music (For A Film)",
                Artist: "Radiohead",
                Album: "OK Computer",
                PositionSec: 45,
                DurationSec: 268,
                LastUpdatedUtc: now,
                Shuffle: false,
                Repeat: "off",
                CanSeek: true)
        };
        var proc = new FakeProcessProvider { Pids = running ? new List<int> { 7001 } : new List<int>() };
        var audio = new FakeAudioAdapter { Available = true, VolumePercent = 65, Muted = false };
        var refryt = new RefrytService(_tempDir, smtcAdapter: smtc, processProvider: proc, audioAdapter: audio, clock: () => now);
        var secretStore = new DpapiSecretStore(Path.Combine(_tempDir, "secrets.dpapi"));
        var nara = new NaraAssistantService(secretStore);
        var proxy = new NaraLiveProxyService(
            secretStore: secretStore,
            audio: new AudioMixerService(new AudioOutputSwitcher()),
            input: new InputService(),
            windows: new WindowManagerService(),
            discord: new DiscordIpcService(Path.Combine(_tempDir, "discord.dpapi")),
            screenshot: new ScreenshotService(),
            files: new FileTransferService(Path.Combine(_tempDir, "files")),
            browser: null,
            refryt: refryt,
            nara: nara);
        return (proxy, refryt, smtc, proc, audio, nara);
    }

    [Fact]
    public async Task RefrytControlTool_RoutesStrictlyToRefrytService_NeverGlobalMediaKeys()
    {
        var (proxy, refryt, smtc, proc, audio, _) = CreateHarness(running: true, playing: true);
        using var _r = refryt;

        // Play/Pause, Play, Pause, Next, Prev, Shuffle, Repeat
        var pp = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "play_pause" }), CancellationToken.None);
        Assert.True(pp.Ok);
        Assert.Equal(1, smtc.ToggleCalls);

        var next = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "next" }), CancellationToken.None);
        Assert.True(next.Ok);
        Assert.Equal(1, smtc.NextCalls);

        var prev = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "prev" }), CancellationToken.None);
        Assert.True(prev.Ok);
        Assert.Equal(1, smtc.PrevCalls);

        var shuf = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "shuffle" }), CancellationToken.None);
        Assert.True(shuf.Ok);
        Assert.Single(smtc.ShuffleRequests);
        Assert.True(smtc.ShuffleRequests[0]);

        var rep = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "repeat", repeat = "one" }), CancellationToken.None);
        Assert.True(rep.Ok);
        Assert.Single(smtc.RepeatRequests);
        Assert.Equal("one", smtc.RepeatRequests[0]);

        // Per-app volume, vol_up, vol_down, mute, unmute (scoped to refryt.exe WASAPI, NOT master keyboard VOLUME_UP/DOWN)
        var setVol = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "set_volume", volumePercent = 82 }), CancellationToken.None);
        Assert.True(setVol.Ok);
        Assert.Equal(82, audio.VolumePercent);

        var volUp = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "vol_up" }), CancellationToken.None);
        Assert.True(volUp.Ok);
        Assert.Equal(87, audio.VolumePercent);

        var volDown = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "vol_down" }), CancellationToken.None);
        Assert.True(volDown.Ok);
        Assert.Equal(82, audio.VolumePercent);

        var mute = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "mute" }), CancellationToken.None);
        Assert.True(mute.Ok);
        Assert.True(audio.Muted);

        var unmute = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "unmute" }), CancellationToken.None);
        Assert.True(unmute.Ok);
        Assert.False(audio.Muted);

        // Seek
        var seek = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "seek", positionSec = 120.0 }), CancellationToken.None);
        Assert.True(seek.Ok);
        Assert.Single(smtc.SeekRequests);
        Assert.Equal(TimeSpan.FromSeconds(120.0), smtc.SeekRequests[0]);

        // Play track by query matching Queue ("Red Swan" at index 1 from currentIndex 0 -> 1 SMTC Next skip!)
        var playTrack = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "play_track", query = "Red Swan" }), CancellationToken.None);
        Assert.True(playTrack.Ok);
        Assert.Equal(2, smtc.NextCalls);

        // Close & Launch
        var closed = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "close" }), CancellationToken.None);
        Assert.True(closed.Ok);
        Assert.Equal(1, proc.CloseCalls);
        Assert.Empty(proc.Pids);

        var launched = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "launch" }), CancellationToken.None);
        Assert.True(launched.Ok);
        Assert.Equal(1, proc.LaunchCalls);
        Assert.Single(proc.Pids);
    }

    [Fact]
    public async Task RefrytControlTool_WhenStopped_LaunchesOnPlayAndNeverSpamsGlobalKeysOnPauseOrNext()
    {
        var (proxy, refryt, smtc, proc, _, _) = CreateHarness(running: false, playing: false);
        using var _r = refryt;

        // Pause / Next while stopped -> clean failure, zero SMTC/global calls, does NOT launch
        var pauseRes = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "pause" }), CancellationToken.None, isEn: true);
        Assert.False(pauseRes.Ok);
        Assert.Contains("not running", pauseRes.Summary, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(0, proc.LaunchCalls);
        Assert.Equal(0, smtc.PauseCalls);

        // Play while stopped -> launches Refryt directly (never sends global MEDIA_PLAY_PAUSE to YouTube/browser!)
        var playRes = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "play" }), CancellationToken.None, isEn: true);
        Assert.True(playRes.Ok);
        Assert.Equal(1, proc.LaunchCalls);
        Assert.Single(proc.Pids);

        // Play track from Liked by query while stopped -> prepends and launches Refryt
        await refryt.CloseAsync();
        var playLiked = await proxy.ExecuteLiveToolAsync("refryt_control", JsonSerializer.SerializeToElement(new { action = "play_track", query = "Bauklotze" }), CancellationToken.None);
        Assert.True(playLiked.Ok);
        Assert.Equal(2, proc.LaunchCalls);
    }

    [Fact]
    public async Task RefrytGetStateTool_ReturnsFullLiveSnapshotWithQueueLikedAndRecent()
    {
        var (proxy, refryt, _, _, _, _) = CreateHarness(running: true, playing: true);
        using var _r = refryt;

        var (ok, summary) = await proxy.ExecuteLiveToolAsync("refryt_get_state", JsonSerializer.SerializeToElement(new { }), CancellationToken.None);
        Assert.True(ok);

        using var doc = JsonDocument.Parse(summary);
        var root = doc.RootElement;
        Assert.True(root.GetProperty("isRunning").GetBoolean());
        Assert.True(root.GetProperty("isPlaying").GetBoolean());
        Assert.Equal("playing", root.GetProperty("playbackStatus").GetString());
        Assert.True(root.GetProperty("smtcConnected").GetBoolean());
        Assert.Equal(45.0, root.GetProperty("positionSec").GetDouble(), 2);
        Assert.Equal(268.0, root.GetProperty("durationSec").GetDouble(), 2);
        Assert.Equal(65, root.GetProperty("volumePercent").GetInt32());
        Assert.False(root.GetProperty("muted").GetBoolean());
        Assert.False(root.GetProperty("shuffle").GetBoolean());
        Assert.Equal("off", root.GetProperty("repeat").GetString());

        var np = root.GetProperty("nowPlaying");
        Assert.Equal("Exit Music (For A Film)", np.GetProperty("title").GetString());
        Assert.Equal("Radiohead", np.GetProperty("artist").GetString());
        Assert.Equal("OK Computer", np.GetProperty("album").GetString());

        Assert.Equal(2, root.GetProperty("queue").GetArrayLength());
        Assert.Equal(2, root.GetProperty("liked").GetArrayLength());
        Assert.Equal(1, root.GetProperty("recent").GetArrayLength());
        Assert.Equal("Kuuchuu Buranko", root.GetProperty("recent")[0].GetProperty("title").GetString());
    }

    [Theory]
    [InlineData("open my music app", true, "refrytControl", "launch", null)]
    [InlineData("buka aplikasi musik gue", false, "refrytControl", "launch", null)]
    [InlineData("buka music app", false, "refrytControl", "launch", null)]
    [InlineData("play song not in helium", true, "refrytControl", "play", null)]
    [InlineData("puter lagu di luar browser/youtube", false, "refrytControl", "play", null)]
    [InlineData("putar lagu di refryt", false, "refrytControl", "play", null)]
    [InlineData("putar lagu exit music di refryt", false, "refrytControl", "play_track", "exit music")]
    [InlineData("play red swan not in helium", true, "refrytControl", "play_track", "red swan")]
    [InlineData("lagu apa yang lagi diputer di refryt", false, "refrytGetState", null, null)]
    [InlineData("what's playing on refryt", true, "refrytGetState", null, null)]
    [InlineData("tutup refryt", false, "refrytControl", "close", null)]
    [InlineData("close my music app", true, "refrytControl", "close", null)]
    public void SmartMusicRoutingFastPath_RoutesStrictlyToRefryt_NeverBrowserOrYouTube(
        string utterance,
        bool isEn,
        string expectedIntent,
        string? expectedTarget,
        string? expectedSecondary)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(utterance, isEn);

        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal(expectedIntent, hit.Intent);
        Assert.Equal(expectedTarget, hit.Target);
        if (expectedSecondary is not null)
        {
            Assert.Equal(expectedSecondary, hit.SecondaryTarget);
        }
        Assert.NotEqual("openUrl", hit.Intent);
        Assert.NotEqual("webSearch", hit.Intent);
        Assert.NotEqual("mediaPlayPause", hit.Intent);
    }

    [Fact]
    public async Task NaraAssistantService_ResolveIntentAsync_ExecutesRefrytDirectlyWhenAttached()
    {
        var (_, refryt, _, proc, _, nara) = CreateHarness(running: false, playing: false);
        using var _r = refryt;

        var openRes = await nara.ResolveIntentAsync("buka aplikasi musik gue", "id_ID");
        Assert.True(openRes.Ok);
        Assert.Equal("refrytControl", openRes.Intent);
        Assert.Equal(1, proc.LaunchCalls);

        var stateRes = await nara.ResolveIntentAsync("lagu apa yang lagi diputer di refryt", "id_ID");
        Assert.True(stateRes.Ok);
        Assert.Equal("refrytGetState", stateRes.Intent);
        Assert.Contains("Refryt", stateRes.Reply ?? string.Empty, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void DeclarationsAndPrompts_IncludeRefrytGetStateAndPrimaryMusicAppRule()
    {
        var toolNames = NaraToolRegistry.AllTools.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        Assert.Contains("refryt_control", toolNames);
        Assert.Contains("refryt_get_state", toolNames);

        var liveSetupId = NaraLiveProxyService.BuildSetupPayload("models/gemini-2.5-flash-native-audio-preview-12-2025", isEn: false);
        var liveSetupEn = NaraLiveProxyService.BuildSetupPayload("models/gemini-2.5-flash-native-audio-preview-12-2025", isEn: true);
        Assert.Contains("refryt_get_state", liveSetupId);
        Assert.Contains("APLIKASI MUSIK UTAMA = Refryt", liveSetupId);
        Assert.Contains("PRIMARY MUSIC APP = Refryt", liveSetupEn);

        var restPrompt = NaraAssistantService.BuildIntentSystemPrompt(isEnglish: false);
        Assert.Contains("refrytControl", restPrompt);
        Assert.Contains("refrytGetState", restPrompt);
        Assert.Contains("PRIMARY MUSIC APP RULE", restPrompt);

        var (proxy, refryt, _, _, _, _) = CreateHarness(running: true, playing: true);
        using var _r = refryt;
        var caps = proxy.BuildCapabilitiesManifestJson();
        Assert.Contains("primaryMusicApp", caps);
        Assert.Contains("refryt_get_state", caps);
    }

    private void WriteSampleLibrary()
    {
        var playbackJson = JsonSerializer.Serialize(new
        {
            version = 1,
            current = 0,
            position = 45.0,
            volume = 65.0,
            muted = false,
            shuffle = false,
            repeat = "off",
            queue = new object[]
            {
                new { video_id = "q0", title = "Exit Music (For A Film)", artists = new[] { new { name = "Radiohead" } }, album = "OK Computer", duration = 268 },
                new { video_id = "q1", title = "Red Swan", artists = new[] { new { name = "YOSHIKI" } }, album = "Red Swan", duration = 264 }
            }
        });
        File.WriteAllText(Path.Combine(_tempDir, "playback.json"), playbackJson);

        var likedJson = JsonSerializer.Serialize(new
        {
            version = 1,
            tracks = new object[]
            {
                new { video_id = "l0", title = "Bauklotze", artists = new[] { new { name = "Hiroyuki Sawano" } }, album = "AOT OST", duration = 230 },
                new { video_id = "l1", title = "veil", artists = new[] { new { name = "Keina Suda" } }, album = "veil", duration = 210 }
            }
        });
        File.WriteAllText(Path.Combine(_tempDir, "liked.json"), likedJson);

        var playsJsonl = """{"v":"r0","t":"Kuuchuu Buranko","a":[{"n":"Plastic Tree"}],"al":"Dona Dona","d":320,"at":1798600000,"l":310,"s":"app"}""";
        File.WriteAllText(Path.Combine(_tempDir, "plays.jsonl"), playsJsonl + Environment.NewLine, Encoding.UTF8);
    }
}
