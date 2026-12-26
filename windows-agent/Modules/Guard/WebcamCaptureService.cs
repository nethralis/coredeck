using System.Drawing;
using System.Drawing.Imaging;
using FlashCap;

namespace CoreDeck.Agent.Modules.Guard;

public sealed record WebcamCaptureResult(
    bool Success,
    byte[]? JpegBytes,
    string? Error,
    DateTimeOffset CapturedAtUtc);

/// <summary>
/// Strictly on-demand single-frame webcam capture.
/// Keeps the webcam 100% OFF at idle and immediately releases the capture device after grabbing 1 frame.
/// </summary>
public sealed class WebcamCaptureService
{
    private readonly SemaphoreSlim _captureLock = new(1, 1);

    public async Task<WebcamCaptureResult> CaptureSingleFrameJpegAsync(CancellationToken ct = default)
    {
        await _captureLock.WaitAsync(ct);
        try
        {
            var devices = new CaptureDevices();
            var descriptor = devices.EnumerateDescriptors()
                .FirstOrDefault(d => d.Characteristics.Length > 0);

            if (descriptor is null)
            {
                return new WebcamCaptureResult(false, null, "Webcam tidak ditemukan di PC.", DateTimeOffset.UtcNow);
            }

            // Pick a clean ~720p or 480p characteristic (prefer JPEG/RGB to keep decode fast)
            var chosen = descriptor.Characteristics
                .OrderByDescending(c => c.PixelFormat == PixelFormats.JPEG)
                .ThenBy(c => Math.Abs(c.Width - 1280))
                .First();

            var frameTcs = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            int frameCount = 0;

            await using var device = await descriptor.OpenAsync(
                chosen,
                bufferScope =>
                {
                    // Skip first frame so webcam auto-exposure settles slightly, grab 2nd frame
                    if (Interlocked.Increment(ref frameCount) < 2) return;
                    if (frameTcs.Task.IsCompleted) return;
                    try
                    {
                        var raw = bufferScope.Buffer.ExtractImage();
                        if (raw.Length > 0)
                        {
                            frameTcs.TrySetResult(raw);
                        }
                    }
                    catch
                    {
                        // Ignore malformed frame and wait for next.
                    }
                },
                ct);

            await device.StartAsync(ct);
            try
            {
                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromSeconds(4));

                var rawImage = await frameTcs.Task.WaitAsync(timeoutCts.Token);
                var jpegBytes = EnsureJpegBytes(rawImage);
                return new WebcamCaptureResult(true, jpegBytes, null, DateTimeOffset.UtcNow);
            }
            finally
            {
                try { await device.StopAsync(CancellationToken.None); } catch { }
            }
        }
        catch (OperationCanceledException)
        {
            return new WebcamCaptureResult(false, null, "Timeout mengambil gambar dari webcam.", DateTimeOffset.UtcNow);
        }
        catch (Exception ex)
        {
            return new WebcamCaptureResult(false, null, $"Gagal mengakses webcam: {ex.Message}", DateTimeOffset.UtcNow);
        }
        finally
        {
            _captureLock.Release();
        }
    }

    private static byte[] EnsureJpegBytes(byte[] rawBytes)
    {
        // If already JPEG (SOI marker 0xFF 0xD8), return directly without re-encoding
        if (rawBytes.Length >= 2 && rawBytes[0] == 0xFF && rawBytes[1] == 0xD8)
        {
            return rawBytes;
        }

        // Convert BMP/PNG buffer from FlashCap into compact JPEG
        using var inStream = new MemoryStream(rawBytes);
        using var bmp = new Bitmap(inStream);
        using var outStream = new MemoryStream();
        var jpegEncoder = ImageCodecInfo.GetImageEncoders()
            .FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
        if (jpegEncoder is not null)
        {
            using var encParams = new EncoderParameters(1);
            encParams.Param[0] = new EncoderParameter(Encoder.Quality, 82L);
            bmp.Save(outStream, jpegEncoder, encParams);
        }
        else
        {
            bmp.Save(outStream, ImageFormat.Jpeg);
        }
        return outStream.ToArray();
    }
}
