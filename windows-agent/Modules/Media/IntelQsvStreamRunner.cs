using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;
using Microsoft.Win32;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Hardware-accelerated display capture & encoder supporting two explicit modes:
///   - Eco (default): strictly pinned to Intel UHD Graphics (VendorId 0x8086) so the
///     NVIDIA GTX 1650 Ti stays asleep in D3cold. Uses parallel `-f lavfi -i ddagrab` -> h264_qsv
///     (55-60 FPS) when Power Saving DXGI output is available, falling back cleanly to gdigrab -> h264_qsv.
///   - Turbo (opt-in): uses parallel `-f lavfi -i ddagrab` -> h264_nvenc (GTX 1650 Ti CUDA ULL zero-latency,
///     full 60 FPS) with automatic fallback to Intel QSV if NVENC is unavailable.
/// </summary>
public static class IntelQsvStreamRunner
{
    private const uint IntelVendorId = 0x8086;
    private const uint NvidiaVendorId = 0x10DE;
    private const int MaxRuntimeLogFileBytes = 256 * 1024;
    private const int MaxStderrBytesPerSession = 64 * 1024;
    private static readonly object RuntimeLogGate = new();
    private static int _activeStreamPriorityRefs;

    public const string TransportLan = "lan";
    public const string TransportUsb = "usb";

    public static ProcessPriorityClass ResolveFfmpegProcessPriority(bool gamingActive) =>
        gamingActive ? ProcessPriorityClass.Normal : ProcessPriorityClass.AboveNormal;

    internal static void AcquireStreamingPriority(Process? ffmpegProc, bool boostPriority = true)
    {
        if (!boostPriority)
        {
            return;
        }

        try
        {
            if (ffmpegProc is not null && !ffmpegProc.HasExited)
            {
                ffmpegProc.PriorityClass = ProcessPriorityClass.AboveNormal;
            }
        }
        catch { }

        if (Interlocked.Increment(ref _activeStreamPriorityRefs) == 1)
        {
            try
            {
                using var self = Process.GetCurrentProcess();
                if (self.PriorityClass == ProcessPriorityClass.Normal)
                {
                    self.PriorityClass = ProcessPriorityClass.AboveNormal;
                }
            }
            catch { }
        }
    }

    internal static void ReleaseStreamingPriority(bool boosted = true)
    {
        if (!boosted)
        {
            return;
        }

        if (Interlocked.Decrement(ref _activeStreamPriorityRefs) <= 0)
        {
            Interlocked.Exchange(ref _activeStreamPriorityRefs, 0);
            try
            {
                using var self = Process.GetCurrentProcess();
                if (self.PriorityClass == ProcessPriorityClass.AboveNormal)
                {
                    self.PriorityClass = ProcessPriorityClass.Normal;
                }
            }
            catch { }
        }
    }

    public static string NormalizeTransport(string? transport) =>
        string.Equals(transport?.Trim(), TransportUsb, StringComparison.OrdinalIgnoreCase)
            ? TransportUsb
            : TransportLan;

    public sealed record StreamEncodingProfile(
        string Transport,
        int Fps,
        int BitrateKbps,
        int MaxRateKbps,
        int BufSizeKbps,
        int Gop,
        int QvbrQuality,
        int ExtraHwFrames,
        string QsvPreset,
        string NvencPreset);

    /// <summary>
    /// Smooth zero-flicker recommended H.264 bitrate (kbps) scaled proportionally to resolution, FPS, and transport:
    ///   - 480p (<= 900w):  30fps = 1800k (LAN) / 2200k (USB), 60fps = 4000k
    ///   - 720p (<= 1360w): 30fps = 3200k (LAN) / 4000k (USB), 60fps = 7500k
    ///   - 900p (<= 1680w): 30fps = 4500k (LAN) / 5500k (USB), 60fps = 10500k
    ///   - 1080p (> 1680w): 30fps = 6000k (LAN) / 7500k (USB), 60fps = 14000k (LAN) / 16000k (USB)
    /// LAN 30 FPS targets anti-bufferbloat efficiency on 2.4 GHz Wi-Fi without sacrificing VBV smoothness.
    /// </summary>
    public static int RecommendBitrateKbps(int targetWidth, int fps, string? transport = TransportLan)
    {
        var normTransport = NormalizeTransport(transport);
        var isUsb = normTransport == TransportUsb;
        var isHighFps = Math.Clamp(fps, 15, 60) >= 45;
        var w = Math.Max(320, targetWidth);

        if (w <= 900)
        {
            return isHighFps ? 4000 : (isUsb ? 2200 : 1800);
        }
        if (w <= 1360)
        {
            return isHighFps ? 7500 : (isUsb ? 4000 : 3200);
        }
        if (w <= 1680)
        {
            return isHighFps ? 10500 : (isUsb ? 5500 : 4500);
        }
        if (isHighFps)
        {
            return isUsb ? 16000 : 14000;
        }
        return isUsb ? 7500 : 6000;
    }

    private static (int MinKbps, int MaxKbps) ResolveAntiFlickerBitrateBounds(
        int targetWidth,
        int clampedFps,
        string normTransport)
    {
        var isHighFps = clampedFps >= 45;
        var isUsb = normTransport == TransportUsb;
        var w = Math.Max(320, targetWidth);

        if (w <= 900) // 480p
        {
            return isHighFps ? (2500, isUsb ? 8000 : 7000) : (1500, 4500);
        }
        if (w <= 1360) // 720p
        {
            return isHighFps ? (4500, isUsb ? 14000 : 12000) : (2500, 7000);
        }
        if (w <= 1680) // 900p
        {
            return isHighFps ? (6500, isUsb ? 20000 : 16000) : (3500, 10000);
        }
        // 1080p
        return isHighFps ? (9000, isUsb ? 20000 : 16000) : (5000, 12000);
    }

    public static StreamEncodingProfile ResolveEncodingProfile(
        int fps,
        int bitrateKbps,
        string? transport = TransportLan,
        bool turboNvenc = false,
        int targetWidth = 1600)
    {
        var normTransport = NormalizeTransport(transport);
        var clampedFps = Math.Clamp(fps, 15, 60);
        var effectiveInputBitrate = bitrateKbps > 0
            ? bitrateKbps
            : RecommendBitrateKbps(targetWidth, clampedFps, normTransport);
        var (minBitrate, maxBitrate) = ResolveAntiFlickerBitrateBounds(targetWidth, clampedFps, normTransport);
        var clampedBitrate = Math.Clamp(effectiveInputBitrate, minBitrate, maxBitrate);

        // Stable 1.0s GOP across ALL modes (30 at 30fps, 60 at 60fps) eliminates 2Hz IDR QP pulsing.
        var gop = clampedFps;

        if (normTransport == TransportUsb)
        {
            if (turboNvenc)
            {
                // USB Turbo NVENC: smooth zero-flicker VBR (1.25x maxrate, 1.0x VBV bufsize, 1.0s GOP)
                // without 0.5s VBV choking while keeping sub-10ms USB decode latency.
                var maxRate = Math.Max(clampedBitrate + 1000, (int)Math.Round(clampedBitrate * 1.25));
                var bufSize = Math.Max(2000, clampedBitrate);
                return new StreamEncodingProfile(
                    Transport: TransportUsb,
                    Fps: clampedFps,
                    BitrateKbps: clampedBitrate,
                    MaxRateKbps: maxRate,
                    BufSizeKbps: bufSize,
                    Gop: gop,
                    QvbrQuality: ResolveQvbrQuality(clampedBitrate),
                    ExtraHwFrames: 4,
                    QsvPreset: "veryfast",
                    NvencPreset: "p1");
            }
            else
            {
                // USB Intel QSV anti-flicker tuning: 1.35x maxrate, 1.25x VBV bufsize, 1.0s GOP.
                // Live Intel UHD 630 benchmark confirmed ExtraHwFrames=4 (and 8 for vpp_qsv) is optimal:
                // extra_hw_frames is GPU surface pool capacity (not encode delay since -async_depth 1 -bf 0
                // MaxDecFrameBuffering=1), whereas lowering to 2 slightly throttled 1080p60 vpp_qsv (55-56fps vs 58fps).
                var maxRate = Math.Max(clampedBitrate + 1000, (int)Math.Round(clampedBitrate * 1.35));
                var bufSize = Math.Max(2000, (int)Math.Round(clampedBitrate * 1.25));
                return new StreamEncodingProfile(
                    Transport: TransportUsb,
                    Fps: clampedFps,
                    BitrateKbps: clampedBitrate,
                    MaxRateKbps: maxRate,
                    BufSizeKbps: bufSize,
                    Gop: gop,
                    QvbrQuality: ResolveQvbrQuality(clampedBitrate),
                    ExtraHwFrames: 4,
                    QsvPreset: "veryfast",
                    NvencPreset: "p1");
            }
        }
        else
        {
            // LAN/Wi-Fi anti-flicker tuning (both Eco QSV & Turbo NVENC):
            // Generous non-pumping VBV headroom (1.5x maxrate, 2.0x bufsize) + 1.0s GOP.
            var maxRate = Math.Max(clampedBitrate + 1000, (int)Math.Round(clampedBitrate * 1.5));
            var bufSize = Math.Max(2000, clampedBitrate * 2);
            return new StreamEncodingProfile(
                Transport: TransportLan,
                Fps: clampedFps,
                BitrateKbps: clampedBitrate,
                MaxRateKbps: maxRate,
                BufSizeKbps: bufSize,
                Gop: gop,
                QvbrQuality: ResolveQvbrQuality(clampedBitrate),
                ExtraHwFrames: 4,
                QsvPreset: "veryfast",
                NvencPreset: "p2");
        }
    }

