using CoreDeck.Agent.Modules.Apps;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record SleepTimerStatus(
    bool Ok,
    bool Active,
    int RemainingSeconds,
    int TotalSeconds,
    long? TargetUtcMs);

/// <summary>
/// Managed Voice & Quick-Controls Sleep Timer for CoreDeck Windows Agent.
/// Supports start/status/cancel, broadcasts `sleep_timer_status` events on state changes,
/// and on expiry automatically pauses active media (extension player_control("pause") with
/// MEDIA_PLAY_PAUSE fallback), waits ~400ms, then puts the PC to sleep via PowerService.
/// Strictly zero background polling when inactive.
/// </summary>
public sealed class SleepTimerService : IDisposable
{
    public const int MinMinutes = 1;
    public const int MaxMinutes = 240;
    public const int DefaultPostPauseDelayMs = 400;

    private readonly object _gate = new();
    private readonly Func<DateTimeOffset> _utcNow;
    private readonly Func<CancellationToken, Task> _pauseMediaAsync;
    private readonly Func<int, CancellationToken, Task> _delayAsync;
    private readonly Action _sleepPc;
    private readonly int _postPauseDelayMs;

    private Func<object, Task>? _broadcastAsync;
    private CancellationTokenSource? _activeCts;
    private DateTimeOffset? _targetUtc;
    private int _totalSeconds;
    private bool _disposed;

    public SleepTimerService(
        PowerService power,
        InputService input,
        BrowserBridgeService? browser = null,
        Func<object, Task>? broadcastAsync = null)
        : this(
            utcNow: () => DateTimeOffset.UtcNow,
            pauseMediaAsync: ct => PauseActiveMediaAsync(browser, input, ct),
            delayAsync: (ms, ct) => Task.Delay(ms, ct),
            sleepPc: () => power.Execute("sleep", 0),
            broadcastAsync: broadcastAsync,
            postPauseDelayMs: DefaultPostPauseDelayMs)
    {
    }

    public SleepTimerService(
        Func<DateTimeOffset> utcNow,
        Func<CancellationToken, Task> pauseMediaAsync,
        Func<int, CancellationToken, Task> delayAsync,
        Action sleepPc,
        Func<object, Task>? broadcastAsync = null,
        int postPauseDelayMs = DefaultPostPauseDelayMs)
    {
        _utcNow = utcNow;
        _pauseMediaAsync = pauseMediaAsync;
        _delayAsync = delayAsync;
        _sleepPc = sleepPc;
        _broadcastAsync = broadcastAsync;
        _postPauseDelayMs = Math.Max(0, postPauseDelayMs);
    }

    public void AttachBroadcaster(Func<object, Task> broadcastAsync)
    {
        lock (_gate)
        {
            _broadcastAsync = broadcastAsync;
        }
    }

    public SleepTimerStatus GetStatus()
    {
        lock (_gate)
        {
            return BuildStatusLocked(_utcNow());
        }
    }

    public SleepTimerStatus Start(int minutes)
    {
        var clampedMinutes = Math.Clamp(minutes, MinMinutes, MaxMinutes);
        return StartDuration(TimeSpan.FromMinutes(clampedMinutes));
    }

    public SleepTimerStatus StartDuration(TimeSpan duration)
    {
        if (duration <= TimeSpan.Zero)
        {
            return Cancel();
        }

        CancellationTokenSource? prevCts;
        CancellationTokenSource nextCts;
        SleepTimerStatus status;
        Func<object, Task>? broadcaster;

        lock (_gate)
        {
            if (_disposed)
            {
                return new SleepTimerStatus(false, false, 0, 0, null);
            }

            prevCts = _activeCts;
            nextCts = new CancellationTokenSource();
            _activeCts = nextCts;

            var now = _utcNow();
            _totalSeconds = Math.Max(1, (int)Math.Ceiling(duration.TotalSeconds));
            _targetUtc = now.Add(duration);
            status = BuildStatusLocked(now);
            broadcaster = _broadcastAsync;
        }

        CancelAndDisposeCts(prevCts);
        FireBroadcast(broadcaster, status);

        _ = RunCountdownAsync(duration, nextCts);
        return status;
    }

