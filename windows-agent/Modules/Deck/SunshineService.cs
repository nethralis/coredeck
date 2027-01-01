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
                Message: "Sunshine is already active on this PC.");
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
                    Message: $"Service {svcName} is already running on this PC.");
            }

            var started = await TryStartWindowsServiceAsync(svcName, ct);
            if (started)
            {
                return new SunshineStatusResult(
                    Ok: true,
                    Installed: true,
                    Running: true,
                    ActionTaken: "service_started",
                    Message: $"Service {svcName} started on this PC.");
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
                    Message: "Sunshine started on this PC.");
            }

            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: false,
                ActionTaken: "service_start_failed",
                Message: $"Service {svcName} is installed but requires Administrator permission to start.");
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
                Message: launched ? "Sunshine started on this PC." : "Failed to start sunshine.exe on this PC.");
        }

        return new SunshineStatusResult(
            Ok: true,
            Installed: false,
            Running: false,
            ActionTaken: "not_installed",
            Message: "Sunshine is not installed on this PC. Opening Moonlight on phone...");
    }

    public static async Task<SunshineStatusResult> StopAsync(CancellationToken ct = default)
    {
        bool anyServiceFound = false;
        bool stoppedService = false;
        bool serviceStopFailed = false;
        string? matchedServiceName = null;

        // 1. Stop Windows Service first so SCM does not immediately respawn sunshine.exe
        foreach (var svcName in ServiceCandidates)
        {
            var (exists, running) = await QueryWindowsServiceAsync(svcName, ct);
            if (!exists) continue;
            anyServiceFound = true;
            matchedServiceName ??= svcName;

            if (!running) continue;

            var stopped = await TryStopWindowsServiceAsync(svcName, ct);
            if (stopped)
            {
                stoppedService = true;
                // Give Windows SCM a moment to terminate the child sunshine process cleanly
                await Task.Delay(500, ct);
            }
            else
            {
                serviceStopFailed = true;
            }
        }

        // 2. Terminate any remaining sunshine/apollo user-mode process
        var killedProcess = TryKillRunningProcesses();
        if (killedProcess)
        {
            await Task.Delay(250, ct);
        }

        var stillRunning = IsProcessRunning();
        var installed = anyServiceFound || FindInstalledExecutable() is not null || stillRunning;

        if (!installed)
        {
            return new SunshineStatusResult(
                Ok: true,
                Installed: false,
                Running: false,
                ActionTaken: "not_installed",
                Message: "Sunshine is not installed on this PC.");
        }

        if (!stillRunning && (stoppedService || killedProcess))
        {
            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: false,
                ActionTaken: stoppedService ? "service_stopped" : "process_stopped",
                Message: "Sunshine stopped on this PC.");
        }

        if (!stillRunning)
        {
            return new SunshineStatusResult(
                Ok: true,
                Installed: true,
                Running: false,
                ActionTaken: "already_stopped",
                Message: "Sunshine is already stopped on this PC.");
        }

        return new SunshineStatusResult(
            Ok: false,
            Installed: true,
            Running: true,
            ActionTaken: serviceStopFailed ? "service_stop_failed" : "stop_failed",
            Message: $"Failed to stop {matchedServiceName ?? "Sunshine"} (ensure Qove Agent is running as Administrator).");
    }

    private static bool TryKillRunningProcesses(IEnumerable<string>? processNames = null)
    {
        bool killedAny = false;
        foreach (var name in processNames ?? ProcessCandidates)
        {
            try
            {
                foreach (var proc in Process.GetProcessesByName(name))
                {
                    using (proc)
                    {
                        try
                        {
                            proc.Kill(entireProcessTree: true);
                            proc.WaitForExit(1500);
                            killedAny = true;
                        }
                        catch { }
                    }
                }
            }
            catch { }
        }
        return killedAny;
    }

    private static async Task<bool> TryStopWindowsServiceAsync(string serviceName, CancellationToken ct)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "sc.exe",
                Arguments = $"stop \"{serviceName}\"",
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