    public sealed record DynamicRttStreamProfile(
        int RttMs,
        int TargetMaxWidth,
        int TargetFps,
        int TargetBitrateKbps,
        bool IsSteppedDown,
        string Tier,
        StreamEncodingProfile EncodingProfile);

    /// <summary>
    /// Auto dynamic RTT step-down is disabled: strictly locks resolution, FPS, and bitrate
    /// to the user's selected profile regardless of transient ping spikes.
    /// </summary>
    public static DynamicRttStreamProfile ResolveDynamicRttProfile(
        int rttMs,
        int requestedFps,
        int requestedBitrateKbps,
        string? transport = TransportLan,
        bool turboNvenc = false,
        int requestedMaxWidth = 1280)
    {
        var normTransport = NormalizeTransport(transport);
        var clampedWidth = Math.Clamp(requestedMaxWidth, 640, 1920);
        if (clampedWidth % 2 != 0) clampedWidth--;
        var clampedFps = Math.Clamp(requestedFps, 15, 60);
        var safeRtt = Math.Max(0, rttMs);

        var baseProfile = ResolveEncodingProfile(clampedFps, requestedBitrateKbps, normTransport, turboNvenc, targetWidth: clampedWidth);
        return new DynamicRttStreamProfile(
            RttMs: safeRtt,
            TargetMaxWidth: clampedWidth,
            TargetFps: baseProfile.Fps,
            TargetBitrateKbps: baseProfile.BitrateKbps,
            IsSteppedDown: false,
            Tier: "locked_user_profile",
            EncodingProfile: baseProfile);
    }