    public SleepTimerStatus Cancel()
    {
        CancellationTokenSource? prevCts;
        SleepTimerStatus status;
        Func<object, Task>? broadcaster;

        lock (_gate)
        {
            prevCts = _activeCts;
            _activeCts = null;
            _targetUtc = null;
            _totalSeconds = 0;
            status = new SleepTimerStatus(true, false, 0, 0, null);
            broadcaster = _broadcastAsync;
        }

        CancelAndDisposeCts(prevCts);
        FireBroadcast(broadcaster, status);
        return status;
    }

    private async Task RunCountdownAsync(TimeSpan duration, CancellationTokenSource cts)
    {
        try
        {
            var waitMs = Math.Max(1, (int)Math.Ceiling(duration.TotalMilliseconds));
            await _delayAsync(waitMs, cts.Token);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            return;
        }

        Func<object, Task>? broadcaster;
        lock (_gate)
        {
            // Ensure this timer is still the active generation (not replaced or cancelled)
            if (_disposed || !ReferenceEquals(_activeCts, cts) || cts.IsCancellationRequested)
            {
                return;
            }
            _activeCts = null;
            _targetUtc = null;
            _totalSeconds = 0;
            broadcaster = _broadcastAsync;
        }

        var expiredStatus = new SleepTimerStatus(true, false, 0, 0, null);
        FireBroadcast(broadcaster, expiredStatus);

        try
        {
            await _pauseMediaAsync(CancellationToken.None);
        }
        catch { }

        if (_postPauseDelayMs > 0)
        {
            try { await _delayAsync(_postPauseDelayMs, CancellationToken.None); } catch { }
        }

        try
        {
            _sleepPc();
        }
        catch { }

        try { cts.Dispose(); } catch { }
    }

    private SleepTimerStatus BuildStatusLocked(DateTimeOffset now)
    {
        if (_targetUtc is null || _activeCts is null || _activeCts.IsCancellationRequested)
        {
            return new SleepTimerStatus(true, false, 0, 0, null);
        }

        var remaining = (int)Math.Ceiling((_targetUtc.Value - now).TotalSeconds);
        if (remaining <= 0)
        {
            return new SleepTimerStatus(true, false, 0, 0, null);
        }

        return new SleepTimerStatus(
            Ok: true,
            Active: true,
            RemainingSeconds: remaining,
            TotalSeconds: _totalSeconds,
            TargetUtcMs: _targetUtc.Value.ToUnixTimeMilliseconds());
    }

    public static object BuildBroadcastPayload(SleepTimerStatus status) => new
    {
        type = "sleep_timer_status",
        active = status.Active,
        remainingSeconds = status.RemainingSeconds,
        totalSeconds = status.TotalSeconds,
        targetUtcMs = status.TargetUtcMs
    };

    private static void FireBroadcast(Func<object, Task>? broadcaster, SleepTimerStatus status)
    {
        if (broadcaster is null) return;
        _ = Task.Run(async () =>
        {
            try { await broadcaster(BuildBroadcastPayload(status)); } catch { }
        });
    }

    private static async Task PauseActiveMediaAsync(
        BrowserBridgeService? browser,
        InputService input,
        CancellationToken ct)
    {
        bool handledByBrowser = false;
        if (browser is { IsConnected: true })
        {
            try
            {
                var (ok, data, _) = await browser.SendCommandAsync(
                    "player_control",
                    new { action = "pause" },
                    timeoutMs: 2000,
                    ct: ct);

                if (ok)
                {
                    bool acted = !data.HasValue ||
                                 !data.Value.TryGetProperty("acted", out var actedEl) ||
                                 actedEl.ValueKind != System.Text.Json.JsonValueKind.False;
                    handledByBrowser = acted;
                }
            }
            catch { }
        }

        if (!handledByBrowser)
        {
            try { input.SendKeyCombo(new[] { "MEDIA_PLAY_PAUSE" }); } catch { }
        }
    }

    private static void CancelAndDisposeCts(CancellationTokenSource? cts)
    {
        if (cts is null) return;
        try { cts.Cancel(); } catch { }
        try { cts.Dispose(); } catch { }
    }

    public void Dispose()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            _disposed = true;
            cts = _activeCts;
            _activeCts = null;
            _targetUtc = null;
            _totalSeconds = 0;
        }
        CancelAndDisposeCts(cts);
    }
}
