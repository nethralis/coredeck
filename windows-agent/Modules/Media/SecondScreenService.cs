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
/// with automatic fullscreen-game pause via SHQueryUserNotificationState and identical-frame skip.
/// </summary>
public sealed class SecondScreenService
{
    private const int QunsRunningD3dFullScreen = 3;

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
        using (var g = Graphics.FromImage(fullBmp))
        {
            g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size, CopyPixelOperation.SourceCopy);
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

            // Fast sampled pixel fingerprint to skip encoding/sending completely identical idle frames
            var quickHash = ComputeFastFrameHash(targetBmp);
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
                encParams.Param[0] = new EncoderParameter(Encoder.Quality, Math.Clamp(quality, 40L, 90L));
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

    private static ulong ComputeFastFrameHash(Bitmap bmp)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        try
        {
            ulong hash = 14695981039346656037UL;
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

    [DllImport("shell32.dll")]
    private static extern int SHQueryUserNotificationState(out int pquns);
}
