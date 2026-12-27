using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Windows.Forms;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record ScreenshotCaptureResult(
    byte[] JpegBytes,
    int Width,
    int Height,
    DateTimeOffset CapturedAtUtc);

/// <summary>
/// On-demand primary screen capture via GDI CopyFromScreen (never initializes DirectX/NVML,
/// keeping the GTX 1650 Ti asleep in D3cold).
/// </summary>
public sealed class ScreenshotService
{
    public ScreenshotCaptureResult CapturePrimaryScreenJpeg(int maxWidth = 1920, long quality = 82)
    {
        var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        return CaptureBoundsJpeg(bounds, maxWidth, quality);
    }

    /// <summary>
    /// Captures a specific display (0 = primary/first screen, 1 = second monitor, etc.) strictly in RAM
    /// without writing to disk or waking the dGPU (GDI CopyFromScreen).
    /// </summary>
    public ScreenshotCaptureResult CaptureDisplayJpeg(int displayIndex = 0, int maxWidth = 1280, long quality = 75)
    {
        var screens = Screen.AllScreens;
        Rectangle bounds;
        if (screens.Length == 0)
        {
            bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        }
        else
        {
            var idx = Math.Clamp(displayIndex, 0, screens.Length - 1);
            bounds = screens[idx].Bounds;
        }
        return CaptureBoundsJpeg(bounds, maxWidth, quality);
    }

    /// <summary>
    /// Captures all connected monitors across the Windows virtual desktop (e.g. Mon 1 + Mon 2)
    /// using GDI CopyFromScreen so GTX 1650 Ti stays asleep in D3cold.
    /// </summary>
    public ScreenshotCaptureResult CaptureAllScreensJpeg(int maxWidth = 3840, long quality = 82)
    {
        var bounds = SystemInformation.VirtualScreen;
        if (bounds.Width <= 0 || bounds.Height <= 0)
        {
            bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        }
        return CaptureBoundsJpeg(bounds, maxWidth, quality);
    }

    private static ScreenshotCaptureResult CaptureBoundsJpeg(Rectangle bounds, int maxWidth, long quality)
    {
        using var fullBmp = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb);
        using (var g = Graphics.FromImage(fullBmp))
        {
            g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size, CopyPixelOperation.SourceCopy);
        }

        Bitmap outputBmp = fullBmp;
        Bitmap? resizedBmp = null;
        try
        {
            if (maxWidth > 0 && fullBmp.Width > maxWidth)
            {
                var scale = (double)maxWidth / fullBmp.Width;
                var targetW = maxWidth;
                var targetH = Math.Max(1, (int)Math.Round(fullBmp.Height * scale));
                resizedBmp = new Bitmap(targetW, targetH, PixelFormat.Format24bppRgb);
                using var rg = Graphics.FromImage(resizedBmp);
                rg.InterpolationMode = InterpolationMode.HighQualityBicubic;
                rg.DrawImage(fullBmp, 0, 0, targetW, targetH);
                outputBmp = resizedBmp;
            }

            using var ms = new MemoryStream();
            var jpegEncoder = ImageCodecInfo.GetImageEncoders()
                .FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);

            if (jpegEncoder is not null)
            {
                using var encParams = new EncoderParameters(1);
                encParams.Param[0] = new EncoderParameter(Encoder.Quality, Math.Clamp(quality, 40L, 95L));
                outputBmp.Save(ms, jpegEncoder, encParams);
            }
            else
            {
                outputBmp.Save(ms, ImageFormat.Jpeg);
            }

            return new ScreenshotCaptureResult(
                ms.ToArray(),
                outputBmp.Width,
                outputBmp.Height,
                DateTimeOffset.UtcNow);
        }
        finally
        {
            resizedBmp?.Dispose();
        }
    }
}
