using System.Diagnostics;
using CoreDeck.Agent.Modules.Deck;

namespace CoreDeck.Agent.Modules.Monitor;

public sealed record WatchableProcessInfo(int Pid, string ProcessName, double MemoryMb);

public sealed record ProcessWatcherState(
    bool Enabled,
    int? TargetPid,
    string? TargetProcessName,
    bool AutoSleepOnFinish);

public sealed record OverheatAlertState(
    bool Enabled,
    int ThresholdC);

public sealed record MonitorRuntimeStatus(
    bool IsPaused,
    int ActiveLeaseCount,
    bool IncludeGpu,
    ProcessWatcherState Watcher,
    OverheatAlertState Overheat);

/// <summary>
/// On-demand telemetry orchestrator.
/// GUARANTEES complete pause (timer stopped + sensor handles closed) whenever no phone has the Monitor tab open
/// and neither Overheat Alert nor Process Watcher is enabled.
/// </summary>
public sealed class MonitorEngine : IDisposable
{
    public static readonly TimeSpan DefaultLeaseTtl = TimeSpan.FromSeconds(12);
    private static readonly TimeSpan OverheatAlertCooldown = TimeSpan.FromSeconds(60);

    private readonly HardwareTelemetryService _telemetry;
    private readonly PowerService _powerService;
    private readonly TimeProvider _timeProvider;
    private readonly object _gate = new();
    private readonly Dictionary<string, LeaseInfo> _leases = new(StringComparer.Ordinal);

    private ProcessWatcherState _watcher = new(false, null, null, false);
    private OverheatAlertState _overheat = new(false, 90);
    private DateTimeOffset _lastOverheatAlertUtc = DateTimeOffset.MinValue;
    private CancellationTokenSource? _loopCts;
    private Task? _loopTask;
    private bool _disposed;

    public event Action<TelemetrySnapshot>? SnapshotProduced;
    public event Action<string, bool>? WatcherFinished;
    public event Action<double, int>? OverheatAlertTriggered;

    public MonitorEngine(
        HardwareTelemetryService telemetry,
        PowerService powerService,
        TimeProvider? timeProvider = null)
    {
        _telemetry = telemetry;
        _powerService = powerService;
        _timeProvider = timeProvider ?? TimeProvider.System;
    }

    public MonitorRuntimeStatus GetStatus()
    {
        lock (_gate)
        {
            PruneExpiredLeasesLocked();
            var activeCount = _leases.Count;
            var includeGpu = _leases.Values.Any(l => l.IncludeGpu);
            var isPaused = !ShouldRunLocked();
            return new MonitorRuntimeStatus(isPaused, activeCount, includeGpu, _watcher, _overheat);
        }
    }

    public MonitorRuntimeStatus SetLease(string clientId, bool active, bool includeGpu = false, TimeSpan? ttl = null)
    {
        if (string.IsNullOrWhiteSpace(clientId)) return GetStatus();

        lock (_gate)
        {
            if (active)
            {
                var expires = _timeProvider.GetUtcNow().Add(ttl ?? DefaultLeaseTtl);
                _leases[clientId] = new LeaseInfo(expires, includeGpu);
            }
            else
            {
                _leases.Remove(clientId);
            }

            ReconcileLoopLocked();
        }

        return GetStatus();
    }

    public void ReleaseClient(string clientId)
    {
        SetLease(clientId, active: false);
    }

    public MonitorRuntimeStatus ConfigureWatcher(bool enabled, int? pid, string? processName, bool autoSleep)
    {
        lock (_gate)
        {
            if (!enabled || (pid is null && string.IsNullOrWhiteSpace(processName)))
            {
                _watcher = new ProcessWatcherState(false, null, null, false);
            }
            else
            {
                _watcher = new ProcessWatcherState(
                    true,
                    pid,
                    string.IsNullOrWhiteSpace(processName) ? $"pid:{pid}" : processName.Trim(),
                    autoSleep);
            }

            ReconcileLoopLocked();
        }

        return GetStatus();
    }

    public MonitorRuntimeStatus ConfigureOverheat(bool enabled, int thresholdC = 90)
    {
        lock (_gate)
        {
            _overheat = new OverheatAlertState(enabled, Math.Clamp(thresholdC, 70, 100));
            ReconcileLoopLocked();
        }

        return GetStatus();
    }

