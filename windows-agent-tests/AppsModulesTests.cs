using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class AppsModulesTests
{
    [Fact]
    public void RefrytService_ParsesPlaybackAndLikedJsonAccurately()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"coredeck-refryt-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            File.WriteAllText(Path.Combine(tempDir, "playback.json"), """
            {
              "version": 1,
              "queue": [
                {
                  "video_id": "vid1",
                  "title": "Midnight Drive",
                  "artists": [{"name": "Nora", "id": "a1"}],
                  "album": "Night Tape",
                  "duration": 210,
                  "thumbnail": "https://example.com/1.jpg"
                },
                {
                  "video_id": "vid2",
                  "title": "City Rain",
                  "artists": [{"name": "Kai", "id": "a2"}, {"name": "Mina", "id": "a3"}],
                  "album": "Rainy",
                  "duration": 185,
                  "thumbnail": "https://example.com/2.jpg"
                }
              ],
              "current": 1,
              "position": 42.5,
              "repeat": "all",
              "shuffle": true,
              "volume": 64.4,
              "muted": false
            }
            """);

            File.WriteAllText(Path.Combine(tempDir, "liked.json"), """
            {
              "version": 1,
              "tracks": [
                {
                  "video_id": "vid9",
                  "title": "Saved Track",
                  "artists": [{"name": "Soloist", "id": "a9"}],
                  "duration": 190
                }
              ]
            }
            """);

            using var svc = new RefrytService(tempDir);
            var snap = svc.GetSnapshot();

            Assert.True(snap.Installed);
            Assert.Equal(1, snap.CurrentIndex);
            Assert.Equal(64, snap.VolumePercent);
            Assert.True(snap.Shuffle);
            Assert.Equal("all", snap.Repeat);
            Assert.NotNull(snap.NowPlaying);
            Assert.Equal("City Rain", snap.NowPlaying!.Title);
            Assert.Equal("Kai, Mina", snap.NowPlaying.Artist);
            Assert.Equal(2, snap.Queue.Count);
            Assert.Single(snap.Liked);
            Assert.Equal("Saved Track", snap.Liked[0].Title);
        }
        finally
        {
            try { Directory.Delete(tempDir, true); } catch { }
        }
    }

    [Fact]
    public void TaskManagerService_ProtectsCriticalSystemAndAgentProcesses()
    {
        Assert.True(TaskManagerService.IsProtectedTask(4, "System"));
        Assert.True(TaskManagerService.IsProtectedTask(Environment.ProcessId, "anything"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "CoreDeck.Agent"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "explorer"));
        Assert.True(TaskManagerService.IsProtectedTask(1234, "csrss"));
        Assert.False(TaskManagerService.IsProtectedTask(99999, "notepad"));
    }

    [Fact]
    public void BrowserBridgeService_GeneratesAndValidatesDpapiToken()
    {
        var tempFile = Path.Combine(Path.GetTempPath(), $"coredeck-dpapi-{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempFile);
            var bridge = new BrowserBridgeService(store);

            var token = bridge.EnsureAuthToken();
            Assert.True(token.Length >= 32);
            Assert.Equal(token, bridge.EnsureAuthToken());
            Assert.True(bridge.ValidateExtensionToken(token));
            Assert.False(bridge.ValidateExtensionToken("wrong-token-123"));
            Assert.False(bridge.ValidateExtensionToken(null));
            Assert.False(bridge.IsConnected);
        }
        finally
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
        }
    }

    [Fact]
    public void PhoneMicService_ExposesCleanIdleStatus()
    {
        using var svc = new PhoneMicService();
        var status = svc.GetStatus();
        Assert.False(status.Streaming);
        Assert.Equal(PhoneMicService.TargetSampleRate, status.SampleRate);
        Assert.Equal(PhoneMicService.TargetChannels, status.Channels);
    }

    [Fact]
    public void NaraLiveProxyService_SetupPayloadIncludesAudioAndAllTools()
    {
        var json = CoreDeck.Agent.Modules.Deck.NaraLiveProxyService.BuildSetupPayload(
            "models/gemini-2.5-flash-native-audio-preview",
            isEn: false);
        Assert.Contains("\"AUDIO\"", json);
        Assert.Contains("open_app", json);
        Assert.Contains("close_tab", json);
        Assert.Contains("browser_dom_action", json);
        Assert.Contains("refryt_control", json);
        Assert.Contains("discord_voice", json);
        Assert.Contains("take_screenshot", json);
    }
}
