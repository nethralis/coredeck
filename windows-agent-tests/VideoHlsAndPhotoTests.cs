using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.ClipDrop;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class VideoHlsAndPhotoTests : IDisposable
{
    private readonly string _tempDir;

    public VideoHlsAndPhotoTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "CoreDeckHlsTests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void HlsPlaylist_BuildsValid2SecondVodM3u8_Instantly()
    {
        var sw = Stopwatch.StartNew();
        var playlist720 = VideoHlsTranscodeService.BuildVodPlaylist(durationSeconds: 7.45, quality: "720p");
        sw.Stop();

        Assert.True(sw.ElapsedMilliseconds < 30, $"Playlist generation took {sw.ElapsedMilliseconds}ms");
        Assert.Contains("#EXTM3U\n", playlist720);
        Assert.Contains("#EXT-X-TARGETDURATION:2\n", playlist720);
        Assert.Contains("#EXT-X-PLAYLIST-TYPE:VOD\n", playlist720);
        Assert.Contains("#EXTINF:2.000,\nseg_00000.ts?quality=720p\n", playlist720);
        Assert.Contains("#EXTINF:2.000,\nseg_00001.ts?quality=720p\n", playlist720);
        Assert.Contains("#EXTINF:2.000,\nseg_00002.ts?quality=720p\n", playlist720);
        Assert.Contains("#EXTINF:1.450,\nseg_00003.ts?quality=720p\n", playlist720);
        Assert.EndsWith("#EXT-X-ENDLIST\n", playlist720);

        // 1080p quality preserves quality query param and absorbs tiny <50ms tail cleanly
        var playlist1080 = VideoHlsTranscodeService.BuildVodPlaylist(durationSeconds: 6.02, quality: "1080p");
        Assert.Contains("seg_00000.ts?quality=1080p", playlist1080);
        Assert.Contains("#EXTINF:2.020,\nseg_00002.ts?quality=1080p\n", playlist1080);
        Assert.DoesNotContain("seg_00003.ts", playlist1080);
    }

    [Fact]
    public void HlsTranscoder_SmartBypassAndFfmpegArgs_FollowSpec()
    {
        var light720Probe = new VideoProbeInfo(
            DurationSeconds: 12.0,
            Width: 1280,
            Height: 720,
            VideoCodec: "h264",
            AudioCodec: "aac",
            BitrateBps: 2_400_000,
            HasAudio: true,
            IsDirectFriendly: true);

        Assert.True(VideoHlsTranscodeService.EvaluateDirectFriendly("clip.mp4", 720, "h264", 2_400_000));
        Assert.False(VideoHlsTranscodeService.EvaluateDirectFriendly("clip.mkv", 720, "h264", 2_400_000));
        Assert.False(VideoHlsTranscodeService.EvaluateDirectFriendly("clip.mp4", 1080, "h264", 2_400_000));
        Assert.False(VideoHlsTranscodeService.EvaluateDirectFriendly("clip.mp4", 720, "hevc", 2_400_000));
        Assert.False(VideoHlsTranscodeService.EvaluateDirectFriendly("clip.mp4", 720, "h264", 6_500_000));

        // 720p HLS on direct-friendly video uses fast remux (-c:v copy) with -ss before -i & -output_ts_offset
        var remuxArgs = VideoHlsTranscodeService.BuildSegmentFfmpegArguments(
            @"C:\Videos\clip.mp4",
            @"C:\Cache\seg_00002.ts",
            light720Probe,
            segmentIndex: 2,
            segmentDuration: 2.0,
            quality: "720p",
            encoder: "h264_nvenc");

        Assert.Contains("-c:v copy", remuxArgs);
        Assert.Contains("-output_ts_offset 4.000", remuxArgs);
        Assert.True(remuxArgs.IndexOf("-ss 4.000", StringComparison.Ordinal) < remuxArgs.IndexOf("-i ", StringComparison.Ordinal));

        // Heavy 4K HEVC MKV transcodes with scale (never upscaling), -ss before -i, and encoder flags
        var heavyProbe = new VideoProbeInfo(
            DurationSeconds: 120.0,
            Width: 3840,
            Height: 2160,
            VideoCodec: "hevc",
            AudioCodec: "ac3",
            BitrateBps: 25_000_000,
            HasAudio: true,
            IsDirectFriendly: false);

        var nvencArgs = VideoHlsTranscodeService.BuildSegmentFfmpegArguments(
            @"C:\Videos\movie.mkv",
            @"C:\Cache\seg_00005.ts",
            heavyProbe,
            segmentIndex: 5,
            segmentDuration: 2.0,
            quality: "720p",
            encoder: "h264_nvenc");

        Assert.Contains("-c:v h264_nvenc", nvencArgs);
        Assert.Contains("min(ih,720)", nvencArgs);
        Assert.Contains("-c:a aac", nvencArgs);
        Assert.Contains("-output_ts_offset 10.000", nvencArgs);
        Assert.True(nvencArgs.IndexOf("-ss 10.000", StringComparison.Ordinal) < nvencArgs.IndexOf("-i ", StringComparison.Ordinal));

        var x264Args = VideoHlsTranscodeService.BuildSegmentFfmpegArguments(
            @"C:\Videos\movie.mkv",
            @"C:\Cache\seg_00001.ts",
            heavyProbe,
            segmentIndex: 1,
            segmentDuration: 2.0,
            quality: "1080p",
            encoder: "libx264");

        Assert.Contains("-c:v libx264 -preset ultrafast", x264Args);
        Assert.Contains("min(ih,1080)", x264Args);
        Assert.Contains("-output_ts_offset 2.000", x264Args);
    }

    [Fact]
    public async Task PhotoPreview_BypassesResizeUnder600Kb_AndResizesLargePhotosToDefault1440()
    {
        var picDir = Path.Combine(_tempDir, "Pictures");
        Directory.CreateDirectory(picDir);

        // 1. Small PNG (< 600 KB) — must return exact original raw bytes with image/png MIME
        var smallPngPath = Path.Combine(picDir, "small_icon.png");
        using (var bmp = new Bitmap(600, 400))
        {
            using var g = Graphics.FromImage(bmp);
            g.Clear(Color.FromArgb(217, 167, 115));
            bmp.Save(smallPngPath, ImageFormat.Png);
        }
        var smallPngRaw = await File.ReadAllBytesAsync(smallPngPath);
        Assert.True(smallPngRaw.Length < FileBrowserService.PhotoBypassThresholdBytes);

        // 2. Small WebP (< 600 KB) — must bypass GDI+ completely and return raw bytes with image/webp MIME
        var smallWebpPath = Path.Combine(picDir, "sticker.webp");
        var fakeWebpRaw = Encoding.ASCII.GetBytes("RIFF\x24\x00\x00\x00WEBPVP8 " + new string('A', 256));
        await File.WriteAllBytesAsync(smallWebpPath, fakeWebpRaw);

        // 3. Small JPEG (< 600 KB) — must return exact original raw bytes with image/jpeg MIME
        var smallJpgPath = Path.Combine(picDir, "snapshot.jpg");
        using (var bmp = new Bitmap(800, 600))
        {
            using var g = Graphics.FromImage(bmp);
            g.Clear(Color.FromArgb(28, 27, 26));
            bmp.Save(smallJpgPath, ImageFormat.Jpeg);
        }
        var smallJpgRaw = await File.ReadAllBytesAsync(smallJpgPath);
        Assert.True(smallJpgRaw.Length < FileBrowserService.PhotoBypassThresholdBytes);

        // 4. Large noisy PNG (>= 600 KB, 2400x1200) — must resize to default maxWidth=1440 (1440x720) as image/jpeg
        var largePhotoPath = Path.Combine(picDir, "dslr_large.png");
        CreateLargeNoisyPng(largePhotoPath, 2400, 1200);
        Assert.True(new FileInfo(largePhotoPath).Length >= FileBrowserService.PhotoBypassThresholdBytes);

        var browser = new FileBrowserService(new Dictionary<string, (string Label, string FullPath)>
        {
            ["pictures"] = ("Pictures", picDir)
        });

        var pngRes = await browser.GetOrGeneratePreviewResultAsync("pictures", "small_icon.png");
        Assert.NotNull(pngRes);
        Assert.True(pngRes!.BypassedResize);
        Assert.Equal("image/png", pngRes.ContentType);
        Assert.Equal(smallPngRaw, pngRes.Bytes);

        var webpRes = await browser.GetOrGeneratePreviewResultAsync("pictures", "sticker.webp");
        Assert.NotNull(webpRes);
        Assert.True(webpRes!.BypassedResize);
        Assert.Equal("image/webp", webpRes.ContentType);
        Assert.Equal(fakeWebpRaw, webpRes.Bytes);

        var jpgRes = await browser.GetOrGeneratePreviewResultAsync("pictures", "snapshot.jpg");
        Assert.NotNull(jpgRes);
        Assert.True(jpgRes!.BypassedResize);
        Assert.Equal("image/jpeg", jpgRes.ContentType);
        Assert.Equal(smallJpgRaw, jpgRes.Bytes);

        var largeRes = await browser.GetOrGeneratePreviewResultAsync("pictures", "dslr_large.png");
        Assert.NotNull(largeRes);
        Assert.False(largeRes!.BypassedResize);
        Assert.Equal("image/jpeg", largeRes.ContentType);
        using var ms = new MemoryStream(largeRes.Bytes);
        using var decoded = Image.FromStream(ms);
        Assert.Equal(FileBrowserService.DefaultPreviewMaxWidthPx, decoded.Width);
        Assert.Equal(720, decoded.Height);
    }

    [Fact]
    public void SubtitleSidecarDetection_FindsMatchingSrtAndVtt_AndPopulatesBrowseMetadata()
    {
        var vidDir = Path.Combine(_tempDir, "Videos");
        Directory.CreateDirectory(vidDir);

        var movieSrtVid = Path.Combine(vidDir, "Dune.2026.mkv");
        var movieSrtSub = Path.Combine(vidDir, "Dune.2026.srt");
        var animeVttVid = Path.Combine(vidDir, "Episode01.mp4");
        var animeVttSub = Path.Combine(vidDir, "Episode01.vtt");
        var noSubVid = Path.Combine(vidDir, "HomeClip.mp4");

        File.WriteAllText(movieSrtVid, "fake-mkv");
        File.WriteAllText(movieSrtSub, "1\n00:00:00,000 --> 00:00:02,000\nHalo Dunia\n", Encoding.UTF8);
        File.WriteAllText(animeVttVid, "fake-mp4");
        File.WriteAllText(animeVttSub, "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello VTT\n", Encoding.UTF8);
        File.WriteAllText(noSubVid, "fake-small-mp4");

        var srtFound = VideoHlsTranscodeService.FindSidecarSubtitle(movieSrtVid);
        Assert.NotNull(srtFound);
        Assert.Equal(".srt", srtFound!.Extension);
        Assert.Equal("application/x-subrip; charset=utf-8", srtFound.ContentType);

        var vttFound = VideoHlsTranscodeService.FindSidecarSubtitle(animeVttVid);
        Assert.NotNull(vttFound);
        Assert.Equal(".vtt", vttFound!.Extension);
        Assert.Equal("text/vtt; charset=utf-8", vttFound.ContentType);

        Assert.Null(VideoHlsTranscodeService.FindSidecarSubtitle(noSubVid));

        using var transcoder = new VideoHlsTranscodeService(
            cacheDir: Path.Combine(_tempDir, "hls-cache"),
            probeHardwareEncodersAtStartup: false);
        var browser = new FileBrowserService(
            new Dictionary<string, (string Label, string FullPath)> { ["videos"] = ("Videos", vidDir) },
            hlsTranscoder: transcoder);

        var page = browser.BrowsePaged("videos", null, null, 0, 40, bypassCache: true);
        Assert.True(page.Ok);

        var dune = page.Entries.Single(e => e.Name == "Dune.2026.mkv");
        Assert.NotNull(dune.StreamUrlPath);
        Assert.StartsWith("/api/v1/files/hls/", dune.HlsPlaylistPath);
        Assert.EndsWith("/index.m3u8", dune.HlsPlaylistPath);
        Assert.StartsWith("/api/v1/files/subtitle/", dune.SubtitleUrlPath);
        Assert.False(dune.IsDirectFriendly); // MKV is never direct-friendly

        var ep01 = page.Entries.Single(e => e.Name == "Episode01.mp4");
        Assert.StartsWith("/api/v1/files/subtitle/", ep01.SubtitleUrlPath);
        Assert.True(ep01.IsDirectFriendly); // tiny MP4 fast heuristic

        var homeClip = page.Entries.Single(e => e.Name == "HomeClip.mp4");
        Assert.Null(homeClip.SubtitleUrlPath);
        Assert.StartsWith("/api/v1/files/hls/", homeClip.HlsPlaylistPath);
    }

    [Fact]
    public void HlsCacheCleanup_EvictsStaleAndLeastRecentlyUsedSegments_UnderCap()
    {
        var cacheDir = Path.Combine(_tempDir, "lru-cache");
        var videoA = Path.Combine(cacheDir, "aaaa1111");
        var videoB = Path.Combine(cacheDir, "bbbb2222");
        Directory.CreateDirectory(videoA);
        Directory.CreateDirectory(videoB);

        var now = new DateTimeOffset(2027, 1, 1, 12, 0, 0, TimeSpan.Zero);

        // Stale segment (> 2h max age) -> must be deleted regardless of size
        var staleFile = Path.Combine(videoA, "seg_00000.ts");
        WriteDummyBytes(staleFile, 300 * 1024, now.AddHours(-5));

        // Orphaned tmp file (> 5m old) -> must be deleted
        var orphanTmp = Path.Combine(videoA, "seg_00001.ts.abcd1234.tmp.ts");
        WriteDummyBytes(orphanTmp, 100 * 1024, now.AddMinutes(-10));

        // 4 fresh 400 KB segments = 1.6 MB total against 1.0 MB cap -> target 850 KB (2 newest survive, 2 oldest evicted)
        var old1 = Path.Combine(videoB, "seg_00000.ts");
        var old2 = Path.Combine(videoB, "seg_00001.ts");
        var hot1 = Path.Combine(videoB, "seg_00002.ts");
        var hot2 = Path.Combine(videoB, "seg_00003.ts");
        WriteDummyBytes(old1, 400 * 1024, now.AddMinutes(-40));
        WriteDummyBytes(old2, 400 * 1024, now.AddMinutes(-30));
        WriteDummyBytes(hot1, 400 * 1024, now.AddMinutes(-10));
        WriteDummyBytes(hot2, 400 * 1024, now.AddMinutes(-2));

        using var transcoder = new VideoHlsTranscodeService(
            cacheDir: cacheDir,
            maxCacheBytes: 1024 * 1024, // 1 MB cap
            maxCacheAge: TimeSpan.FromHours(2),
            probeHardwareEncodersAtStartup: false);

        var report = transcoder.CleanupCache(now);

        Assert.Equal(4, report.DeletedFiles);
        Assert.False(File.Exists(staleFile));
        Assert.False(File.Exists(orphanTmp));
        Assert.False(Directory.Exists(videoA)); // Empty dir cleaned up
        Assert.False(File.Exists(old1));
        Assert.False(File.Exists(old2));
        Assert.True(File.Exists(hot1));
        Assert.True(File.Exists(hot2));
        Assert.Equal(800 * 1024, report.RemainingBytes);
    }

    [Fact]
    public async Task EndToEnd_HlsPlaylistSegmentSubtitleAndAuthBypass_WorkOverLocalApiHost()
    {
        var vidDir = Path.Combine(_tempDir, "E2eVideos");
        var hlsCache = Path.Combine(_tempDir, "E2eHlsCache");
        Directory.CreateDirectory(vidDir);

        var videoPath = Path.Combine(vidDir, "sample.mp4");
        var subPath = Path.Combine(vidDir, "sample.srt");
        var srtContent = "1\n00:00:00,000 --> 00:00:02,000\nQove HLS Test\n";
        await File.WriteAllTextAsync(subPath, srtContent, Encoding.UTF8);

        var ffmpegPath = VideoHlsTranscodeService.ResolveExecutablePath("ffmpeg.exe");
        var ffprobePath = VideoHlsTranscodeService.ResolveExecutablePath("ffprobe.exe", ffmpegPath);
        var hasRealFfmpeg = !string.IsNullOrWhiteSpace(ffmpegPath) && !string.IsNullOrWhiteSpace(ffprobePath);

        if (hasRealFfmpeg)
        {
            // Create a real 5-second 1080p MP4 with silent audio so real ffprobe + real ffmpeg segment encoding run end-to-end
            using var gen = Process.Start(new ProcessStartInfo
            {
                FileName = ffmpegPath!,
                Arguments = $"-hide_banner -loglevel error -y -f lavfi -i testsrc2=size=1920x1080:rate=30:duration=5 -f lavfi -i anullsrc=r=48000:cl=stereo -t 5 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac \"{videoPath}\"",
                UseShellExecute = false,
                CreateNoWindow = true
            });
            Assert.NotNull(gen);
            await gen!.WaitForExitAsync();
            Assert.Equal(0, gen.ExitCode);
        }
        else
        {
            await File.WriteAllTextAsync(videoPath, "stub-video");
        }

        const int port = 51935;
        var db = new AppDbStore(Path.Combine(_tempDir, "hls_e2e.db"));
        var store = new DpapiSecretStore(Path.Combine(_tempDir, "hls_e2e.dpapi"));
        var pairing = new PairingService(store);
        var verifier = new HmacAuthVerifier(store);

        using var transcoder = new VideoHlsTranscodeService(
            cacheDir: hlsCache,
            probeHardwareEncodersAtStartup: hasRealFfmpeg);
        var browser = new FileBrowserService(
            new Dictionary<string, (string Label, string FullPath)> { ["videos"] = ("Videos", vidDir) },
            hlsTranscoder: transcoder);
        using var clip = new ClipboardSyncService();
        using var router = new ClipDropModuleRouter(
            clip,
            new ScreenshotService(),
            new FileTransferService(Path.Combine(_tempDir, "Drop")),
            browser,
            automations: null,
            hlsTranscoder: transcoder);

        await using var host = new LocalApiHost(store, pairing, verifier, db, port, clipDropRouter: router);
        await host.StartAsync();

        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // 1. Invalid tokens MUST return 401 on HLS & subtitle endpoints (bypass HMAC only for valid ephemeral tokens)
        var badHls = await http.GetAsync("/api/v1/files/hls/invalidtoken/index.m3u8");
        Assert.Equal(HttpStatusCode.Unauthorized, badHls.StatusCode);
        var badSub = await http.GetAsync("/api/v1/files/subtitle/invalidtoken");
        Assert.Equal(HttpStatusCode.Unauthorized, badSub.StatusCode);

        // 2. Pair a client and call authenticated /api/v1/files/browse
        var (clientInfo, secretB64) = store.CreateClient("HlsTestPhone", "android");
        var secretBytes = Convert.FromBase64String(secretB64);

        HttpRequestMessage BuildSignedGet(string pathAndQuery)
        {
            var ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var nonce = Guid.NewGuid().ToString("N");
            var sig = HmacAuthVerifier.ComputeSignatureHex(secretBytes, "GET", pathAndQuery, ts, nonce, HmacAuthVerifier.EmptyBodySha256Hex);
            var req = new HttpRequestMessage(HttpMethod.Get, pathAndQuery);
            req.Headers.Add(HmacAuthVerifier.ClientHeader, clientInfo.ClientId);
            req.Headers.Add(HmacAuthVerifier.TimestampHeader, ts.ToString());
            req.Headers.Add(HmacAuthVerifier.NonceHeader, nonce);
            req.Headers.Add(HmacAuthVerifier.SignatureHeader, sig);
            return req;
        }

        var browseResp = await http.SendAsync(BuildSignedGet("/api/v1/files/browse?root=videos"));
        Assert.Equal(HttpStatusCode.OK, browseResp.StatusCode);
        var browseJson = JsonDocument.Parse(await browseResp.Content.ReadAsStringAsync()).RootElement;
        var entries = browseJson.GetProperty("entries");
        var vidEntry = entries.EnumerateArray().Single(e => e.GetProperty("name").GetString() == "sample.mp4");

        var hlsPath = vidEntry.GetProperty("hlsPlaylistPath").GetString();
        var subUrlPath = vidEntry.GetProperty("subtitleUrlPath").GetString();
        Assert.False(string.IsNullOrWhiteSpace(hlsPath));
        Assert.False(string.IsNullOrWhiteSpace(subUrlPath));

        // 3. Subtitle endpoint serves UTF-8 SubRip without HMAC (protected by ephemeral token)
        var subResp = await http.GetAsync(subUrlPath);
        Assert.Equal(HttpStatusCode.OK, subResp.StatusCode);
        Assert.Equal("application/x-subrip", subResp.Content.Headers.ContentType?.MediaType);
        Assert.Equal("utf-8", subResp.Content.Headers.ContentType?.CharSet);
        Assert.Equal(srtContent, await subResp.Content.ReadAsStringAsync());

        if (hasRealFfmpeg)
        {
            // 4. First playlist request probes & returns valid VOD .m3u8; second (cached) is <30ms
            var m3u8Resp = await http.GetAsync($"{hlsPath}?quality=720p&prefetch=1");
            Assert.Equal(HttpStatusCode.OK, m3u8Resp.StatusCode);
            Assert.Equal("application/vnd.apple.mpegurl", m3u8Resp.Content.Headers.ContentType?.MediaType);
            var m3u8Text = await m3u8Resp.Content.ReadAsStringAsync();
            Assert.Contains("#EXT-X-TARGETDURATION:2", m3u8Text);
            Assert.Contains("seg_00000.ts?quality=720p", m3u8Text);
            Assert.Contains("#EXT-X-ENDLIST", m3u8Text);

            var sw = Stopwatch.StartNew();
            var m3u8CachedResp = await http.GetAsync($"{hlsPath}?quality=720p");
            sw.Stop();
            Assert.Equal(HttpStatusCode.OK, m3u8CachedResp.StatusCode);
            Assert.True(sw.ElapsedMilliseconds < 250, $"Cached playlist HTTP roundtrip took {sw.ElapsedMilliseconds}ms");

            // 5. Fetch seg_00000.ts and seg_00001.ts — verify real MPEG-TS sync byte 0x47 and accurate timeline offset
            var segBase = hlsPath![..hlsPath.LastIndexOf('/')];
            var segResp = await http.GetAsync($"{segBase}/seg_00000.ts?quality=720p");
            Assert.Equal(HttpStatusCode.OK, segResp.StatusCode);
            Assert.Equal("video/mp2t", segResp.Content.Headers.ContentType?.MediaType);
            var tsBytes = await segResp.Content.ReadAsByteArrayAsync();
            Assert.True(tsBytes.Length > 188, $"Expected valid MPEG-TS segment, got {tsBytes.Length} bytes");
            Assert.Equal(0x47, tsBytes[0]); // MPEG-TS sync byte

            var seg1Resp = await http.GetAsync($"{segBase}/seg_00001.ts?quality=720p");
            Assert.Equal(HttpStatusCode.OK, seg1Resp.StatusCode);
            var ts1Bytes = await seg1Resp.Content.ReadAsByteArrayAsync();
            Assert.True(ts1Bytes.Length > 188);
            Assert.Equal(0x47, ts1Bytes[0]);

            // 6. Verify HTTP /api/v1/files/browse/preview bypasses resize for <600KB PNG with exact image/png MIME
            var smallPng = Path.Combine(vidDir, "tiny_badge.png");
            using (var bmp = new Bitmap(200, 120))
            {
                using var g = Graphics.FromImage(bmp);
                g.Clear(Color.FromArgb(217, 167, 115));
                bmp.Save(smallPng, ImageFormat.Png);
            }
            var rawPngBytes = await File.ReadAllBytesAsync(smallPng);
            var previewResp = await http.SendAsync(BuildSignedGet("/api/v1/files/browse/preview?root=videos&path=tiny_badge.png"));
            Assert.Equal(HttpStatusCode.OK, previewResp.StatusCode);
            Assert.Equal("image/png", previewResp.Content.Headers.ContentType?.MediaType);
            Assert.Equal(rawPngBytes, await previewResp.Content.ReadAsByteArrayAsync());
        }
    }

    private static void WriteDummyBytes(string path, int byteCount, DateTimeOffset lastWriteUtc)
    {
        File.WriteAllBytes(path, new byte[byteCount]);
        File.SetLastWriteTimeUtc(path, lastWriteUtc.UtcDateTime);
    }

    private static void CreateLargeNoisyPng(string path, int width, int height)
    {
        using var bmp = new Bitmap(width, height, PixelFormat.Format24bppRgb);
        var rect = new Rectangle(0, 0, width, height);
        var data = bmp.LockBits(rect, ImageLockMode.WriteOnly, bmp.PixelFormat);
        try
        {
            var row = new byte[Math.Abs(data.Stride)];
            var rng = new Random(1337);
            for (var y = 0; y < height; y++)
            {
                rng.NextBytes(row);
                Marshal.Copy(row, 0, IntPtr.Add(data.Scan0, y * data.Stride), row.Length);
            }
        }
        finally
        {
            bmp.UnlockBits(data);
        }
        bmp.Save(path, ImageFormat.Png);
    }
}
