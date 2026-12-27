using System.Diagnostics;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record SunshineStatusResult(
    bool Ok,
    bool Installed,
    bool Running,
    string ActionTaken,
    string Message);

/// <summary>
/// Lightweight, zero-dependency helper for CoreDeck Gaming Mode ("Game Stream"):
/// checks whether Sunshine (or Apollo) is installed/running on Windows and starts
/// the service or executable on-demand when triggered from the phone before opening Moonlight.
/// </summary>
public sealed class SunshineService
{
    private static readonly string[] ServiceCandidates = { "SunshineService", "sunshine", "ApolloService" };
    private static readonly string[] ProcessCandidates = { "sunshine", "apollo" };

    public static IReadOnlyList<string> GetDefaultExecutableCandidates()
    {
        var localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var progFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        return new[]
        {
            Path.Combine(progFiles, "Sunshine", "sunshine.exe"),
            Path.Combine(progFiles, "Apollo", "apollo.exe"),
            Path.Combine(localApp, "Programs", "Sunshine", "sunshine.exe"),
            Path.Combine(localApp, "Programs", "Apollo", "apollo.exe")
        };
    }

    public static bool IsProcessRunning(IEnumerable<string>? processNames = null)
    {
        foreach (var name in processNames ?? ProcessCandidates)
        {
            try
            {
                if (Process.GetProcessesByName(name).Length > 0) return true;
            }
            catch { }
        }
        return false;
    }

    public static string? FindInstalledExecutable(IEnumerable<string>? candidatePaths = null)
    {
        foreach (var path in candidatePaths ?? GetDefaultExecutableCandidates())
        {
            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
            {
                return path;
            }
        }
        return null;
    }

    public static async Task<SunshineStatusResult> EnsureRunningAsync(CancellationToken ct = default)
    {
        if (IsProcessRunning())
        {
            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: true,
                ActionTaken: "already_running",
                Message: "Sunshine sudah aktif di PC.");
        }

        // 1. Check Windows Service (SunshineService / ApolloService)
        foreach (var svcName in ServiceCandidates)
        {
            var (exists, running) = await QueryWindowsServiceAsync(svcName, ct);
            if (!exists) continue;

            if (running)
            {
                return new SunshineStatusResult(
                    Ok: true,
                    Installed: true,
                    Running: true,
                    ActionTaken: "service_already_running",
                    Message: $"Service {svcName} sudah berjalan di PC.");
            }

            var started = await TryStartWindowsServiceAsync(svcName, ct);
            if (started)
            {
                return new SunshineStatusResult(
                    Ok: true,
                    Installed: true,
                    Running: true,
                    ActionTaken: "service_started",
                    Message: $"Service {svcName} berhasil dijalankan di PC.");
            }

            // Fallback to launching executable directly if sc.exe start required elevation
            var fallbackExe = FindInstalledExecutable();
            if (fallbackExe is not null && TryLaunchExecutable(fallbackExe))
            {
                return new SunshineStatusResult(
                    Ok: true,
                    Installed: true,
                    Running: true,
                    ActionTaken: "exe_launched",
                    Message: "Sunshine dijalankan di PC.");
            }

            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: false,
                ActionTaken: "service_start_failed",
                Message: $"Service {svcName} terpasang tapi butuh izin Admin untuk dinyalakan.");
        }

        // 2. Non-service portable/user install
        var exePath = FindInstalledExecutable();
        if (exePath is not null)
        {
            var launched = TryLaunchExecutable(exePath);
            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: launched,
                ActionTaken: launched ? "exe_launched" : "exe_launch_failed",
                Message: launched ? "Sunshine dijalankan di PC." : "Gagal menjalankan sunshine.exe di PC.");
        }

        return new SunshineStatusResult(
            Ok: true,
            Installed: false,
            Running: false,
            ActionTaken: "not_installed",
            Message: "Sunshine belum terpasang di PC. Membuka Moonlight di HP...");
    }

    private static async Task<(bool Exists, bool Running)> QueryWindowsServiceAsync(string serviceName, CancellationToken ct)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "sc.exe",
                Arguments = $"query \"{serviceName}\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc is null) return (false, false);

            var output = await proc.StandardOutput.ReadToEndAsync(ct);
            await proc.WaitForExitAsync(ct);

            if (proc.ExitCode != 0) return (false, false);
            bool running = output.Contains("RUNNING", StringComparison.OrdinalIgnoreCase);
            return (true, running);
        }
        catch
        {
            return (false, false);
        }
    }

    private static async Task<bool> TryStartWindowsServiceAsync(string serviceName, CancellationToken ct)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "sc.exe",
                Arguments = $"start \"{serviceName}\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc is null) return false;
            await proc.WaitForExitAsync(ct);
            return proc.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    private static bool TryLaunchExecutable(string exePath)
    {
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = exePath,
                WorkingDirectory = Path.GetDirectoryName(exePath) ?? string.Empty,
                UseShellExecute = true
            });
            return true;
        }
        catch
        {
            return false;
        }
    }
}
