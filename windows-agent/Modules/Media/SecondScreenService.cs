using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace CoreDeck.Agent.Modules.Media;

public sealed record DisplayDescriptor(
    int Index,
    string DeviceName,
    int Width,
    int Height,
    int Left,
    int Top,
    bool IsPrimary,
    bool IsVirtualLikely);

/// <summary>
/// Lightweight 2nd Monitor capture service designed for Intel UHD / DWM compositor (zero dGPU wake),
/// featuring native Windows cursor overlay (GetCursorInfo + DrawIconEx), fullscreen-game auto-pause,
/// and identical-frame skip (including cursor movement detection).
/// </summary>
public sealed class SecondScreenService
{
    private const int QunsRunningD3dFullScreen = 3;
    private const int CursorShowing = 0x00000001;
    private const uint DiNormal = 0x0003;

    public static IReadOnlyList<DisplayDescriptor> ListDisplays()
    {
        var screens = Screen.AllScreens;
        var list = new List<DisplayDescriptor>(screens.Length);
        for (int i = 0; i < screens.Length; i++)
        {
            var s = screens[i];
            var isVirtualLikely = !s.Primary && screens.Length > 1;
            list.Add(new DisplayDescriptor(
                i,
                s.DeviceName,
                s.Bounds.Width,
                s.Bounds.Height,
                s.Bounds.Left,
                s.Bounds.Top,
                s.Primary,
                isVirtualLikely));
        }
        return list;
    }

    public static bool IsPointInsideBounds(int x, int y, Rectangle bounds)
    {
        return x >= bounds.Left && x < bounds.Right && y >= bounds.Top && y < bounds.Bottom;
    }

    public static bool TryResolveDisplayProjectionArg(string? mode, out string normalizedMode, out string switchArg)
    {
        var key = (mode ?? string.Empty).Trim().ToLowerInvariant();
        switch (key)
        {
            case "extend":
                normalizedMode = "extend";
                switchArg = "/extend";
                return true;
            case "internal":
            case "pc":
            case "pc_only":
            case "pconly":
                normalizedMode = "internal";
                switchArg = "/internal";
                return true;
            case "clone":
            case "duplicate":
                normalizedMode = "clone";
                switchArg = "/clone";
                return true;
            case "external":
            case "second_only":
            case "secondonly":
                normalizedMode = "external";
                switchArg = "/external";
                return true;
            default:
                normalizedMode = string.Empty;
                switchArg = string.Empty;
                return false;
        }
    }

    private static readonly object _projectionGate = new();
    private static string? _lastProjectionMode;
    private static readonly object _restoreGraceGate = new();
    private static CancellationTokenSource? _pendingRestoreCts;
    private static long _pendingRestoreGeneration;

    public static readonly TimeSpan DefaultReconnectGracePeriod = TimeSpan.FromSeconds(15);

    public static string? LastProjectionMode
    {
        get { lock (_projectionGate) return _lastProjectionMode; }
    }

    public static bool HasPendingInternalRestore
    {
        get { lock (_restoreGraceGate) return _pendingRestoreCts is not null; }
    }

    /// <summary>
    /// Cancels any pending delayed DisplaySwitch /internal restore scheduled after a transient disconnect.
    /// Call immediately when a Monitor Mode client reconnects or when projection is explicitly changed.
    /// </summary>
    public static bool CancelPendingInternalRestore()
    {
        CancellationTokenSource? toCancel;
        lock (_restoreGraceGate)
        {
            _pendingRestoreGeneration++;
            toCancel = _pendingRestoreCts;
            _pendingRestoreCts = null;
        }

        if (toCancel is null) return false;
        try { toCancel.Cancel(); } catch { }
        try { toCancel.Dispose(); } catch { }
        return true;
    }

    /// <summary>
    /// Schedules RestoreInternalIfExtended after a cancellable grace window (default 15s)
    /// so transient 4G/5G/Tailscale blips do NOT immediately tear down Monitor 2 if the client reconnects.
    /// </summary>
    public static Task<bool> ScheduleRestoreInternalWithGrace(
        bool autoExtendedByStream,
        TimeSpan? grace = null,
        Func<bool, bool>? restoreAction = null)
    {
        var delay = grace ?? DefaultReconnectGracePeriod;
        if (delay < TimeSpan.Zero) delay = TimeSpan.Zero;

        CancellationTokenSource? previous;
        var cts = new CancellationTokenSource();
        long generation;

        lock (_restoreGraceGate)
        {
            previous = _pendingRestoreCts;
            _pendingRestoreCts = cts;
            generation = ++_pendingRestoreGeneration;
        }

        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            try { previous.Dispose(); } catch { }
        }

