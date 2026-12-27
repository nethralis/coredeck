using System.Diagnostics;
using CoreDeck.Agent.Modules.Deck;

namespace CoreDeck.Agent.Modules.Apps;

public sealed record TaskProcessInfo(
    int Pid,
    string Name,
    string WindowTitle,
    double MemoryMb,
    bool NotResponding,
    bool IsProtected);

/// <summary>
/// On-demand safe Task Manager service (0% idle CPU, strict system-process protection whitelist).
/// </summary>
public sealed class TaskManagerService
{
    private static readonly HashSet<string> ExtraProtectedProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "System", "Idle", "Registry", "smss", "csrss", "wininit", "winlogon", "services",
        "lsass", "svchost", "dwm", "Memory Compression", "fontdrvhost", "sihost",
        "taskhostw", "explorer", "CoreDeck.Agent", "RuntimeBroker", "ShellExperienceHost",
        "StartMenuExperienceHost", "SearchHost", "TextInputHost", "SecurityHealthService"
    };

    public static bool IsProtectedTask(int pid, string? processName)
    {
        if (pid <= 4 || pid == Environment.ProcessId) return true;
        if (string.IsNullOrWhiteSpace(processName)) return true;
        var clean = processName.Trim();
        return ExtraProtectedProcesses.Contains(clean) || WindowManagerService.IsProtectedProcess(clean);
    }

    public IReadOnlyList<TaskProcessInfo> ListTopProcesses(int maxCount = 35, string? query = null)
    {
        var results = new List<TaskProcessInfo>();
        var q = (query ?? string.Empty).Trim();

        foreach (var proc in Process.GetProcesses())
        {
            try
            {
                var pid = proc.Id;
                var name = proc.ProcessName;
                double memMb = Math.Round(proc.WorkingSet64 / (1024.0 * 1024.0), 1);
                string title = string.Empty;
                bool notResponding = false;

                try
                {
                    if (proc.MainWindowHandle != IntPtr.Zero)
                    {
                        title = proc.MainWindowTitle ?? string.Empty;
                        notResponding = !proc.Responding;
                    }
                }
                catch { }

                if (!string.IsNullOrEmpty(q) &&
                    !name.Contains(q, StringComparison.OrdinalIgnoreCase) &&
                    !title.Contains(q, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                results.Add(new TaskProcessInfo(
                    pid,
                    name,
                    title,
                    memMb,
                    notResponding,
                    IsProtectedTask(pid, name)));
            }
            catch { }
            finally
            {
                proc.Dispose();
            }
        }

        return results
            .OrderByDescending(p => p.NotResponding)
            .ThenByDescending(p => !string.IsNullOrWhiteSpace(p.WindowTitle))
            .ThenByDescending(p => p.MemoryMb)
            .Take(Math.Clamp(maxCount, 5, 80))
            .ToList();
    }

    public (bool Ok, string Message) ForceCloseProcess(int pid)
    {
        if (pid <= 4 || pid == Environment.ProcessId)
        {
            return (false, "Proses sistem/CoreDeck dilindungi whitelist.");
        }

        try
        {
            using var proc = Process.GetProcessById(pid);
            var name = proc.ProcessName;
            if (IsProtectedTask(pid, name))
            {
                return (false, $"Proses sistem '{name}' dilindungi whitelist dan tidak boleh dimatikan.");
            }

            proc.Kill(entireProcessTree: false);
            return (true, $"Proses '{name}' (PID {pid}) berhasil ditutup.");
        }
        catch (Exception ex)
        {
            return (false, $"Gagal menutup proses: {ex.Message}");
        }
    }
}