    public static string GetFfmpegRuntimeLogPath() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CoreDeck",
            "logs",
            "ffmpeg_runtime.log");

    public static int ResolveQvbrQuality(int bitrateKbps) =>
        bitrateKbps >= 10000 ? 18 : 20;

    public static void AppendFfmpegRuntimeLog(string text, string? logPathOverride = null, bool resetIfOversized = false)
    {
        try
        {
            var logPath = string.IsNullOrWhiteSpace(logPathOverride) ? GetFfmpegRuntimeLogPath() : logPathOverride;
            var dir = Path.GetDirectoryName(logPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            lock (RuntimeLogGate)
            {
                if (File.Exists(logPath) && new FileInfo(logPath).Length > MaxRuntimeLogFileBytes)
                {
                    File.WriteAllText(logPath, text, Encoding.UTF8);
                    return;
                }
                if (resetIfOversized && File.Exists(logPath) && new FileInfo(logPath).Length > MaxRuntimeLogFileBytes / 2)
                {
                    File.WriteAllText(logPath, text, Encoding.UTF8);
                    return;
                }
                File.AppendAllText(logPath, text, Encoding.UTF8);
            }
        }
        catch
        {
            // Runtime logging must never disrupt streaming.
        }
    }

    public sealed record IntelDxgiDiscovery(
        int? IntelAdapterIndex,
        int? IntelDdaOutputIndex,
        int? MatchedOutputIndex = null,
        bool HasNvidiaGpu = false);

    /// <summary>
    /// Locates Intel UHD (0x8086), NVIDIA (0x10DE), and the DXGI output index matching targetBounds.
    /// </summary>
    public static IntelDxgiDiscovery DiscoverIntelAdapter(Rectangle targetBounds)
    {
        IntPtr factoryPtr = IntPtr.Zero;
        int? intelAdapterIdx = null;
        int? intelOutputIdx = null;
        int? matchedOutputIdx = null;
        bool hasNvidia = false;

        try
        {
            var iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387"); // IDXGIFactory1
            if (CreateDXGIFactory1(ref iid, out factoryPtr) != 0 || factoryPtr == IntPtr.Zero)
            {
                return new IntelDxgiDiscovery(null, null);
            }

            var factory = (IDXGIFactory1)Marshal.GetObjectForIUnknown(factoryPtr);
            try
            {
                for (uint i = 0; i < 8; i++)
                {
                    var hr = factory.EnumAdapters1(i, out var adapter);
                    if (hr != 0 || adapter is null) break;
                    try
                    {
                        adapter.GetDesc1(out var desc);
                        if (desc.VendorId == IntelVendorId)
                        {
                            intelAdapterIdx ??= (int)i;
                        }
                        else if (desc.VendorId == NvidiaVendorId)
                        {
                            hasNvidia = true;
                        }

                        for (uint j = 0; j < 8; j++)
                        {
                            var ohr = adapter.EnumOutputs(j, out var output);
                            if (ohr != 0 || output is null) break;
                            try
                            {
                                output.GetDesc(out var odesc);
                                var w = odesc.Right - odesc.Left;
                                var h = odesc.Bottom - odesc.Top;
                                if (odesc.AttachedToDesktop != 0 &&
                                    odesc.Left == targetBounds.Left &&
                                    odesc.Top == targetBounds.Top &&
                                    w == targetBounds.Width &&
                                    h == targetBounds.Height)
                                {
                                    matchedOutputIdx ??= (int)j;
                                    if (desc.VendorId == IntelVendorId)
                                    {
                                        intelAdapterIdx = (int)i;
                                        intelOutputIdx = (int)j;
                                    }
                                }
                            }
                            finally
                            {
                                Marshal.ReleaseComObject(output);
                            }
                        }
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(adapter);
                    }
                }
            }
            finally
            {
                Marshal.ReleaseComObject(factory);
            }
        }
        catch
        {
            // Fallback gracefully if DXGI enumeration fails.
        }
        finally
        {
            if (factoryPtr != IntPtr.Zero)
            {
                Marshal.Release(factoryPtr);
            }
        }

        return new IntelDxgiDiscovery(intelAdapterIdx, intelOutputIdx, matchedOutputIdx, hasNvidia);
    }

    /// <summary>
    /// Ensures the documented Windows per-app Graphics preference (Power Saving = Intel UHD, GpuPreference=1)
    /// is configured for ffmpeg.exe on Optimus systems so DXGI Desktop Duplication (ddagrab) binds cleanly
    /// to Intel UHD's compositor outputs (internal eDP & MttVDD) at 55-60 FPS while CUDA/NVENC stays available
    /// in Turbo mode via explicit cuda=cu:0.
    /// </summary>
    public static bool EnsureFfmpegPowerSavingGpuPreference()
    {
        try
        {
            var ffmpegPath = ResolveFfmpegFullPath();
            if (string.IsNullOrWhiteSpace(ffmpegPath)) return false;

            using var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\DirectX\UserGpuPreferences");
            if (key is null) return false;

            var existing = key.GetValue(ffmpegPath) as string;
            if (!string.IsNullOrWhiteSpace(existing) &&
                existing.Contains("GpuPreference=1", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            key.SetValue(ffmpegPath, "GpuPreference=1;", RegistryValueKind.String);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static string? ResolveFfmpegFullPath()
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "where.exe",
                Arguments = "ffmpeg.exe",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var p = Process.Start(psi);
            if (p is null) return null;
            var line = p.StandardOutput.ReadLine()?.Trim();
            p.WaitForExit(1500);
            if (!string.IsNullOrWhiteSpace(line) && File.Exists(line))
            {
                return line;
            }
        }
        catch { }
        return null;
    }

    public static int? FindIntelDxgiAdapterIndex() =>
        DiscoverIntelAdapter(Rectangle.Empty).IntelAdapterIndex;

    public static bool IsFfmpegAvailable()
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "ffmpeg",
                Arguments = "-version",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var p = Process.Start(psi);
            if (p is null) return false;
            p.WaitForExit(1500);
            return p.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Streams low-latency H.264 Annex-B Access Units with standard BT.709 Limited Range (tv / yuv420p)
    /// for 100% consistent rendering across Android MediaCodec + Impeller SurfaceProducer decoders.
    /// - Eco mode (default): Intel UHD only (ddagrab_h264_qsv -> gdigrab_h264_qsv), keeping GTX 1650 Ti asleep (D3cold).
    /// - Turbo mode (opt-in): DXGI ddagrab + GTX 1650 Ti NVENC ULL zero-latency (60 FPS), with safe fallback to Intel QSV.
    /// </summary>
    public static async Task<(bool ProducedFrames, string EngineUsed)> RunIntelQsvH264StreamAsync(
        Rectangle monitorBounds,
        int maxWidth,
        int fps,
        int bitrateKbps,
        IntelDxgiDiscovery intel,
        LowLatencyH264FrameQueue frameQueue,
        StreamPerfTracker? perfTracker,
        CancellationToken ct,
        bool turboNvenc = false,
        string transport = TransportLan,
        bool gamingActive = false)
    {
        if (!intel.IntelAdapterIndex.HasValue && !turboNvenc)
        {
            return (false, "none");
        }

        var clampedWidth = Math.Clamp(maxWidth, 640, 1920);
        if (clampedWidth % 2 != 0) clampedWidth--;

        var targetW = Math.Min(monitorBounds.Width, clampedWidth);
        if (targetW % 2 != 0) targetW--;

        var targetH = (int)Math.Round(monitorBounds.Height * ((double)targetW / Math.Max(1, monitorBounds.Width)));
        targetH = Math.Clamp(targetH, 360, 2160);
        if (targetH % 2 != 0) targetH--;

        var profile = ResolveEncodingProfile(fps, bitrateKbps, transport, turboNvenc, targetWidth: targetW);
        var boostPriority = !(gamingActive || GamingCompanionService.IsGameActive());

        var ddaOutputIdx = intel.IntelDdaOutputIndex ?? intel.MatchedOutputIndex;
        bool ffmpegPowerSavingReady = ddaOutputIdx.HasValue && EnsureFfmpegPowerSavingGpuPreference();
        int ddaAdapterIdx = ffmpegPowerSavingReady ? 0 : (intel.IntelAdapterIndex ?? 0);

        // 0. Turbo Mode (opt-in): Parallel DXGI ddagrab + GTX 1650 Ti h264_nvenc ULL zero-latency (full 60 FPS)
        if (turboNvenc && intel.HasNvidiaGpu && ddaOutputIdx.HasValue)
        {
            perfTracker?.SetEngine("ddagrab_h264_nvenc");
            var nvencArgs = BuildH264DdaNvencArgs(
                ddaAdapterIdx,
                ddaOutputIdx.Value,
                monitorBounds,
                targetW,
                targetH,
                profile.Fps,
                profile.BitrateKbps,
                profile.MaxRateKbps,
                profile.BufSizeKbps,
                profile.Gop,
                profile.Transport);

            var nvencProduced = await RunFfmpegH264PipeAsync(nvencArgs, frameQueue, perfTracker, ct, boostPriority);
            if (nvencProduced || ct.IsCancellationRequested)
            {
                return (nvencProduced, "ddagrab_h264_nvenc");
            }
        }

        // 1. Eco Mode Primary (and Turbo fallback):
        //    1a) Hardware Intel VPP QSV pipeline (ddagrab -> hwupload -> vpp_qsv BT.709 TV -> h264_qsv)
        //        offloads 100% of scaling & BGRA->NV12 BT.709 color conversion onto Intel UHD hardware VPP
        //        (zero CPU libswscale, avoids FFmpeg 7.x dynamic-pool hwmap -22 failure, strictly D3cold-safe!).
        //    1b) Automatic fallback to existing swscale BT.709 BuildH264DdaArgs if Intel driver/filter rejects vpp_qsv.
        // Omit -low_delay_brc 1 on Intel UHD QSV (both LAN & USB) to eliminate 2Hz IDR/QP pulsing flicker.
        const bool useLowDelayBrc = false;
        if (intel.IntelAdapterIndex.HasValue && ddaOutputIdx.HasValue && (intel.IntelDdaOutputIndex.HasValue || ffmpegPowerSavingReady))
        {
            perfTracker?.SetEngine("ddagrab_vpp_qsv");
            var vppQsvArgs = BuildH264DdaVppQsvArgs(
                ddaAdapterIdx,
                ddaOutputIdx.Value,
                monitorBounds,
                targetW,
                targetH,
                profile.Fps,
                profile.BitrateKbps,
                profile.MaxRateKbps,
                profile.BufSizeKbps,
                profile.Gop,
                profile.QvbrQuality,
                profile.Transport,
                lowDelayBrc: useLowDelayBrc);

            var vppProduced = await RunFfmpegH264PipeAsync(vppQsvArgs, frameQueue, perfTracker, ct, boostPriority);
            if (vppProduced || ct.IsCancellationRequested)
            {
                return (vppProduced, "ddagrab_vpp_qsv");
            }

            // Automatic fallback to swscale BT.709 DDA -> h264_qsv if Intel driver/filter rejects vpp_qsv
            perfTracker?.SetEngine("ddagrab_h264_qsv");
            var ddaArgs = BuildH264DdaArgs(
                ddaAdapterIdx,
                ddaOutputIdx.Value,
                monitorBounds,
                targetW,
                targetH,
                profile.Fps,
                profile.BitrateKbps,
                profile.MaxRateKbps,
                profile.BufSizeKbps,
                profile.Gop,
                profile.QvbrQuality,
                profile.Transport,
                lowDelayBrc: useLowDelayBrc);

            var produced = await RunFfmpegH264PipeAsync(ddaArgs, frameQueue, perfTracker, ct, boostPriority);
            if (produced || ct.IsCancellationRequested)
            {
                return (produced, "ddagrab_h264_qsv");
            }
        }

        if (!intel.IntelAdapterIndex.HasValue)
        {
            return (false, "none");
        }

        // 2. Reliable Fallback: Intel UHD gdigrab -> accurate BT.709 Limited Range (tv) swscale -> h264_qsv (zero dGPU wake)
        perfTracker?.SetEngine("gdigrab_h264_qsv");
        int gdiAdapterIdx = ffmpegPowerSavingReady ? 0 : intel.IntelAdapterIndex.Value;
        var gdiArgs = BuildH264GdiArgs(
            gdiAdapterIdx,
            monitorBounds,
            targetW,
            targetH,
            profile.Fps,
            profile.BitrateKbps,
            profile.MaxRateKbps,
            profile.BufSizeKbps,
            profile.Gop,
            profile.QvbrQuality,
            profile.Transport,
            lowDelayBrc: useLowDelayBrc);

        var gdiProduced = await RunFfmpegH264PipeAsync(gdiArgs, frameQueue, perfTracker, ct, boostPriority);
        return (gdiProduced, "gdigrab_h264_qsv");
    }

    /// <summary>
    /// Hardware Intel UHD VPP QSV pipeline compatible with FFmpeg 7.x ddagrab dynamic pools:
    /// ddagrab (D3D11) -> hwupload (fixed QSV pool) -> vpp_qsv (NV12 BT.709 TV range) -> h264_qsv.
    /// Zero CPU libswscale scaling/color conversion, zero cuda/nvenc — strictly D3cold-safe on Intel UHD.
    /// </summary>
    public static string BuildH264DdaVppQsvArgs(
        int intelAdapterIndex,
        int ddaOutputIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan,
        bool? lowDelayBrc = null)
    {
        _ = NormalizeTransport(transport);
        var quality = Math.Clamp(qvbrQuality ?? ResolveQvbrQuality(bitrateKbps), 14, 30);
        var enableLowDelayBrc = lowDelayBrc ?? false;
        var lowDelayFlag = enableLowDelayBrc ? "-low_delay_brc 1 " : string.Empty;
        var outW = targetWidth > 0 ? targetWidth : monitorBounds.Width;
        var outH = targetHeight > 0 ? targetHeight : monitorBounds.Height;
        if (outW % 2 != 0) outW--;
        if (outH % 2 != 0) outH--;

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device qs " +
            $"-thread_queue_size 2 -f lavfi -i \"ddagrab=output_idx={ddaOutputIndex}:framerate={fps}:draw_mouse=1,hwdownload,format=bgra\" " +
            $"-vf \"hwupload=extra_hw_frames=4,vpp_qsv=w={outW}:h={outH}:format=nv12:out_range=tv:out_color_matrix=bt709\" " +
            $"-fps_mode passthrough " +
            $"-c:v h264_qsv -preset veryfast -profile:v high -bf 0 -g {gop} -forced_idr 1 -aud 1 " +
            $"-async_depth 1 -look_ahead 0 {lowDelayFlag}" +
            $"-global_quality {quality} -b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    /// <summary>
    /// True GPU Zero-Copy Intel UHD Optimus pipeline:
    /// ddagrab (D3D11) -> hwmap=mode=direct:derive_device=qsv -> vpp_qsv (NV12 BT.709 TV range) -> h264_qsv.
    /// Zero hwdownload, zero CPU libswscale, zero cuda/nvenc — strictly D3cold-safe on Intel UHD.
    /// </summary>
    public static string BuildH264DdaZeroCopyQsvArgs(
        int intelAdapterIndex,
        int ddaOutputIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan,
        bool? lowDelayBrc = null)
    {
        _ = NormalizeTransport(transport);
        var quality = Math.Clamp(qvbrQuality ?? ResolveQvbrQuality(bitrateKbps), 14, 30);
        var enableLowDelayBrc = lowDelayBrc ?? false;
        var lowDelayFlag = enableLowDelayBrc ? "-low_delay_brc 1 " : string.Empty;
        var outW = targetWidth > 0 ? targetWidth : monitorBounds.Width;
        var outH = targetHeight > 0 ? targetHeight : monitorBounds.Height;
        if (outW % 2 != 0) outW--;
        if (outH % 2 != 0) outH--;

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device qs " +
            $"-thread_queue_size 2 -f lavfi -i \"ddagrab=output_idx={ddaOutputIndex}:framerate={fps}:draw_mouse=1,hwmap=mode=direct:derive_device=qsv,format=qsv,vpp_qsv=w={outW}:h={outH}:format=nv12:out_range=tv:out_color_matrix=bt709\" " +
            $"-fps_mode passthrough " +
            $"-c:v h264_qsv -preset veryfast -profile:v high -bf 0 -g {gop} -forced_idr 1 -aud 1 " +
            $"-async_depth 1 -look_ahead 0 {lowDelayFlag}" +
            $"-global_quality {quality} -b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    public static string BuildH264DdaArgs(
        int intelAdapterIndex,
        int ddaOutputIndex,
        int targetWidth,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan)
    {
        return BuildH264DdaArgs(
            intelAdapterIndex,
            ddaOutputIndex,
            new Rectangle(0, 0, targetWidth, 1080),
            targetWidth,
            1080,
            fps,
            bitrateKbps,
            maxRateKbps,
            bufSizeKbps,
            gop,
            qvbrQuality,
            transport);
    }

    public static string BuildH264DdaArgs(
        int intelAdapterIndex,
        int ddaOutputIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan,
        bool? lowDelayBrc = null)
    {
        _ = NormalizeTransport(transport);
        const int extraHwFrames = 4;
        var quality = Math.Clamp(qvbrQuality ?? ResolveQvbrQuality(bitrateKbps), 14, 30);
        var enableLowDelayBrc = lowDelayBrc ?? false;
        var lowDelayFlag = enableLowDelayBrc ? "-low_delay_brc 1 " : string.Empty;
        // Convert full-range sRGB BGRA desktop capture cleanly to standard HD BT.709 Limited Range (tv / yuv420p).
        // Android MediaCodec + Impeller Vulkan SurfaceProducer handles BT.709 TV range (video_full_range_flag=0)
        // consistently without the washed-out / milky fog seen on Full Range (pc / yuvj420p) streams.
        var scaleFilter = (targetWidth == monitorBounds.Width && targetHeight == monitorBounds.Height)
            ? "scale=in_range=full:out_color_matrix=bt709:out_range=tv"
            : $"scale={targetWidth}:{targetHeight}:in_range=full:out_color_matrix=bt709:out_range=tv";

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device qs " +
            $"-thread_queue_size 2 -f lavfi -i \"ddagrab=output_idx={ddaOutputIndex}:framerate={fps}:draw_mouse=1,hwdownload,format=bgra\" " +
            $"-vf \"{scaleFilter},format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv,hwupload=extra_hw_frames={extraHwFrames}\" " +
            $"-fps_mode passthrough " +
            $"-c:v h264_qsv -preset veryfast -profile:v high -bf 0 -g {gop} -forced_idr 1 -aud 1 " +
            $"-async_depth 1 -look_ahead 0 {lowDelayFlag}" +
            $"-global_quality {quality} -b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    public static string BuildH264DdaNvencArgs(
        int ddaAdapterIndex,
        int ddaOutputIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        string transport = TransportLan)
    {
        var normTransport = NormalizeTransport(transport);
        var nvencPreset = normTransport == TransportUsb ? "p1" : "p2";
        var scaleFilter = (targetWidth == monitorBounds.Width && targetHeight == monitorBounds.Height)
            ? "scale=in_range=full:out_color_matrix=bt709:out_range=tv"
            : $"scale={targetWidth}:{targetHeight}:in_range=full:out_color_matrix=bt709:out_range=tv";

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{ddaAdapterIndex} -init_hw_device cuda=cu:0 -filter_hw_device d3d " +
            $"-thread_queue_size 2 -f lavfi -i \"ddagrab=output_idx={ddaOutputIndex}:framerate={fps}:draw_mouse=1,hwdownload,format=bgra\" " +
            $"-vf \"{scaleFilter},format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv,hwupload_cuda\" " +
            $"-fps_mode passthrough " +
            $"-c:v h264_nvenc -preset {nvencPreset} -tune ull -profile:v high -rc vbr -cq 19 -bf 0 -g {gop} -forced-idr 1 -zerolatency 1 " +
            $"-b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    public static string BuildH264GdiArgs(
        int intelAdapterIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan)
    {
        var targetHeight = (int)Math.Round(monitorBounds.Height * ((double)targetWidth / Math.Max(1, monitorBounds.Width)));
        targetHeight = Math.Clamp(targetHeight, 360, 2160);
        if (targetHeight % 2 != 0) targetHeight--;
        return BuildH264GdiArgs(
            intelAdapterIndex, monitorBounds, targetWidth, targetHeight, fps, bitrateKbps, maxRateKbps, bufSizeKbps, gop, qvbrQuality, transport);
    }

    public static string BuildH264GdiArgs(
        int intelAdapterIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop,
        int? qvbrQuality = null,
        string transport = TransportLan,
        bool? lowDelayBrc = null)
    {
        _ = NormalizeTransport(transport);
        const int extraHwFrames = 4;
        var quality = Math.Clamp(qvbrQuality ?? ResolveQvbrQuality(bitrateKbps), 14, 30);
        var enableLowDelayBrc = lowDelayBrc ?? false;
        var lowDelayFlag = enableLowDelayBrc ? "-low_delay_brc 1 " : string.Empty;
        // Use accurate libswscale full-range BGRA -> BT.709 Limited Range (tv / yuv420p) conversion
        // (avoids Intel UHD 630 vpp_qsv BT.601 color crush AND avoids Android MediaCodec/Impeller full-range fog).
        // Skip redundant luma resize when capturing at native 1:1 resolution.
        var scaleFilter = (targetWidth == monitorBounds.Width && targetHeight == monitorBounds.Height)
            ? "scale=in_range=full:out_color_matrix=bt709:out_range=tv"
            : $"scale={targetWidth}:{targetHeight}:in_range=full:out_color_matrix=bt709:out_range=tv";

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 " +
            $"-init_hw_device d3d11va=enc:{intelAdapterIndex} -init_hw_device qsv=qs@enc -filter_hw_device qs " +
            $"-thread_queue_size 2 -f gdigrab -framerate {fps} -draw_mouse 1 " +
            $"-offset_x {monitorBounds.Left} -offset_y {monitorBounds.Top} " +
            $"-video_size {monitorBounds.Width}x{monitorBounds.Height} -i desktop " +
            $"-fps_mode passthrough " +
            $"-vf \"{scaleFilter},format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv,hwupload=extra_hw_frames={extraHwFrames}\" " +
            $"-c:v h264_qsv -preset veryfast -profile:v high -bf 0 -g {gop} -forced_idr 1 -aud 1 " +
            $"-async_depth 1 -look_ahead 0 {lowDelayFlag}" +
            $"-global_quality {quality} -b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    public static string BuildH264X264FallbackArgs(
        Rectangle monitorBounds,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop)
    {
        var scaleFilter = (targetWidth == monitorBounds.Width && targetHeight == monitorBounds.Height)
            ? "scale=in_range=full:out_color_matrix=bt709:out_range=tv"
            : $"scale={targetWidth}:{targetHeight}:in_range=full:out_color_matrix=bt709:out_range=tv";

        return
            $"-hide_banner -loglevel info -nostats -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 " +
            $"-thread_queue_size 2 -f gdigrab -framerate {fps} -draw_mouse 1 " +
            $"-offset_x {monitorBounds.Left} -offset_y {monitorBounds.Top} " +
            $"-video_size {monitorBounds.Width}x{monitorBounds.Height} -i desktop " +
            $"-fps_mode passthrough " +
            $"-vf \"{scaleFilter},format=yuv420p,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv\" " +
            $"-c:v libx264 -preset ultrafast -tune zerolatency -profile:v main -bf 0 -g {gop} -forced_idr 1 -aud 1 " +
            $"-b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv " +
            $"-flush_packets 1 -f flv pipe:1";
    }

    private static async Task<bool> RunFfmpegH264PipeAsync(
        string args,
        LowLatencyH264FrameQueue frameQueue,
        StreamPerfTracker? perfTracker,
        CancellationToken ct,
        bool boostPriority = true)
    {
        var psi = new ProcessStartInfo
        {
            FileName = "ffmpeg",
            Arguments = args,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };

        using var proc = Process.Start(psi);
        if (proc is null)
        {
            AppendFfmpegRuntimeLog(
                $"=== {DateTime.Now:yyyy-MM-dd HH:mm:ss} [START_FAILED] ==={Environment.NewLine}" +
                $"CMD: ffmpeg {args}{Environment.NewLine}",
                resetIfOversized: true);
            return false;
        }

        int pid = 0;
        try { pid = proc.Id; } catch { }
        AcquireStreamingPriority(proc, boostPriority);

        AppendFfmpegRuntimeLog(
            $"=== {DateTime.Now:yyyy-MM-dd HH:mm:ss} [START] pid={pid} ==={Environment.NewLine}" +
            $"CMD: ffmpeg {args}{Environment.NewLine}",
            resetIfOversized: true);

        var stderrTask = Task.Run(async () =>
        {
            int loggedBytes = 0;
            bool truncated = false;
            try
            {
                while (await proc.StandardError.ReadLineAsync() is { } line)
                {
                    if (loggedBytes < MaxStderrBytesPerSession)
                    {
                        var entry = $"[pid={pid}] {line}{Environment.NewLine}";
                        loggedBytes += entry.Length;
                        AppendFfmpegRuntimeLog(entry);
                    }
                    else if (!truncated)
                    {
                        truncated = true;
                        AppendFfmpegRuntimeLog($"[pid={pid}] ...stderr log truncated at {MaxStderrBytesPerSession} bytes...{Environment.NewLine}");
                    }
                }
            }
            catch { }
        }, CancellationToken.None);

        using var reg = ct.Register(() =>
        {
            try
            {
                if (!proc.HasExited) proc.Kill(entireProcessTree: true);
            }
            catch { }
        });

        bool producedAny = false;
        long lastFrameTicks = Stopwatch.GetTimestamp();

        try
        {
            var stream = proc.StandardOutput.BaseStream;
            var flvReader = new FlvAvcAccessUnitReader(stream);
            if (!await flvReader.ReadHeaderAsync(ct))
            {
                return false;
            }

            while (!ct.IsCancellationRequested)
            {
                var frame = await flvReader.ReadNextAccessUnitAsync(ct);
                if (!frame.HasValue) break;

                producedAny = true;
                var nowTicks = Stopwatch.GetTimestamp();
                var frameIntervalMs = Stopwatch.GetElapsedTime(lastFrameTicks, nowTicks).TotalMilliseconds;
                lastFrameTicks = nowTicks;

                // Zero-hold emit: FLV tag carries exact frame length, so Frame N is sent immediately
                // without waiting +25-30ms for Frame N+1's AUD!
                var dropped = frameQueue.Enqueue(frame.Value.AnnexB, frame.Value.IsKeyFrame, nowTicks);
                perfTracker?.RecordProduced(frameIntervalMs, frame.Value.AnnexB.Length, dropped);
            }
        }
        catch
        {
            // Expected on cancellation or process exit.
        }
        finally
        {
            ReleaseStreamingPriority(boostPriority);
            try
            {
                if (!proc.HasExited) proc.Kill(entireProcessTree: true);
            }
            catch { }

            try { await Task.WhenAny(stderrTask, Task.Delay(300)); } catch { }

            string exitInfo = "running";
            try { if (proc.HasExited) exitInfo = proc.ExitCode.ToString(); } catch { }
            AppendFfmpegRuntimeLog(
                $"=== {DateTime.Now:yyyy-MM-dd HH:mm:ss} [EXIT] pid={pid} exitCode={exitInfo} producedAny={producedAny} ==={Environment.NewLine}");
        }

        return producedAny;
    }

    /// <summary>
    /// Fallback hardware MJPEG stream via Intel QuickSync (mjpeg_qsv) for non-H.264 clients.
    /// </summary>
    public static async Task<bool> RunIntelQsvStreamAsync(
        Rectangle monitorBounds,
        int maxWidth,
        int quality,
        int fps,
        int intelAdapterIndex,
        ChannelWriter<byte[]> frameWriter,
        CancellationToken ct)
    {
        var clampedWidth = Math.Clamp(maxWidth, 640, 1920);
        if (clampedWidth % 2 != 0) clampedWidth--;

        var targetW = Math.Min(monitorBounds.Width, clampedWidth);
        if (targetW % 2 != 0) targetW--;

        var clampedQuality = Math.Clamp(quality, 45, 92);
        var clampedFps = Math.Clamp(fps, 15, 60);

        var args =
            $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device qs " +
            $"-f gdigrab -framerate {clampedFps} -draw_mouse 1 " +
            $"-offset_x {monitorBounds.Left} -offset_y {monitorBounds.Top} " +
            $"-video_size {monitorBounds.Width}x{monitorBounds.Height} -i desktop " +
            $"-vf \"scale={targetW}:-2:in_range=full:out_color_matrix=bt709:out_range=full,format=nv12,hwupload=extra_hw_frames=4\" " +
            $"-c:v mjpeg_qsv -global_quality {clampedQuality} -flush_packets 1 -f mpjpeg pipe:1";

        var psi = new ProcessStartInfo
        {
            FileName = "ffmpeg",
            Arguments = args,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };

        using var proc = Process.Start(psi);
        if (proc is null) return false;

        _ = Task.Run(async () =>
        {
            try { await proc.StandardError.ReadToEndAsync(); } catch { }
        }, CancellationToken.None);

        using var reg = ct.Register(() =>
        {
            try
            {
                if (!proc.HasExited) proc.Kill(entireProcessTree: true);
            }
            catch { }
        });

        bool producedAnyFrame = false;
        try
        {
            var stream = proc.StandardOutput.BaseStream;
            while (!ct.IsCancellationRequested)
            {
                var contentLength = await ReadNextMpjpegFrameLengthAsync(stream, ct);
                if (contentLength <= 0 || contentLength > 4 * 1024 * 1024)
                {
                    break;
                }

                var frame = new byte[contentLength];
                var ok = await ReadExactAsync(stream, frame, ct);
                if (!ok) break;

                producedAnyFrame = true;
                frameWriter.TryWrite(frame);
            }
        }
        catch
        {
            // Expected on cancellation or process exit.
        }
        finally
        {
            ReleaseStreamingPriority();
            try
            {
                if (!proc.HasExited) proc.Kill(entireProcessTree: true);
            }
            catch { }
        }

        return producedAnyFrame;
    }

    public static async Task<int> ReadNextMpjpegFrameLengthAsync(Stream stream, CancellationToken ct)
    {
        int contentLength = -1;
        var lineBuf = new List<byte>(64);
        var oneByte = new byte[1];

        while (!ct.IsCancellationRequested)
        {
            lineBuf.Clear();
            while (true)
            {
                var n = await stream.ReadAsync(oneByte, ct);
                if (n == 0) return -1;
                if (oneByte[0] == (byte)'\n') break;
                if (oneByte[0] != (byte)'\r')
                {
                    lineBuf.Add(oneByte[0]);
                    if (lineBuf.Count > 512) return -1;
                }
            }

            if (lineBuf.Count == 0)
            {
                if (contentLength > 0) return contentLength;
                continue;
            }

            var line = Encoding.ASCII.GetString(lineBuf.ToArray());
            if (line.StartsWith("Content-length:", StringComparison.OrdinalIgnoreCase))
            {
                var numPart = line["Content-length:".Length..].Trim();
                int.TryParse(numPart, out contentLength);
            }
        }

        return -1;
    }

    private static async Task<bool> ReadExactAsync(Stream stream, byte[] buffer, CancellationToken ct)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            var n = await stream.ReadAsync(buffer.AsMemory(offset, buffer.Length - offset), ct);
            if (n == 0) return false;
            offset += n;
        }
        return true;
    }

    /// <summary>
    /// Splits a continuous H.264 Annex-B byte stream (with -aud 1 enabled) into complete per-frame Access Units
    /// bounded by AUD NAL units (00 00 00 01 09). Tracks scan offset so large IDRs split across 64KB chunks
    /// are scanned in linear O(N) time.
    /// </summary>
    public sealed class AnnexBAccessUnitSplitter
    {
        private readonly MemoryStream _buffer = new(128 * 1024);
        private int _currentAuStart = -1;
        private int _scanPos;

        public IReadOnlyList<byte[]> Feed(ReadOnlySpan<byte> chunk)
        {
            if (chunk.IsEmpty) return Array.Empty<byte[]>();

            var results = new List<byte[]>();
            _buffer.Write(chunk);

            var data = _buffer.GetBuffer();
            int len = (int)_buffer.Length;
            int searchFrom = Math.Max(0, _scanPos);
            int lastEmitEnd = 0;

            while (searchFrom <= len - 5)
            {
                int audIdx = FindAudStart(data, searchFrom, len);
                if (audIdx < 0) break;

                if (_currentAuStart >= 0 && audIdx > _currentAuStart)
                {
                    var au = new byte[audIdx - _currentAuStart];
                    Buffer.BlockCopy(data, _currentAuStart, au, 0, au.Length);
                    results.Add(au);
                    lastEmitEnd = audIdx;
                }

                _currentAuStart = audIdx;
                searchFrom = audIdx + 5;
            }

            if (lastEmitEnd > 0)
            {
                int remaining = len - lastEmitEnd;
                if (remaining > 0)
                {
                    Buffer.BlockCopy(data, lastEmitEnd, data, 0, remaining);
                }
                _buffer.SetLength(remaining);
                _currentAuStart = 0;
                // Next AUD cannot overlap the 5-byte AUD header at index 0; resume near tail of remaining data.
                _scanPos = Math.Max(5, remaining - 4);
            }
            else if (len > 4 * 1024 * 1024)
            {
                // Safety guard against malformed stream without AUD
                _buffer.SetLength(0);
                _currentAuStart = -1;
                _scanPos = 0;
            }
            else
            {
                // Keep 4 trailing bytes in case a 5-byte AUD start code straddles the next chunk boundary.
                _scanPos = Math.Max(_currentAuStart >= 0 ? _currentAuStart + 5 : 0, len - 4);
            }

            return results;
        }

        private static int FindAudStart(byte[] data, int start, int length)
        {
            int limit = length - 5;
            for (int i = start; i <= limit; i++)
            {
                if (data[i] == 0x00 &&
                    data[i + 1] == 0x00 &&
                    data[i + 2] == 0x00 &&
                    data[i + 3] == 0x01 &&
                    (data[i + 4] & 0x1F) == 0x09)
                {
                    return i;
                }
            }
            return -1;
        }

        public static bool ContainsSpsOrIdr(ReadOnlySpan<byte> bytes)
        {
            int limit = bytes.Length - 4;
            int i = 0;
            while (i <= limit)
            {
                if (bytes[i] == 0 && bytes[i + 1] == 0)
                {
                    int nalOffset = -1;
                    if (bytes[i + 2] == 1)
                    {
                        nalOffset = i + 3;
                    }
                    else if (i + 4 < bytes.Length && bytes[i + 2] == 0 && bytes[i + 3] == 1)
                    {
                        nalOffset = i + 4;
                    }

                    if (nalOffset >= 0 && nalOffset < bytes.Length)
                    {
                        int nalType = bytes[nalOffset] & 0x1F;
                        if (nalType == 7 || nalType == 5)
                        {
                            return true;
                        }
                        i = nalOffset;
                        continue;
                    }
                }
                i++;
            }
            return false;
        }
    }

    /// <summary>
    /// Zero-hold FLV AVC (H.264) reader that consumes length-framed FLV video tags from FFmpeg stdout
    /// and converts each AVCC Access Unit to Annex-B immediately (0 ms inter-frame hold, saving ~25-30 ms
    /// compared to raw Annex-B AUD splitting which must wait for the next frame's AUD).
    /// </summary>
    public sealed class FlvAvcAccessUnitReader
    {
        private static readonly byte[] AnnexBStartCode = { 0x00, 0x00, 0x00, 0x01 };
        private readonly Stream _stream;
        private readonly byte[] _tagHeader = new byte[11];
        private readonly byte[] _prevTagSize = new byte[4];
        private byte[] _payloadBuf = new byte[128 * 1024];
        private byte[]? _cachedSpsPpsAnnexB;
        private int _nalLengthSize = 4;

        public FlvAvcAccessUnitReader(Stream stream)
        {
            _stream = stream;
        }

        public async Task<bool> ReadHeaderAsync(CancellationToken ct)
        {
            var header = new byte[9];
            if (!await ReadExactAsync(_stream, header, 9, ct)) return false;
            if (header[0] != (byte)'F' || header[1] != (byte)'L' || header[2] != (byte)'V') return false;

            int dataOffset = (header[5] << 24) | (header[6] << 16) | (header[7] << 8) | header[8];
            if (dataOffset > 9)
            {
                var skip = new byte[dataOffset - 9];
                if (!await ReadExactAsync(_stream, skip, skip.Length, ct)) return false;
            }

            return await ReadExactAsync(_stream, _prevTagSize, 4, ct);
        }

        public async Task<(byte[] AnnexB, bool IsKeyFrame)?> ReadNextAccessUnitAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                if (!await ReadExactAsync(_stream, _tagHeader, 11, ct)) return null;

                int tagType = _tagHeader[0] & 0x1F;
                int dataSize = (_tagHeader[1] << 16) | (_tagHeader[2] << 8) | _tagHeader[3];
                if (dataSize < 0 || dataSize > 16 * 1024 * 1024) return null;

                if (_payloadBuf.Length < dataSize)
                {
                    _payloadBuf = new byte[Math.Max(dataSize, _payloadBuf.Length * 2)];
                }

                if (dataSize > 0 && !await ReadExactAsync(_stream, _payloadBuf, dataSize, ct))
                {
                    return null;
                }

                if (!await ReadExactAsync(_stream, _prevTagSize, 4, ct)) return null;

                if (tagType != 9 || dataSize < 5) continue;
                int frameType = (_payloadBuf[0] >> 4) & 0x0F;
                int codecId = _payloadBuf[0] & 0x0F;
                if (codecId != 7) continue;

                int avcPacketType = _payloadBuf[1];
                if (avcPacketType == 0)
                {
                    ParseAvcDecoderConfig(_payloadBuf.AsSpan(5, dataSize - 5));
                    continue;
                }

                if (avcPacketType != 1) continue;

                bool isKeyFrame = frameType == 1;
                var annexB = ConvertAvccNalusToAnnexB(_payloadBuf.AsSpan(5, dataSize - 5), isKeyFrame);
                if (annexB.Length > 0)
                {
                    return (annexB, isKeyFrame);
                }
            }

            return null;
        }

        private void ParseAvcDecoderConfig(ReadOnlySpan<byte> cfg)
        {
            if (cfg.Length < 7) return;
            _nalLengthSize = (cfg[4] & 0x03) + 1;
            int pos = 5;

            using var ms = new MemoryStream(128);
            int numSps = cfg[pos++] & 0x1F;
            for (int i = 0; i < numSps && pos + 2 <= cfg.Length; i++)
            {
                int spsLen = (cfg[pos] << 8) | cfg[pos + 1];
                pos += 2;
                if (spsLen <= 0 || pos + spsLen > cfg.Length) break;
                ms.Write(AnnexBStartCode);
                ms.Write(cfg.Slice(pos, spsLen));
                pos += spsLen;
            }

            if (pos < cfg.Length)
            {
                int numPps = cfg[pos++];
                for (int i = 0; i < numPps && pos + 2 <= cfg.Length; i++)
                {
                    int ppsLen = (cfg[pos] << 8) | cfg[pos + 1];
                    pos += 2;
                    if (ppsLen <= 0 || pos + ppsLen > cfg.Length) break;
                    ms.Write(AnnexBStartCode);
                    ms.Write(cfg.Slice(pos, ppsLen));
                    pos += ppsLen;
                }
            }

            if (ms.Length > 0)
            {
                _cachedSpsPpsAnnexB = ms.ToArray();
            }
        }

        private byte[] ConvertAvccNalusToAnnexB(ReadOnlySpan<byte> avcc, bool isKeyFrame)
        {
            int lenSize = _nalLengthSize;
            if (lenSize is < 1 or > 4) lenSize = 4;

            bool hasInlineSps = false;
            if (isKeyFrame)
            {
                int scan = 0;
                while (scan + lenSize <= avcc.Length)
                {
                    int nLen = ReadBigEndianInt(avcc, scan, lenSize);
                    scan += lenSize;
                    if (nLen <= 0 || scan + nLen > avcc.Length) break;
                    if ((avcc[scan] & 0x1F) == 7)
                    {
                        hasInlineSps = true;
                        break;
                    }
                    scan += nLen;
                }
            }

            int estimatedCapacity = avcc.Length + (isKeyFrame && !hasInlineSps && _cachedSpsPpsAnnexB is not null ? _cachedSpsPpsAnnexB.Length : 0) + 32;
            using var ms = new MemoryStream(estimatedCapacity);

            if (isKeyFrame && !hasInlineSps && _cachedSpsPpsAnnexB is not null)
            {
                ms.Write(_cachedSpsPpsAnnexB);
            }

            int pos = 0;
            while (pos + lenSize <= avcc.Length)
            {
                int nalLen = ReadBigEndianInt(avcc, pos, lenSize);
                pos += lenSize;
                if (nalLen <= 0 || pos + nalLen > avcc.Length) break;
                ms.Write(AnnexBStartCode);
                ms.Write(avcc.Slice(pos, nalLen));
                pos += nalLen;
            }

            return ms.ToArray();
        }

        private static int ReadBigEndianInt(ReadOnlySpan<byte> buf, int offset, int size)
        {
            int val = 0;
            for (int i = 0; i < size; i++)
            {
                val = (val << 8) | buf[offset + i];
            }
            return val;
        }

        private static async Task<bool> ReadExactAsync(Stream stream, byte[] buffer, int count, CancellationToken ct)
        {
            int offset = 0;
            while (offset < count)
            {
                var n = await stream.ReadAsync(buffer.AsMemory(offset, count - offset), ct);
                if (n == 0) return false;
                offset += n;
            }
            return true;
        }
    }

    public readonly record struct H264FramePacket(byte[] Data, bool IsKeyFrame, long EnqueuedTicks);

    /// <summary>
    /// GOP-aware bounded frame queue for H.264 Access Units (v0.21.0+ anti-datamosh, v0.23.0 anti-drop-storm).
    /// NEVER uses blind capacity-1 DropOldest overwrites: on any genuine overflow or staleness,
    /// always sets `_droppingUntilKeyFrame = true` and NEVER overwrites an unread IDR keyframe
    /// with a P-frame so Android MediaCodec never receives orphan P-frames mid-GOP.
    /// LAN uses a 12-frame cushion with FPS-proportional max age (~380ms @ 30fps, ~220ms @ 60fps)
    /// so normal 2.4 GHz Wi-Fi micro-bursts absorb cleanly without triggering 30-75 frame drop storms,
    /// while USB keeps a crisp 5-frame ultra-low-latency cushion.
    /// </summary>
    public sealed class LowLatencyH264FrameQueue : IDisposable
    {
        public const int DefaultTransportMaxBufferedFrames = 12;
        public const int UsbTransportMaxBufferedFrames = 5;
        private const int IdRFlushFrameThreshold = 3;
        private const double IdRFlushAgeMs = 60.0;

        private readonly object _gate = new();
        private readonly Queue<H264FramePacket> _queue = new(16);
        private readonly SemaphoreSlim _signal = new(0);
        private readonly int _maxBufferedFrames;
        private readonly double _maxFrameAgeMs;
        private bool _droppingUntilKeyFrame;
        private bool _completed;

        /// <summary>
        /// Always false in v0.21.0+: blind capacity-1 drop-oldest channel caused H.264 datamosh
        /// by overwriting unread IDR/P-frames without GOP resync.
        /// </summary>
        public bool UsesLatestFrameChannel => false;
        public int Capacity => _maxBufferedFrames;
        public double MaxFrameAgeMs => _maxFrameAgeMs;
        public bool IsDroppingUntilKeyFrame
        {
            get { lock (_gate) return _droppingUntilKeyFrame; }
        }

        public LowLatencyH264FrameQueue(
            int maxBufferedFrames = 6,
            double maxFrameAgeMs = 250.0,
            bool useDropOldestChannel = false)
        {
            _ = useDropOldestChannel; // Retained for backward-compatible signature; GOP-aware bounded queue is always enforced.
            _maxBufferedFrames = Math.Max(1, maxBufferedFrames);
            _maxFrameAgeMs = Math.Max(30.0, maxFrameAgeMs);
        }

        public static int ResolveMaxBufferedFrames(string? transport) =>
            NormalizeTransport(transport) == TransportUsb
                ? UsbTransportMaxBufferedFrames
                : DefaultTransportMaxBufferedFrames;

        public static double ResolveMaxFrameAgeMs(string? transport, int fps = 60)
        {
            var norm = NormalizeTransport(transport);
            var clampedFps = Math.Clamp(fps, 15, 60);
            if (norm == TransportUsb)
            {
                return clampedFps <= 35 ? 150.0 : 120.0;
            }
            return clampedFps <= 35 ? 380.0 : 220.0;
        }

        public static double ResolveSendStalenessDropMs(string? transport, int fps = 60)
        {
            var norm = NormalizeTransport(transport);
            var clampedFps = Math.Clamp(fps, 15, 60);
            if (norm == TransportUsb)
            {
                return clampedFps <= 35 ? 120.0 : 90.0;
            }
            return clampedFps <= 35 ? 350.0 : 200.0;
        }

        public static LowLatencyH264FrameQueue CreateForTransport(string? transport, int fps = 60)
        {
            return new LowLatencyH264FrameQueue(
                maxBufferedFrames: ResolveMaxBufferedFrames(transport),
                maxFrameAgeMs: ResolveMaxFrameAgeMs(transport, fps),
                useDropOldestChannel: false);
        }

        public int Enqueue(byte[] data, bool isKeyFrame, long nowTicks)
        {
            int dropped = 0;
            bool shouldSignal = false;

            lock (_gate)
            {
                if (_completed) return 0;

                if (isKeyFrame)
                {
                    // On incoming IDR, flush queued frames when recovering or when backlog is stale/deep.
                    // Keeping 1-2 fresh (<60ms) P-frames prevents unnecessary micro-stutter at GOP boundaries.
                    bool staleHead = _queue.Count > 0 &&
                        Stopwatch.GetElapsedTime(_queue.Peek().EnqueuedTicks, nowTicks).TotalMilliseconds > IdRFlushAgeMs;
                    if (_droppingUntilKeyFrame || _queue.Count >= IdRFlushFrameThreshold || staleHead || _queue.Count >= _maxBufferedFrames)
                    {
                        dropped += _queue.Count;
                        _queue.Clear();
                    }

                    _droppingUntilKeyFrame = false;
                    _queue.Enqueue(new H264FramePacket(data, true, nowTicks));
                    shouldSignal = true;
                }
                else
                {
                    if (_droppingUntilKeyFrame)
                    {
                        return 1;
                    }

                    bool staleHead = _queue.Count > 0 &&
                        Stopwatch.GetElapsedTime(_queue.Peek().EnqueuedTicks, nowTicks).TotalMilliseconds > _maxFrameAgeMs;

                    if (_queue.Count >= _maxBufferedFrames || staleHead)
                    {
                        // Consumer/network fell behind: ALWAYS gate until the next IDR keyframe so
                        // no orphan P-frame is ever decoded. Never overwrite a fresh unread IDR with a P-frame!
                        if (_queue.Count == 1 && _queue.Peek().IsKeyFrame && !staleHead)
                        {
                            _droppingUntilKeyFrame = true;
                            return 1;
                        }

                        dropped += _queue.Count + 1;
                        _queue.Clear();
                        _droppingUntilKeyFrame = true;
                        return dropped;
                    }

                    _queue.Enqueue(new H264FramePacket(data, false, nowTicks));
                    shouldSignal = true;
                }
            }

            if (shouldSignal)
            {
                try { _signal.Release(); } catch (ObjectDisposedException) { }
            }

            return dropped;
        }

        public int DropToNextKeyFrame()
        {
            lock (_gate)
            {
                int dropped = _queue.Count;
                _queue.Clear();
                _droppingUntilKeyFrame = true;
                return dropped;
            }
        }

        /// <summary>
        /// Clears any buffered frames from a prior display/encoder instance and resets GOP gating
        /// so the replacement encoder's initial SPS/PPS+IDR keyframe flows out immediately.
        /// </summary>
        public int ResetForStreamTransition()
        {
            lock (_gate)
            {
                _droppingUntilKeyFrame = false;
                int dropped = _queue.Count;
                _queue.Clear();
                return dropped;
            }
        }

        public async ValueTask<H264FramePacket?> DequeueAsync(CancellationToken ct)
        {
            while (true)
            {
                lock (_gate)
                {
                    if (_queue.Count > 0)
                    {
                        return _queue.Dequeue();
                    }
                    if (_completed)
                    {
                        return null;
                    }
                }

                try
                {
                    await _signal.WaitAsync(ct);
                }
                catch (OperationCanceledException)
                {
                    return null;
                }
                catch (ObjectDisposedException)
                {
                    return null;
                }
            }
        }

        public void Complete()
        {
            lock (_gate)
            {
                if (_completed) return;
                _completed = true;
            }
            try { _signal.Release(); } catch (ObjectDisposedException) { }
        }

        public void Dispose()
        {
            Complete();
            _signal.Dispose();
        }
    }

    public sealed record StreamPerfSnapshot(
        string Engine,
        double AvgCaptureIntervalMs,
        double AvgQueueWaitMs,
        double AvgSendMs,
        double AvgFrameKb,
        int SentFrames,
        int DroppedFrames,
        string VideoTransport = UdpVideoTransport.TransportWsTcp,
        int? UdpPort = null,
        string? TransportReason = null);

    public sealed class StreamPerfTracker
    {
        private readonly object _gate = new();
        private string _engine = "unknown";
        private string _videoTransport = UdpVideoTransport.TransportWsTcp;
        private int? _udpPort;
        private string? _transportReason;
        private double _sumCaptureMs;
        private int _producedCount;
        private double _sumQueueMs;
        private double _sumSendMs;
        private long _sumBytes;
        private int _sentCount;
        private int _droppedCount;
        private long _windowStartTicks = Stopwatch.GetTimestamp();

        public void SetEngine(string engine)
        {
            lock (_gate) _engine = engine;
        }

        public void SetVideoTransport(string videoTransport, int? udpPort = null, string? reason = null)
        {
            lock (_gate)
            {
                _videoTransport = string.IsNullOrWhiteSpace(videoTransport)
                    ? UdpVideoTransport.TransportWsTcp
                    : videoTransport;
                _udpPort = udpPort;
                _transportReason = reason;
            }
        }

        public void RecordProduced(double intervalMs, int bytes, int dropped)
        {
            lock (_gate)
            {
                if (intervalMs > 0.1 && intervalMs < 2000)
                {
                    _sumCaptureMs += intervalMs;
                    _producedCount++;
                }
                _sumBytes += bytes;
                _droppedCount += dropped;
            }
        }

        public void RecordSent(double queueWaitMs, double sendMs, int extraDropped = 0)
        {
            lock (_gate)
            {
                _sumQueueMs += queueWaitMs;
                _sumSendMs += sendMs;
                _sentCount++;
                _droppedCount += extraDropped;
            }
        }

        public StreamPerfSnapshot? TryFlushWindow(double intervalSeconds = 2.5)
        {
            lock (_gate)
            {
                var now = Stopwatch.GetTimestamp();
                var elapsed = Stopwatch.GetElapsedTime(_windowStartTicks, now).TotalSeconds;
                if (elapsed < intervalSeconds || (_sentCount == 0 && _producedCount == 0))
                {
                    return null;
                }

                var snap = new StreamPerfSnapshot(
                    Engine: _engine,
                    AvgCaptureIntervalMs: _producedCount > 0 ? Math.Round(_sumCaptureMs / _producedCount, 1) : 0,
                    AvgQueueWaitMs: _sentCount > 0 ? Math.Round(_sumQueueMs / _sentCount, 1) : 0,
                    AvgSendMs: _sentCount > 0 ? Math.Round(_sumSendMs / _sentCount, 1) : 0,
                    AvgFrameKb: _producedCount > 0 ? Math.Round((_sumBytes / (double)_producedCount) / 1024.0, 1) : 0,
                    SentFrames: _sentCount,
                    DroppedFrames: _droppedCount,
                    VideoTransport: _videoTransport,
                    UdpPort: _udpPort,
                    TransportReason: _transportReason);

                _sumCaptureMs = 0;
                _producedCount = 0;
                _sumQueueMs = 0;
                _sumSendMs = 0;
                _sumBytes = 0;
                _sentCount = 0;
                _droppedCount = 0;
                _windowStartTicks = now;
                return snap;
            }
        }

        public static void AppendPerfLog(StreamPerfSnapshot snap)
        {
            try
            {
                var dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "CoreDeck",
                    "logs");
                Directory.CreateDirectory(dir);
                var logPath = Path.Combine(dir, "stream_perf.log");
                if (File.Exists(logPath) && new FileInfo(logPath).Length > 512 * 1024)
                {
                    File.WriteAllText(logPath, string.Empty);
                }
                var transportTag = UdpVideoTransport.FormatTransportLogEntry(
                    snap.VideoTransport, snap.UdpPort, snap.TransportReason);
                var line =
                    $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} [{snap.Engine}] {transportTag} " +
                    $"cap={snap.AvgCaptureIntervalMs:F1}ms queue={snap.AvgQueueWaitMs:F1}ms " +
                    $"send={snap.AvgSendMs:F1}ms frame={snap.AvgFrameKb:F1}KB sent={snap.SentFrames} drop={snap.DroppedFrames}{Environment.NewLine}";
                File.AppendAllText(logPath, line);
            }
            catch
            {
                // Logging must never disrupt streaming.
            }
        }

        public static void AppendTransportEventLog(string videoTransport, int? udpPort = null, string? reason = null)
        {
            var transportTag = UdpVideoTransport.FormatTransportLogEntry(videoTransport, udpPort, reason);
            var line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} [TRANSPORT] {transportTag}{Environment.NewLine}";
            try
            {
                var dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "CoreDeck",
                    "logs");
                Directory.CreateDirectory(dir);
                var perfPath = Path.Combine(dir, "stream_perf.log");
                if (File.Exists(perfPath) && new FileInfo(perfPath).Length > 512 * 1024)
                {
                    File.WriteAllText(perfPath, string.Empty);
                }
                File.AppendAllText(perfPath, line);
            }
            catch { }

            AppendFfmpegRuntimeLog(line);
        }
    }

    [DllImport("dxgi.dll")]
    private static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr ppFactory);

    [ComImport]
    [Guid("770aae78-f26f-4dba-a829-253c83d1b387")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIFactory1
    {
        int SetPrivateData(ref Guid Name, uint DataSize, IntPtr pData);
        int SetPrivateDataInterface(ref Guid Name, IntPtr pUnknown);
        int GetPrivateData(ref Guid Name, ref uint pDataSize, IntPtr pData);
        int GetParent(ref Guid riid, out IntPtr ppParent);
        int EnumAdapters(uint Adapter, out IntPtr ppAdapter);
        int MakeWindowAssociation(IntPtr WindowHandle, uint Flags);
        int GetWindowAssociation(out IntPtr pWindowHandle);
        int CreateSwapChain(IntPtr pDevice, IntPtr pDesc, out IntPtr ppSwapChain);
        int CreateSoftwareAdapter(IntPtr Module, out IntPtr ppAdapter);
        [PreserveSig]
        int EnumAdapters1(uint Adapter, [MarshalAs(UnmanagedType.Interface)] out IDXGIAdapter1? ppAdapter);
        [return: MarshalAs(UnmanagedType.Bool)]
        bool IsCurrent();
    }

    [ComImport]
    [Guid("29038f61-3839-4626-91fd-086879011a05")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIAdapter1
    {
        int SetPrivateData(ref Guid Name, uint DataSize, IntPtr pData);
        int SetPrivateDataInterface(ref Guid Name, IntPtr pUnknown);
        int GetPrivateData(ref Guid Name, ref uint pDataSize, IntPtr pData);
        int GetParent(ref Guid riid, out IntPtr ppParent);
        [PreserveSig]
        int EnumOutputs(uint Output, [MarshalAs(UnmanagedType.Interface)] out IDXGIOutput? ppOutput);
        int GetDesc(IntPtr pDesc);
        int CheckInterfaceSupport(ref Guid InterfaceName, out long pUMDVersion);
        [PreserveSig]
        int GetDesc1(out DXGI_ADAPTER_DESC1 pDesc);
    }

    [ComImport]
    [Guid("ae02eedb-c735-4690-8d52-5a8dc20213aa")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIOutput
    {
        int SetPrivateData(ref Guid Name, uint DataSize, IntPtr pData);
        int SetPrivateDataInterface(ref Guid Name, IntPtr pUnknown);
        int GetPrivateData(ref Guid Name, ref uint pDataSize, IntPtr pData);
        int GetParent(ref Guid riid, out IntPtr ppParent);
        [PreserveSig]
        int GetDesc(out DXGI_OUTPUT_DESC pDesc);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DXGI_ADAPTER_DESC1
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Description;
        public uint VendorId;
        public uint DeviceId;
        public uint SubSysId;
        public uint Revision;
        public nuint DedicatedVideoMemory;
        public nuint DedicatedSystemMemory;
        public nuint SharedSystemMemory;
        public long AdapterLuid;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DXGI_OUTPUT_DESC
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
        public int AttachedToDesktop;
        public int Rotation;
        public IntPtr Monitor;
    }
}
