using System.Diagnostics;
using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record PowerTimerStatus(
    bool HasActiveTimer,
    string? Action,
    DateTimeOffset? ScheduledAtUtc,
    int RemainingSeconds);

public sealed record PowerActionResult(bool Success, string Message, PowerTimerStatus Status);

public sealed class PowerService
{
    private readonly object _gate = new();
    private string? _scheduledAction;
    private DateTimeOffset? _scheduledAtUtc;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool LockWorkStation();

    [DllImport("powrprof.dll", SetLastError = true)]
    private static extern bool SetSuspendState(bool hibernate, bool forceCritical, bool disableWakeEvent);

    public PowerTimerStatus GetStatus()
    {
        lock (_gate)
        {
            if (_scheduledAction is null || _scheduledAtUtc is null)
            {
                return new PowerTimerStatus(false, null, null, 0);
            }

            var remaining = (int)Math.Ceiling((_scheduledAtUtc.Value - DateTimeOffset.UtcNow).TotalSeconds);
            if (remaining <= 0)
            {
                _scheduledAction = null;
                _scheduledAtUtc = null;
                return new PowerTimerStatus(false, null, null, 0);
            }

            return new PowerTimerStatus(true, _scheduledAction, _scheduledAtUtc, remaining);
        }
    }

    public static int ClampDelaySeconds(int delaySeconds) => Math.Clamp(delaySeconds, 0, 86400);

    public PowerActionResult Execute(string action, int delaySeconds = 0)
    {
        var normalized = (action ?? string.Empty).Trim().ToLowerInvariant();
        var clampedDelay = ClampDelaySeconds(delaySeconds);

        return normalized switch
        {
            "lock" => Lock(),
            "sleep" => Sleep(),
            "shutdown" => ScheduleShutdownOrRestart("shutdown", "/s", clampedDelay),
            "restart" => ScheduleShutdownOrRestart("restart", "/r", clampedDelay),
            "cancel" => CancelTimer(),
            _ => new PowerActionResult(false, $"Aksi power tidak dikenal: {action}", GetStatus())
        };
    }

    private PowerActionResult Lock()
    {
        var ok = LockWorkStation();
        return new PowerActionResult(
            ok,
            ok ? "Windows dikunci." : "Gagal mengunci Windows.",
            GetStatus());
    }

    private PowerActionResult Sleep()
    {
        // Run slightly deferred so HTTP response can flush back to Android before S3 Standby suspends NIC.
        _ = Task.Run(async () =>
        {
            await Task.Delay(350);
            SetSuspendState(hibernate: false, forceCritical: false, disableWakeEvent: false);
        });

        return new PowerActionResult(true, "Laptop masuk mode Sleep (S3).", GetStatus());
    }

    private PowerActionResult ScheduleShutdownOrRestart(string actionName, string flag, int delaySeconds)
    {
        // Cancel any previous timer first so shutdown.exe doesn't return error 1190.
        RunShutdownExe("/a");

        var effectiveDelay = Math.Max(delaySeconds, 2);
        var (ok, err) = RunShutdownExe($"{flag} /t {effectiveDelay}");
        if (!ok)
        {
            return new PowerActionResult(false, $"Gagal menjadwalkan {actionName}: {err}", GetStatus());
        }

        lock (_gate)
        {
            _scheduledAction = actionName;
            _scheduledAtUtc = DateTimeOffset.UtcNow.AddSeconds(effectiveDelay);
        }

        var msg = delaySeconds > 0
            ? $"{char.ToUpper(actionName[0])}{actionName[1..]} dijadwalkan dalam {effectiveDelay} detik."
            : $"{char.ToUpper(actionName[0])}{actionName[1..]} dimulai.";
        return new PowerActionResult(true, msg, GetStatus());
    }

    private PowerActionResult CancelTimer()
    {
        var (ok, _) = RunShutdownExe("/a");
        lock (_gate)
        {
            _scheduledAction = null;
            _scheduledAtUtc = null;
        }

        return new PowerActionResult(
            true,
            ok ? "Timer shutdown/restart dibatalkan." : "Tidak ada timer aktif (status dibersihkan).",
            GetStatus());
    }

    private static (bool Ok, string Error) RunShutdownExe(string arguments)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "shutdown.exe",
                Arguments = arguments,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc is null) return (false, "Process gagal dijalankan.");
            var err = proc.StandardError.ReadToEnd().Trim();
            proc.WaitForExit(3000);
            return (proc.ExitCode == 0, err);
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
    }
}
