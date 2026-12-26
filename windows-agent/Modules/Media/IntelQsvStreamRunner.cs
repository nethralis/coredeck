using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// High-framerate (60 FPS) hardware-accelerated display capture & encoder pinned strictly to Intel UHD Graphics
/// (VendorId 0x8086) via Intel QuickSync (mjpeg_qsv) so the NVIDIA GTX 1650 Ti stays asleep in D3cold.
/// Outputs exact JPEG frames via FFmpeg's mpjpeg Content-Length pipe into a bounded DropOldest channel.
/// </summary>
public static class IntelQsvStreamRunner
{
    private const uint IntelVendorId = 0x8086;

    /// <summary>
    /// Dynamically locates the Intel UHD DXGI adapter index (VendorId == 0x8086) so we NEVER touch NVIDIA dGPU.
    /// </summary>
    public static int? FindIntelDxgiAdapterIndex()
    {
        IntPtr factoryPtr = IntPtr.Zero;
        try
        {
            var iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387"); // IDXGIFactory1
            if (CreateDXGIFactory1(ref iid, out factoryPtr) != 0 || factoryPtr == IntPtr.Zero)
            {
                return null;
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
                            return (int)i;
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
        return null;
    }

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
    /// Runs an Intel QuickSync hardware MJPEG stream (gdigrab + native cursor -> Intel UHD mjpeg_qsv)
    /// into the bounded channel. Returns true if at least one frame was streamed before cancellation.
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
        // Ensure even width for NV12 / QuickSync
        if (clampedWidth % 2 != 0) clampedWidth--;

        var targetW = Math.Min(monitorBounds.Width, clampedWidth);
        if (targetW % 2 != 0) targetW--;

        var clampedQuality = Math.Clamp(quality, 45, 92);
        var clampedFps = Math.Clamp(fps, 15, 60);

        var args =
            $"-hide_banner -loglevel error " +
            $"-init_hw_device d3d11va=d3d:{intelAdapterIndex} -init_hw_device qsv=qs@d3d -filter_hw_device qs " +
            $"-f gdigrab -framerate {clampedFps} -draw_mouse 1 " +
            $"-offset_x {monitorBounds.Left} -offset_y {monitorBounds.Top} " +
            $"-video_size {monitorBounds.Width}x{monitorBounds.Height} -i desktop " +
            $"-vf \"scale={targetW}:-2,format=nv12,hwupload=extra_hw_frames=64\" " +
            $"-c:v mjpeg_qsv -global_quality {clampedQuality} -f mpjpeg pipe:1";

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

        // Drain stderr so ffmpeg never blocks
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

    /// <summary>
    /// Parses FFmpeg mpjpeg headers (--ffmpeg / Content-type / Content-length: N / empty line) cleanly.
    /// </summary>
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

    [DllImport("dxgi.dll")]
    private static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr ppFactory);

    [ComImport]
    [Guid("770aae78-f26f-4dba-a829-253c83d1b387")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIFactory1
    {
        // IDXGIObject (4 methods)
        int SetPrivateData(ref Guid Name, uint DataSize, IntPtr pData);
        int SetPrivateDataInterface(ref Guid Name, IntPtr pUnknown);
        int GetPrivateData(ref Guid Name, ref uint pDataSize, IntPtr pData);
        int GetParent(ref Guid riid, out IntPtr ppParent);
        // IDXGIFactory (5 methods)
        int EnumAdapters(uint Adapter, out IntPtr ppAdapter);
        int MakeWindowAssociation(IntPtr WindowHandle, uint Flags);
        int GetWindowAssociation(out IntPtr pWindowHandle);
        int CreateSwapChain(IntPtr pDevice, IntPtr pDesc, out IntPtr ppSwapChain);
        int CreateSoftwareAdapter(IntPtr Module, out IntPtr ppAdapter);
        // IDXGIFactory1 (2 methods)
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
        // IDXGIObject (4 methods)
        int SetPrivateData(ref Guid Name, uint DataSize, IntPtr pData);
        int SetPrivateDataInterface(ref Guid Name, IntPtr pUnknown);
        int GetPrivateData(ref Guid Name, ref uint pDataSize, IntPtr pData);
        int GetParent(ref Guid riid, out IntPtr ppParent);
        // IDXGIAdapter (3 methods)
        int EnumOutputs(uint Output, out IntPtr ppOutput);
        int GetDesc(IntPtr pDesc);
        int CheckInterfaceSupport(ref Guid InterfaceName, out long pUMDVersion);
        // IDXGIAdapter1 (1 method)
        [PreserveSig]
        int GetDesc1(out DXGI_ADAPTER_DESC1 pDesc);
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
}
