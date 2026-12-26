using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Hardware-accelerated display capture & encoder pinned strictly to Intel UHD Graphics (VendorId 0x8086)
/// so the NVIDIA GTX 1650 Ti stays asleep in D3cold.
/// Supports:
///   1. Low-latency H.264 Annex-B (BT.709 Full Range, zero B-frames, AUD-delimited Access Units)
///      via ddagrab (when Intel UHD owns the DXGI output) with automatic fallback to gdigrab -> h264_qsv.
///   2. Fallback Intel QSV MJPEG (mjpeg_qsv) for clients without MediaCodec H.264.
/// </summary>
public static class IntelQsvStreamRunner
{
    private const uint IntelVendorId = 0x8086;

    public sealed record IntelDxgiDiscovery(int? IntelAdapterIndex, int? IntelDdaOutputIndex);

    /// <summary>
    /// Locates the Intel UHD DXGI adapter (VendorId 0x8086) and checks if the target monitor bounds
    /// are directly attached as a DXGI output on that Intel adapter (allowing zero-dGPU-wake ddagrab).
    /// </summary>
    public static IntelDxgiDiscovery DiscoverIntelAdapter(Rectangle targetBounds)
    {
        IntPtr factoryPtr = IntPtr.Zero;
        int? intelAdapterIdx = null;
        int? intelOutputIdx = null;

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
                        if (desc.VendorId != IntelVendorId) continue;

                        intelAdapterIdx ??= (int)i;

                        // Check if this Intel adapter directly owns an output matching targetBounds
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
                                    intelAdapterIdx = (int)i;
                                    intelOutputIdx = (int)j;
                                    break;
                                }
                            }
                            finally
                            {
                                Marshal.ReleaseComObject(output);
                            }
                        }

                        if (intelOutputIdx.HasValue) break;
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

        return new IntelDxgiDiscovery(intelAdapterIdx, intelOutputIdx);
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
    /// Streams low-latency H.264 Annex-B Access Units encoded on Intel UHD QuickSync (h264_qsv)
    /// with accurate BT.709 Full Range color (color_range=pc, bt709 primaries/transfer/matrix).
    /// Tries Intel ddagrab first when available, then falls back cleanly to gdigrab -> h264_qsv.
    /// </summary>
    public static async Task<(bool ProducedFrames, string EngineUsed)> RunIntelQsvH264StreamAsync(
        Rectangle monitorBounds,
        int maxWidth,
        int fps,
        int bitrateKbps,
        IntelDxgiDiscovery intel,
        ChannelWriter<byte[]> frameWriter,
        CancellationToken ct)
    {
        if (!intel.IntelAdapterIndex.HasValue)
        {
            return (false, "none");
        }

        var clampedWidth = Math.Clamp(maxWidth, 640, 1920);
        if (clampedWidth % 2 != 0) clampedWidth--;

        var targetW = Math.Min(monitorBounds.Width, clampedWidth);
        if (targetW % 2 != 0) targetW--;

        var clampedFps = Math.Clamp(fps, 15, 60);
        var clampedBitrate = Math.Clamp(bitrateKbps, 1500, 16000);
        var maxRate = (int)(clampedBitrate * 1.35);
        var bufSize = Math.Max(1000, clampedBitrate / 2);
        var gop = Math.Clamp(clampedFps, 20, 60);

        // 1. Try DXGI Desktop Duplication (ddagrab) ONLY when the output is on the Intel adapter (never wakes dGPU)
        if (intel.IntelDdaOutputIndex.HasValue)
        {
            var ddaArgs = BuildH264DdaArgs(
                intel.IntelAdapterIndex.Value,
                intel.IntelDdaOutputIndex.Value,
                targetW,
                clampedFps,
                clampedBitrate,
                maxRate,
                bufSize,
                gop);

            var produced = await RunFfmpegH264PipeAsync(ddaArgs, frameWriter, ct);
            if (produced || ct.IsCancellationRequested)
            {
                return (produced, "ddagrab_h264_qsv");
            }
        }

        // 2. Reliable Intel UHD gdigrab -> h264_qsv (BT.709 Full Range, zero dGPU wake, works on MttVDD & Optimus)
        var gdiArgs = BuildH264GdiArgs(
            intel.IntelAdapterIndex.Value,
            monitorBounds,
            targetW,
            clampedFps,
            clampedBitrate,
            maxRate,
            bufSize,
            gop);

        var gdiProduced = await RunFfmpegH264PipeAsync(gdiArgs, frameWriter, ct);
        return (gdiProduced, "gdigrab_h264_qsv");
    }

    public static string BuildH264DdaArgs(
        int intelAdapterIndex,
        int ddaOutputIndex,
        int targetWidth,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop)
    {
        return
            $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device d3d " +
            $"-filter_complex \"ddagrab=output_idx={ddaOutputIndex}:framerate={fps}:draw_mouse=1," +
            $"hwdownload,format=bgra," +
            $"scale={targetWidth}:-2:out_color_matrix=bt709:out_range=full," +
            $"format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=full," +
            $"hwupload=extra_hw_frames=8:derive_device=qsv\" " +
            $"-c:v h264_qsv -preset veryfast -profile:v main -bf 0 -g {gop} -aud 1 " +
            $"-async_depth 1 -look_ahead 0 -low_delay_brc 1 " +
            $"-b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range pc " +
            $"-flush_packets 1 -f h264 pipe:1";
    }

    public static string BuildH264GdiArgs(
        int intelAdapterIndex,
        Rectangle monitorBounds,
        int targetWidth,
        int fps,
        int bitrateKbps,
        int maxRateKbps,
        int bufSizeKbps,
        int gop)
    {
        return
            $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 " +
            $"-init_hw_device d3d11va=enc:{intelAdapterIndex} -init_hw_device qsv=qs@enc -filter_hw_device qs " +
            $"-f gdigrab -framerate {fps} -draw_mouse 1 " +
            $"-offset_x {monitorBounds.Left} -offset_y {monitorBounds.Top} " +
            $"-video_size {monitorBounds.Width}x{monitorBounds.Height} -i desktop " +
            $"-vf \"scale={targetWidth}:-2:out_color_matrix=bt709:out_range=full," +
            $"format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=full," +
            $"hwupload=extra_hw_frames=8\" " +
            $"-c:v h264_qsv -preset veryfast -profile:v main -bf 0 -g {gop} -aud 1 " +
            $"-async_depth 1 -look_ahead 0 -low_delay_brc 1 " +
            $"-b:v {bitrateKbps}k -maxrate {maxRateKbps}k -bufsize {bufSizeKbps}k " +
            $"-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range pc " +
            $"-flush_packets 1 -f h264 pipe:1";
    }

    private static async Task<bool> RunFfmpegH264PipeAsync(
        string args,
        ChannelWriter<byte[]> frameWriter,
        CancellationToken ct)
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

        bool producedAny = false;
        var splitter = new AnnexBAccessUnitSplitter();
        var readBuf = new byte[64 * 1024];

        try
        {
            var stream = proc.StandardOutput.BaseStream;
            while (!ct.IsCancellationRequested)
            {
                var n = await stream.ReadAsync(readBuf, ct);
                if (n == 0) break;

                foreach (var au in splitter.Feed(readBuf.AsSpan(0, n)))
                {
                    producedAny = true;
                    await frameWriter.WriteAsync(au, ct);
                }
            }
        }
        catch
        {
            // Expected on cancellation or process exit.
        }
        finally
        {
            try
            {
                if (!proc.HasExited) proc.Kill(entireProcessTree: true);
            }
            catch { }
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
            $"-vf \"scale={targetW}:-2:out_color_matrix=bt709:out_range=full,format=nv12,hwupload=extra_hw_frames=8\" " +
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
    /// bounded by AUD NAL units (00 00 00 01 09).
    /// </summary>
    public sealed class AnnexBAccessUnitSplitter
    {
        private readonly MemoryStream _buffer = new(128 * 1024);

        public IReadOnlyList<byte[]> Feed(ReadOnlySpan<byte> chunk)
        {
            if (chunk.IsEmpty) return Array.Empty<byte[]>();

            var results = new List<byte[]>();
            _buffer.Write(chunk);

            var data = _buffer.GetBuffer();
            int len = (int)_buffer.Length;
            int searchFrom = 0;
            int lastEmitEnd = 0;
            int currentAuStart = -1;

            while (searchFrom <= len - 5)
            {
                int audIdx = FindAudStart(data, searchFrom, len);
                if (audIdx < 0) break;

                if (currentAuStart >= 0 && audIdx > currentAuStart)
                {
                    var au = new byte[audIdx - currentAuStart];
                    Buffer.BlockCopy(data, currentAuStart, au, 0, au.Length);
                    results.Add(au);
                    lastEmitEnd = audIdx;
                }

                currentAuStart = audIdx;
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
            }
            else if (len > 4 * 1024 * 1024)
            {
                // Safety guard against malformed stream without AUD
                _buffer.SetLength(0);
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
