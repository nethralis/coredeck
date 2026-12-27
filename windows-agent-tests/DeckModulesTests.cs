using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Deck;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class DeckModulesTests : IDisposable
{
    private readonly string _tempDir;

    public DeckModulesTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "CoreDeckDeckTests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void WindowManager_WhitelistProtectsCoreDeckAndExplorer()
    {
        Assert.True(WindowManagerService.IsProtectedProcess("CoreDeck.Agent"));
        Assert.True(WindowManagerService.IsProtectedProcess("coredeck.agent"));
        Assert.True(WindowManagerService.IsProtectedProcess("explorer"));
        Assert.True(WindowManagerService.IsProtectedProcess("unknown", "Shell_TrayWnd"));
        Assert.True(WindowManagerService.IsProtectedProcess("unknown", "Progman"));

        Assert.False(WindowManagerService.IsProtectedProcess("notepad"));
        Assert.False(WindowManagerService.IsProtectedProcess("chrome"));
        Assert.False(WindowManagerService.IsProtectedProcess("Code"));
    }

    [Fact]
    public void InputService_ResolvesValidKeysAndRejectsUnknown()
    {
        Assert.True(InputService.TryResolveVirtualKey("CTRL", out var ctrl));
        Assert.Equal(0x11, ctrl);
        Assert.True(InputService.TryResolveVirtualKey("MEDIA_PLAY_PAUSE", out var play));
        Assert.Equal(0xB3, play);
        Assert.True(InputService.TryResolveVirtualKey("m", out var m));
        Assert.Equal((ushort)'M', m);

        Assert.False(InputService.TryResolveVirtualKey("", out _));
        Assert.False(InputService.TryResolveVirtualKey("SUPER_FAKE_KEY", out _));
    }

    [Fact]
    public void PowerService_ClampsDelayAndStartsWithNoActiveTimer()
    {
        Assert.Equal(0, PowerService.ClampDelaySeconds(-50));
        Assert.Equal(86400, PowerService.ClampDelaySeconds(999999));
        Assert.Equal(300, PowerService.ClampDelaySeconds(300));

        var svc = new PowerService();
        var status = svc.GetStatus();
        Assert.False(status.HasActiveTimer);
        Assert.Equal(0, status.RemainingSeconds);
    }

    [Fact]
    public void AppDbStore_SeedsDefaultShortcutsAndSupportsCrud()
    {
        var dbPath = Path.Combine(_tempDir, "deck.db");
        var db = new AppDbStore(dbPath);

        var initial = db.ListShortcuts();
        Assert.True(initial.Count >= 6);

        var custom = new DeckShortcutRecord("custom_mute", "Mute Meet", "mic_off", "hotkey", "[\"CTRL\",\"D\"]", 99);
        db.UpsertShortcut(custom);

        var loaded = db.GetShortcut("custom_mute");
        Assert.NotNull(loaded);
        Assert.Equal("Mute Meet", loaded!.Label);

        Assert.True(db.DeleteShortcut("custom_mute"));
        Assert.Null(db.GetShortcut("custom_mute"));
    }

    [Fact]
    public void DeckModuleRouter_ParsesBothJsonAndPlusSeparatedHotkeys()
    {
        var fromPlus = DeckModuleRouter.ParseHotkeyPayload("ctrl + shift + m");
        Assert.Equal(new[] { "CTRL", "SHIFT", "M" }, fromPlus);

        var fromJson = DeckModuleRouter.ParseHotkeyPayload("[\"WIN\",\"D\"]");
        Assert.Equal(new[] { "WIN", "D" }, fromJson);
    }

    [Fact]
    public void AppLauncherService_EnforcesStrictWhitelistAndSafeHttpsSearchUrls()
    {
        // Whitelisted aliases resolve cleanly
        Assert.Equal("chrome", AppLauncherService.ResolveWhitelistedApp("Google Chrome")?.Id);
        Assert.Equal("vscode", AppLauncherService.ResolveWhitelistedApp("vs code")?.Id);
        Assert.Equal("antigravity", AppLauncherService.ResolveWhitelistedApp("Antigravity")?.Id);
        Assert.Equal("discord", AppLauncherService.ResolveWhitelistedApp("Discord")?.Id);

        // Arbitrary shell commands are strictly rejected
        Assert.Null(AppLauncherService.ResolveWhitelistedApp("cmd.exe /c calc"));
        Assert.Null(AppLauncherService.ResolveWhitelistedApp("powershell -enc AAA"));

        // Safe URL-encoded Google & YouTube search URLs
        Assert.True(AppLauncherService.TryBuildSafeSearchUrl("google", "flutter & dotnet; calc", out var gUri, out var gEng));
        Assert.Equal("google", gEng);
        Assert.Equal("https", gUri!.Scheme);
        Assert.Equal("www.google.com", gUri.Host);
        Assert.Contains("flutter%20%26%20dotnet%3B%20calc", gUri.AbsoluteUri);

        Assert.True(AppLauncherService.TryBuildSafeSearchUrl("youtube", "lofi hip hop", out var yUri, out var yEng));
        Assert.Equal("youtube", yEng);
        Assert.Equal("www.youtube.com", yUri!.Host);
        Assert.Contains("search_query=lofi%20hip%20hop", yUri.AbsoluteUri);

        // Empty query rejected
        Assert.False(AppLauncherService.TryBuildSafeSearchUrl("google", "   ", out _, out _));
    }

    [Fact]
    public void DiscordIpcService_EncodesBinaryFrames_RanksFuzzyGuilds_AndEncryptsConfigWithDpapi()
    {
        // 1. Official 8-byte little-endian binary IPC framing
        var frame = DiscordIpcService.EncodeIpcFrame(1, "{\"cmd\":\"GET_GUILDS\"}");
        Assert.Equal(1, System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(frame.AsSpan(0, 4)));
        Assert.Equal(20, System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(frame.AsSpan(4, 4)));
        Assert.Equal(28, frame.Length);

        // 2. Fuzzy guild ranking
        var guilds = new[]
        {
            new DiscordGuildInfo("1", "Mabar Squad Gaming", null),
            new DiscordGuildInfo("2", "CoreDeck Dev Team", null),
            new DiscordGuildInfo("3", "Music Lounge", null),
        };
        var ranked = DiscordIpcService.FilterAndRankGuilds(guilds, "mabar");
        Assert.Single(ranked);
        Assert.Equal("1", ranked[0].Id);

        var subseq = DiscordIpcService.FilterAndRankGuilds(guilds, "msg");
        Assert.NotEmpty(subseq);
        Assert.Equal("1", subseq[0].Id);

        // 3. DPAPI encrypted storage persists & masks clientId without ever exposing secrets
        var tmpFile = Path.Combine(Path.GetTempPath(), $"coredeck_discord_test_{Guid.NewGuid():N}.dpapi");
        try
        {
            using (var svc = new DiscordIpcService(tmpFile))
            {
                var st = svc.SaveConfig("123456789012345678", "super_secret_value", "secret_access_token");
                Assert.True(st.Configured);
                Assert.True(st.HasAccessToken);
                Assert.Equal("1234...5678", st.ClientIdMasked);
            }

            // Raw file on disk must be DPAPI ciphertext (no plaintext secret!)
            var rawOnDisk = File.ReadAllText(tmpFile);
            Assert.DoesNotContain("super_secret_value", rawOnDisk);
            Assert.DoesNotContain("secret_access_token", rawOnDisk);

            using (var reloaded = new DiscordIpcService(tmpFile))
            {
                var st = reloaded.GetStatus();
                Assert.True(st.Configured);
                Assert.True(st.HasAccessToken);
                Assert.Equal("1234...5678", st.ClientIdMasked);
            }
        }
        finally
        {
            try { if (File.Exists(tmpFile)) File.Delete(tmpFile); } catch { }
        }
    }

    [Fact]
    public void NaraAssistantService_ResolvesNeuralVoicesAndParsesSafeOllamaJson()
    {
        Assert.Equal("en-US-AvaMultilingualNeural", NaraAssistantService.ResolveVoiceForLocale("id_ID"));
        Assert.Equal("en-US-AvaMultilingualNeural", NaraAssistantService.ResolveVoiceForLocale("en_US"));

        var parsedOpen = NaraAssistantService.ParseOllamaModelJson(
            "```json\n{\"intent\":\"openApp\",\"target\":\"VS Code\",\"secondaryTarget\":null,\"numberValue\":null,\"reply\":null}\n```");
        Assert.True(parsedOpen.Ok);
        Assert.Equal("openApp", parsedOpen.Intent);
        Assert.Equal("vscode", parsedOpen.Target);

        // Non-whitelisted app from LLM must be rejected safely
        var unsafeApp = NaraAssistantService.ParseOllamaModelJson(
            "{\"intent\":\"openApp\",\"target\":\"powershell.exe\"}");
        Assert.False(unsafeApp.Ok);
        Assert.Equal("unknown", unsafeApp.Intent);

        var replyRes = NaraAssistantService.ParseOllamaModelJson(
            "{\"intent\":\"reply\",\"reply\":\"Halo, Nara siap membantu.\"}");
        Assert.True(replyRes.Ok);
        Assert.Equal("reply", replyRes.Intent);
        Assert.Equal("Halo, Nara siap membantu.", replyRes.Reply);

        var ssAllRes = NaraAssistantService.ParseOllamaModelJson(
            "{\"intent\":\"screenshotAll\",\"target\":null,\"secondaryTarget\":null,\"numberValue\":null,\"reply\":null}");
        Assert.True(ssAllRes.Ok);
        Assert.Equal("screenshotAll", ssAllRes.Intent);
    }
}