    public static IReadOnlyList<WatchableProcessInfo> ListTopProcesses(int maxCount = 25)
    {
        var results = new List<WatchableProcessInfo>();
        var selfPid = Environment.ProcessId;

        foreach (var proc in Process.GetProcesses())
        {
            try
            {
                if (proc.Id == selfPid || proc.Id == 0) continue;
                var memMb = Math.Round(proc.WorkingSet64 / (1024.0 * 1024.0), 1);
                if (memMb < 15.0) continue;
                results.Add(new WatchableProcessInfo(proc.Id, proc.ProcessName, memMb));
            }
            catch
            {
                // System/elevated process skipped safely.
            }
            finally
            {
                proc.Dispose();
            }
        }

        return results
            .OrderByDescending(p => p.MemoryMb)
            .Take(maxCount)
            .ToList();
    }

    private bool ShouldRunLocked()
    {
        return _leases.Count > 0 || _watcher.Enabled || _overheat.Enabled;
    }

    private void PruneExpiredLeasesLocked()
    {
        if (_leases.Count == 0) return;
        var now = _timeProvider.GetUtcNow();
        var expired = _leases.Where(kv => kv.Value.ExpiresAtUtc <= now).Select(kv => kv.Key).ToList();
        foreach (var key in expired)
        {
            _leases.Remove(key);
        }
    }

    private void ReconcileLoopLocked()
    {
        PruneExpiredLeasesLocked();

        if (!ShouldRunLocked())
        {
            StopLoopLocked();
            _telemetry.EnsureClosed();
            return;
        }

        if (_loopTask is null || _loopTask.IsCompleted)
        {
            _loopCts = new CancellationTokenSource();
            var token = _loopCts.Token;
            _loopTask = Task.Run(() => RunLoopAsync(token), token);
        }
    }

    private void StopLoopLocked()
    {
        if (_loopCts is not null)
        {
            try { _loopCts.Cancel(); } catch { }
            _loopCts.Dispose();
            _loopCts = null;
        }
        _loopTask = null;
    }

    private async Task RunLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            bool hasLeases;
            bool includeGpu;
            ProcessWatcherState watcher;
            OverheatAlertState overheat;

            lock (_gate)
            {
                PruneExpiredLeasesLocked();
                if (!ShouldRunLocked())
                {
                    _telemetry.EnsureClosed();
                    return;
                }

                hasLeases = _leases.Count > 0;
                includeGpu = _leases.Values.Any(l => l.IncludeGpu);
                watcher = _watcher;
                overheat = _overheat;
            }

            // 1. Telemetry capture ONLY if Monitor tab is open OR Overheat alert is enabled.
            if (hasLeases || overheat.Enabled)
            {
                // Never touch GPU if only Overheat Alert is running without Monitor tab!
                var snap = _telemetry.Capture(includeGpu: hasLeases && includeGpu);
                if (hasLeases)
                {
                    SnapshotProduced?.Invoke(snap);
                }

                if (overheat.Enabled && snap.CpuTempC is double temp && temp >= overheat.ThresholdC)
                {
                    var now = _timeProvider.GetUtcNow();
                    if (now - _lastOverheatAlertUtc >= OverheatAlertCooldown)
                    {
                        _lastOverheatAlertUtc = now;
                        OverheatAlertTriggered?.Invoke(temp, overheat.ThresholdC);
                    }
                }
            }
            else
            {
                // Process watcher alone never needs hardware sensors open!
                _telemetry.EnsureClosed();
            }

            // 2. Process / Download Watcher check
            if (watcher.Enabled && !IsWatchedProcessAlive(watcher))
            {
                lock (_gate)
                {
                    _watcher = new ProcessWatcherState(false, null, null, false);
                }

                var procLabel = watcher.TargetProcessName ?? "Process";
                WatcherFinished?.Invoke(procLabel, watcher.AutoSleepOnFinish);

                if (watcher.AutoSleepOnFinish)
                {
                    _ = Task.Run(async () =>
                    {
                        await Task.Delay(3000);
                        _powerService.Execute("sleep");
                    });
                }
            }

            var delayMs = hasLeases ? 1500 : 3000;
            try
            {
                await Task.Delay(delayMs, ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }

        _telemetry.EnsureClosed();
    }

    private static bool IsWatchedProcessAlive(ProcessWatcherState watcher)
    {
        if (watcher.TargetPid is int pid)
        {
            try
            {
                using var proc = Process.GetProcessById(pid);
                return !proc.HasExited;
            }
            catch
            {
                return false;
            }
        }

        if (!string.IsNullOrWhiteSpace(watcher.TargetProcessName))
        {
            var procs = Process.GetProcessesByName(watcher.TargetProcessName);
            var alive = procs.Length > 0;
            foreach (var p in procs) p.Dispose();
            return alive;
        }

        return false;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        lock (_gate)
        {
            StopLoopLocked();
        }
        _telemetry.Dispose();
    }

    private sealed record LeaseInfo(DateTimeOffset ExpiresAtUtc, bool IncludeGpu);
}
