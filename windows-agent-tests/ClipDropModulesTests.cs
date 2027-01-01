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

    [Fact]
    public void FileBrowserService_EnforcesWhitelist_BlocksTraversal_AndMintsStreamTokens()
    {
        var rootDir = Path.Combine(_tempDir, "BrowseRoot");
        var subDir = Path.Combine(rootDir, "Videos");
        Directory.CreateDirectory(subDir);
        var videoFile = Path.Combine(subDir, "clip.mp4");
        File.WriteAllText(videoFile, "fake-mp4-data");

        var browser = new FileBrowserService(new Dictionary<string, (string Label, string FullPath)>
        {
            ["downloads"] = ("Downloads", rootDir)
        });

        Assert.Single(browser.ListRoots());
        Assert.Null(browser.ResolveSafePath("system32", "", out _));
        Assert.Null(browser.ResolveSafePath("downloads", "../outside.txt", out _));
        Assert.Null(browser.ResolveSafePath("downloads", "Videos/../../outside.txt", out _));

        var (ok, _, entries, err) = browser.Browse("downloads", "", "clip");
        Assert.True(ok, err);
        Assert.Single(entries);
        Assert.Equal("clip.mp4", entries[0].Name);
        Assert.Equal("video", entries[0].Category);
        Assert.Equal("video/mp4", entries[0].MimeType);

        var minted = browser.CreateStreamToken("downloads", "Videos/clip.mp4");
        Assert.NotNull(minted);
        var valid = browser.ValidateStreamToken(minted!.Value.Token);
        Assert.NotNull(valid);
        Assert.Equal("video/mp4", valid!.ContentType);
        Assert.Null(browser.ValidateStreamToken("invalid_token"));
    }

    [Fact]
    public async Task FileBrowserService_GeneratesResizedPreview_AndAllowsDoubleDotInFileName()
    {
        var rootDir = Path.Combine(_tempDir, "PreviewRoot");
        Directory.CreateDirectory(rootDir);
        var largePhoto = Path.Combine(rootDir, "camera..50mp.png");

        using (var bmp = new System.Drawing.Bitmap(2800, 1400, System.Drawing.Imaging.PixelFormat.Format24bppRgb))
        {
            // Fill with non-repeating pixel data so the PNG exceeds the 600 KB bypass threshold.
            var rect = new System.Drawing.Rectangle(0, 0, bmp.Width, bmp.Height);
            var data = bmp.LockBits(rect, System.Drawing.Imaging.ImageLockMode.WriteOnly, bmp.PixelFormat);
            try
            {
                var rowBytes = new byte[Math.Abs(data.Stride)];
                var rng = new Random(42);
                for (var y = 0; y < bmp.Height; y++)
                {
                    rng.NextBytes(rowBytes);
                    System.Runtime.InteropServices.Marshal.Copy(rowBytes, 0, IntPtr.Add(data.Scan0, y * data.Stride), rowBytes.Length);
                }
            }
            finally
            {
                bmp.UnlockBits(data);
            }
            bmp.Save(largePhoto, System.Drawing.Imaging.ImageFormat.Png);
        }
        Assert.True(new FileInfo(largePhoto).Length >= FileBrowserService.PhotoBypassThresholdBytes);

        var browser = new FileBrowserService(new Dictionary<string, (string Label, string FullPath)>
        {
            ["pictures"] = ("Pictures", rootDir)
        });

        Assert.NotNull(browser.ResolveSafePath("pictures", "camera..50mp.png", out _));
        Assert.Null(browser.ResolveSafePath("pictures", "../outside.png", out _));

        var previewBytes = await browser.GetOrGeneratePreviewAsync("pictures", "camera..50mp.png", maxSize: 1920, quality: 82);
        Assert.NotNull(previewBytes);
        Assert.NotEmpty(previewBytes!);

        using var ms = new MemoryStream(previewBytes);
        using var decoded = System.Drawing.Image.FromStream(ms);
        Assert.Equal(1920, decoded.Width);
        Assert.Equal(960, decoded.Height);

        // Second call hits cache and returns identical bytes
        var cachedBytes = await browser.GetOrGeneratePreviewAsync("pictures", "camera..50mp.png", maxSize: 1920, quality: 82);
        Assert.NotNull(cachedBytes);
        Assert.Equal(previewBytes.Length, cachedBytes!.Length);
    }

    [Fact]
    public void FileBrowserService_ExposesExpandedUserPersonalFolders_AndStrictlyBlocksAllSystemPaths()
    {
        var defaultBrowser = new FileBrowserService();
        var rootIds = defaultBrowser.ListRoots().Select(r => r.Id).ToHashSet(StringComparer.OrdinalIgnoreCase);

        Assert.Contains("videos", rootIds);
        Assert.Contains("music", rootIds);
        Assert.Contains("pictures", rootIds);
        Assert.Contains("documents", rootIds);
        Assert.Contains("downloads", rootIds);
        Assert.Contains("desktop", rootIds);
        Assert.Contains("coredeck", rootIds);

        // Strictly block ALL system directories & drive root
        var blockedPaths = new[]
        {
            @"C:\",
            @"C:\Windows",
            @"C:\Windows\System32",
            @"C:\Windows\System32\cmd.exe",
            @"C:\Windows\SysWOW64",
            @"C:\Program Files",
            @"C:\Program Files\Common Files",
            @"C:\Program Files (x86)",
            @"C:\ProgramData",
            @"C:\$Recycle.Bin",
            @"C:\Recovery",
            @"\\localhost\c$\Windows"
        };
        foreach (var path in blockedPaths)
        {
            Assert.True(FileBrowserService.IsBlockedSystemPath(path), $"Expected system path '{path}' to be blocked");
        }

        // Custom roots pointing to system dirs are automatically rejected
        var restricted = new FileBrowserService(new Dictionary<string, (string Label, string FullPath)>
        {
            ["win"] = ("Windows", @"C:\Windows"),
            ["pf"] = ("Program Files", @"C:\Program Files"),
            ["safe"] = ("Safe", _tempDir)
        });
        Assert.Single(restricted.ListRoots());
        Assert.Null(restricted.ResolveSafePath("win", "", out _));
        Assert.Null(restricted.ResolveSafePath("pf", "", out _));
        Assert.NotNull(restricted.ResolveSafePath("safe", "", out _));
        Assert.Null(restricted.ResolveSafePath("safe", @"..\..\Windows\win.ini", out _));
        Assert.Null(restricted.ResolveSafePath("safe", @"C:\Windows\System32", out _));
    }

    [Fact]
    public void AutoSortSubfolders_HttpsUrlValidation_AndReadLaterWorkCleanly()
    {
        var ts = new DateTimeOffset(2026, 12, 27, 10, 0, 0, TimeSpan.Zero);
        // Screenshots are stored flat directly in Downloads\CoreDeck\ (no Screenshots/ subfolder)
        Assert.Null(FileTransferService.ResolveAutoSortSubfolder("CoreDeck_Screen_1.jpg", ts));
        Assert.Null(FileTransferService.ResolveAutoSortSubfolder("AutoClip_20261227_120000.jpg", ts));
        Assert.Equal("Images", FileTransferService.ResolveAutoSortSubfolder("photo.png", ts));
        Assert.Equal("Documents", FileTransferService.ResolveAutoSortSubfolder("notes.pdf", ts));
        Assert.Equal("Archives", FileTransferService.ResolveAutoSortSubfolder("backup.zip", ts));

        Assert.True(CoreDeck.Agent.Modules.Deck.AppLauncherService.TryValidateSafeHttpsUrl("https://github.com/nethralis/coredeck", out var okUri));
        Assert.Equal("github.com", okUri!.Host);
        Assert.False(CoreDeck.Agent.Modules.Deck.AppLauncherService.TryValidateSafeHttpsUrl("file:///C:/Windows/win.ini", out _));
        Assert.False(CoreDeck.Agent.Modules.Deck.AppLauncherService.TryValidateSafeHttpsUrl("javascript:alert(1)", out _));
        Assert.False(CoreDeck.Agent.Modules.Deck.AppLauncherService.TryValidateSafeHttpsUrl("http://example.com", out _));
    }
}
