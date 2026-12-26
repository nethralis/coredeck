using System.Text;
using CoreDeck.Agent.Modules.ClipDrop;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class ClipDropModulesTests : IDisposable
{
    private readonly string _tempDir;

    public ClipDropModulesTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "CoreDeckClipDropTests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void ClipboardSyncService_DeduplicatesSameContent_PreventsEchoLoop()
    {
        using var svc = new ClipboardSyncService();
        int eventCount = 0;
        svc.PcClipboardChanged += _ => eventCount++;

        var first = svc.ProcessOsClipboardText("hello coredeck");
        Assert.NotNull(first);
        Assert.Equal(1, eventCount);

        // Same text again must NOT fire duplicate event
        var dup = svc.ProcessOsClipboardText("hello coredeck");
        Assert.Null(dup);
        Assert.Equal(1, eventCount);

        // New text fires again
        var second = svc.ProcessOsClipboardText("new text");
        Assert.NotNull(second);
        Assert.Equal(2, eventCount);
        Assert.Equal(2, svc.GetHistory().Count);
    }

    [Fact]
    public async Task FileTransferService_SanitizesTraversal_HandlesCollisionsAndResolvesSafely()
    {
        Assert.Equal("evil.exe", FileTransferService.SanitizeFileName(@"..\..\Windows\System32\evil.exe"));
        Assert.Equal("notes.txt", FileTransferService.SanitizeFileName("../dir/notes.txt"));

        var svc = new FileTransferService(_tempDir);

        await using var s1 = new MemoryStream(Encoding.UTF8.GetBytes("first payload"));
        var saved1 = await svc.SaveIncomingFileAsync("../report.txt", s1);
        Assert.Equal("report.txt", saved1.Name);
        Assert.Equal(13, saved1.SizeBytes);

        // Second upload with same name must NOT overwrite — appends (1)
        await using var s2 = new MemoryStream(Encoding.UTF8.GetBytes("second payload"));
        var saved2 = await svc.SaveIncomingFileAsync("report.txt", s2);
        Assert.Equal("report (1).txt", saved2.Name);

        var files = svc.ListFiles();
        Assert.Equal(2, files.Count);

        // Download resolver allows valid file and rejects traversal
        Assert.NotNull(svc.ResolveExistingFilePath("report.txt"));
        Assert.Null(svc.ResolveExistingFilePath("../report.txt"));
        Assert.Null(svc.ResolveExistingFilePath("..\\report.txt"));
        Assert.Null(svc.ResolveExistingFilePath("nonexistent.bin"));

        // Safe delete (single & batch) blocks traversal and deletes valid files
        Assert.False(svc.DeleteFile("../report.txt"));
        Assert.True(svc.DeleteFile("report.txt"));
        Assert.Single(svc.ListFiles());
        Assert.Equal(1, svc.DeleteFiles(new[] { "report (1).txt", "missing.txt" }));
        Assert.Empty(svc.ListFiles());
    }
}