        var token = cts.Token;
        return Task.Run(async () =>
        {
            try
            {
                if (delay > TimeSpan.Zero)
                {
                    await Task.Delay(delay, token);
                }

                if (token.IsCancellationRequested) return false;

                lock (_restoreGraceGate)
                {
                    if (_pendingRestoreGeneration != generation || token.IsCancellationRequested)
                    {
                        return false;
                    }
                    if (ReferenceEquals(_pendingRestoreCts, cts))
                    {
                        _pendingRestoreCts = null;
                    }
                }

                var action = restoreAction ?? RestoreInternalIfExtended;
                return action(autoExtendedByStream);
            }
            catch (OperationCanceledException)
            {
                return false;
            }
            catch
            {
                return false;
            }
            finally
            {
                lock (_restoreGraceGate)
                {
                    if (ReferenceEquals(_pendingRestoreCts, cts))
                    {
                        _pendingRestoreCts = null;
                    }
                }
                try { cts.Dispose(); } catch { }
            }
        });
    }

    public static bool ShouldAutoRestoreInternalOnDisconnect(
        bool autoExtendedByStream,
        string? lastProjectionMode,
        int activeScreenCount)
    {
        if (autoExtendedByStream) return true;
        if (string.Equals(lastProjectionMode, "extend", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(lastProjectionMode, "external", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        return activeScreenCount > 1;
    }

    /// <summary>
    /// Automatically restores Windows Win+P projection back to PC screen only (/internal)
    /// when exiting or disconnecting from Monitor Mode if Windows was in extend/external mode.
    /// </summary>
    public static bool RestoreInternalIfExtended(bool autoExtendedByStream)
    {
        int screenCount = 1;
        try { screenCount = Screen.AllScreens.Length; } catch { }
        var lastMode = LastProjectionMode;
        if (!ShouldAutoRestoreInternalOnDisconnect(autoExtendedByStream, lastMode, screenCount))
        {
            return false;
        }
        var (ok, _, _) = SetDisplayProjectionMode("internal");
        return ok;
    }

    /// <summary>
    /// Safe, non-blocking Win+P projection switcher using native Windows DisplaySwitch.exe (zero dGPU wake).
    /// Supports "extend", "internal" (PC screen only), "clone", and "external".
    /// </summary>
    public static (bool Ok, string Mode, string? Error) SetDisplayProjectionMode(string? mode)
    {
        if (!TryResolveDisplayProjectionArg(mode, out var normalizedMode, out var switchArg))
        {
            return (false, mode ?? string.Empty, "Mode projection tidak valid. Gunakan: extend, internal, clone, external.");
        }

        if (!string.Equals(normalizedMode, "internal", StringComparison.OrdinalIgnoreCase))
        {
            CancelPendingInternalRestore();
        }

        try
        {
            var sysExe = Path.Combine(Environment.SystemDirectory, "DisplaySwitch.exe");
            var fileName = File.Exists(sysExe) ? sysExe : "DisplaySwitch.exe";
            Process.Start(new ProcessStartInfo
            {
                FileName = fileName,
                Arguments = switchArg,
                UseShellExecute = false,
                CreateNoWindow = true
            });
            lock (_projectionGate)
            {
                _lastProjectionMode = normalizedMode;
            }
            return (true, normalizedMode, null);
        }
        catch (Exception ex)
        {
            return (false, normalizedMode, $"Gagal mengubah mode tampilan ({normalizedMode}): {ex.Message}");
        }
    }

    /// <summary>
    /// Zero-GPU-wake check for fullscreen Direct3D games so streaming can auto-pause during gaming.
    /// </summary>
    public static bool IsFullscreenGameRunning()
    {
        try
        {
            return SHQueryUserNotificationState(out int state) == 0 && state == QunsRunningD3dFullScreen;
        }
        catch
        {
            return false;
        }
    }

    public static byte[]? CaptureDisplayJpeg(
        int displayIndex,
        int maxWidth,
        long quality,
        ref ulong lastQuickHash)
    {
        var screens = Screen.AllScreens;
        if (screens.Length == 0) return null;

        var idx = Math.Clamp(displayIndex, 0, screens.Length - 1);
        var bounds = screens[idx].Bounds;
        if (bounds.Width <= 0 || bounds.Height <= 0) return null;

        using var fullBmp = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb);
        int cursorRelX = -1;
        int cursorRelY = -1;

        using (var g = Graphics.FromImage(fullBmp))
        {
            g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size, CopyPixelOperation.SourceCopy);
            DrawCursorIfInsideBounds(g, bounds, out cursorRelX, out cursorRelY);
        }

        Bitmap targetBmp = fullBmp;
        Bitmap? scaledBmp = null;
        try
        {
            var clampedWidth = Math.Clamp(maxWidth, 480, 1920);
            if (fullBmp.Width > clampedWidth)
            {
                var scale = (double)clampedWidth / fullBmp.Width;
                var w = clampedWidth;
                var h = Math.Max(1, (int)Math.Round(fullBmp.Height * scale));
                scaledBmp = new Bitmap(w, h, PixelFormat.Format24bppRgb);
                using var sg = Graphics.FromImage(scaledBmp);
                sg.InterpolationMode = InterpolationMode.Bilinear;
                sg.DrawImage(fullBmp, 0, 0, w, h);
                targetBmp = scaledBmp;
            }

            // Include cursor coordinates inside hash so mouse movement on a static screen renders immediately
            var quickHash = ComputeFastFrameHash(targetBmp, cursorRelX, cursorRelY);
            if (quickHash == lastQuickHash && lastQuickHash != 0)
            {
                return null;
            }
            lastQuickHash = quickHash;

            using var ms = new MemoryStream(64 * 1024);
            var jpegEncoder = ImageCodecInfo.GetImageEncoders()
                .FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
            if (jpegEncoder is not null)
            {
                using var encParams = new EncoderParameters(1);
                encParams.Param[0] = new EncoderParameter(Encoder.Quality, Math.Clamp(quality, 40L, 92L));
                targetBmp.Save(ms, jpegEncoder, encParams);
            }
            else
            {
                targetBmp.Save(ms, ImageFormat.Jpeg);
            }

            return ms.ToArray();
        }
        finally
        {
            scaledBmp?.Dispose();
        }
    }

    private static void DrawCursorIfInsideBounds(
        Graphics g,
        Rectangle monitorBounds,
        out int relX,
        out int relY)
    {
        relX = -1;
        relY = -1;

        try
        {
            var pci = new CURSORINFO { cbSize = Marshal.SizeOf<CURSORINFO>() };
            if (!GetCursorInfo(ref pci)) return;
            if ((pci.flags & CursorShowing) == 0 || pci.hCursor == IntPtr.Zero) return;
            if (!IsPointInsideBounds(pci.ptScreenPos.X, pci.ptScreenPos.Y, monitorBounds)) return;

            int hotspotX = 0;
            int hotspotY = 0;
            if (GetIconInfo(pci.hCursor, out var iconInfo))
            {
                try
                {
                    hotspotX = iconInfo.xHotspot;
                    hotspotY = iconInfo.yHotspot;
                }
                finally
                {
                    if (iconInfo.hbmMask != IntPtr.Zero) DeleteObject(iconInfo.hbmMask);
                    if (iconInfo.hbmColor != IntPtr.Zero) DeleteObject(iconInfo.hbmColor);
                }
            }

            relX = pci.ptScreenPos.X - monitorBounds.Left;
            relY = pci.ptScreenPos.Y - monitorBounds.Top;
            int drawX = relX - hotspotX;
            int drawY = relY - hotspotY;

            var hdc = g.GetHdc();
            try
            {
                DrawIconEx(hdc, drawX, drawY, pci.hCursor, 0, 0, 0, IntPtr.Zero, DiNormal);
            }
            finally
            {
                g.ReleaseHdc(hdc);
            }
        }
        catch
        {
            // Never crash frame capture if cursor handle is transiently unavailable.
        }
    }

    private static ulong ComputeFastFrameHash(Bitmap bmp, int cursorRelX, int cursorRelY)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        try
        {
            ulong hash = 14695981039346656037UL;
            hash ^= (ulong)(uint)cursorRelX;
            hash *= 1099511628211UL;
            hash ^= (ulong)(uint)cursorRelY;
            hash *= 1099511628211UL;

            int stepY = Math.Max(1, bmp.Height / 24);
            int stepX = Math.Max(1, bmp.Width / 32);
            int stride = Math.Abs(data.Stride);
            byte[] row = new byte[stride];

            for (int y = 0; y < bmp.Height; y += stepY)
            {
                Marshal.Copy(data.Scan0 + y * data.Stride, row, 0, stride);
                for (int x = 0; x < bmp.Width; x += stepX)
                {
                    int off = x * 3;
                    if (off + 2 >= stride) break;
                    hash ^= row[off];
                    hash *= 1099511628211UL;
                    hash ^= row[off + 1];
                    hash *= 1099511628211UL;
                    hash ^= row[off + 2];
                    hash *= 1099511628211UL;
                }
            }
            return hash == 0 ? 1UL : hash;
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CURSORINFO
    {
        public int cbSize;
        public int flags;
        public IntPtr hCursor;
        public POINT ptScreenPos;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ICONINFO
    {
        public bool fIcon;
        public int xHotspot;
        public int yHotspot;
        public IntPtr hbmMask;
        public IntPtr hbmColor;
    }

    [DllImport("shell32.dll")]
    private static extern int SHQueryUserNotificationState(out int pquns);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetCursorInfo(ref CURSORINFO pci);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetIconInfo(IntPtr hIcon, out ICONINFO piconinfo);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DrawIconEx(
        IntPtr hdc,
        int xLeft,
        int yTop,
        IntPtr hIcon,
        int cxWidth,
        int cyWidth,
        uint istepIfAniCur,
        IntPtr hbrFlickerFreeDraw,
        uint diFlags);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool DeleteObject(IntPtr hObject);
}
