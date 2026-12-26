using System.Diagnostics;

namespace CoreDeck.Agent.Core.Network;

public sealed record AdbBridgeResult(bool Success, string Message);

public static class UsbAdbBridge
{
    public static async Task<AdbBridgeResult> SetupReverseAsync(int port, CancellationToken cancellationToken = default)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "adb",
                Arguments = $"reverse tcp:{port} tcp:{port}",
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };

            using var proc = Process.Start(psi);
            if (proc is null)
            {
                return new AdbBridgeResult(false, "Gagal menjalankan adb.");
            }

            using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            cts.CancelAfter(TimeSpan.FromSeconds(5));

            var stdout = await proc.StandardOutput.ReadToEndAsync(cts.Token);
            var stderr = await proc.StandardError.ReadToEndAsync(cts.Token);
            await proc.WaitForExitAsync(cts.Token);

            if (proc.ExitCode == 0)
            {
                return new AdbBridgeResult(true, $"USB bridge aktif (127.0.0.1:{port} -> PC:{port}).");
            }

            var detail = string.IsNullOrWhiteSpace(stderr) ? stdout.Trim() : stderr.Trim();
            return new AdbBridgeResult(false, string.IsNullOrWhiteSpace(detail)
                ? "Tidak ada HP Android terdeteksi lewat USB Debugging."
                : detail);
        }
        catch (Exception ex)
        {
            return new AdbBridgeResult(false, $"ADB tidak tersedia atau timeout: {ex.Message}");
        }
    }
}
