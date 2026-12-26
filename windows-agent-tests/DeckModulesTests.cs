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
}
