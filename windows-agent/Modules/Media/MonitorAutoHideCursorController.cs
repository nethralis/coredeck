using System.Drawing;
using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Lightweight Win32 cursor auto-hide controller for Monitor Mode (`/ws/display/stream`).
/// Parks the hardware cursor cleanly at `(bounds.Right - 1, bounds.Bottom - 1)` after 3 seconds
/// of idle without touch/cursor events, strictly without fighting physical mouse movement
/// and strictly D3cold-safe (pure user32.dll GetCursorPos/SetCursorPos, zero GPU/DXGI calls).
/// </summary>
public sealed class MonitorAutoHideCursorController
{
    public static readonly TimeSpan DefaultIdleTimeout = TimeSpan.FromSeconds(3);

    private readonly object _gate = new();
    private readonly Func<(bool Ok, Point Pos)> _getCursorPos;
    private readonly Func<int, int, bool> _setCursorPos;
    private readonly TimeSpan _idleTimeout;

    private bool _enabled;
    private DateTimeOffset _lastActivityUtc;
    private Point? _lastObservedPos;
    private Point? _lastParkedPos;
    private bool _hasParkedSinceLastActivity;

    public MonitorAutoHideCursorController(
        bool enabled = true,
        DateTimeOffset? initialNowUtc = null,
        TimeSpan? idleTimeout = null,
        Func<(bool Ok, Point Pos)>? getCursorPos = null,
        Func<int, int, bool>? setCursorPos = null)
    {
        _enabled = enabled;
        _lastActivityUtc = initialNowUtc ?? DateTimeOffset.UtcNow;
        _idleTimeout = idleTimeout ?? DefaultIdleTimeout;
        _getCursorPos = getCursorPos ?? TryGetWin32CursorPos;
        _setCursorPos = setCursorPos ?? SetCursorPos;
    }

    public bool Enabled
    {
        get { lock (_gate) return _enabled; }
    }

    public void SetEnabled(bool enabled, DateTimeOffset? nowUtc = null)
    {
        lock (_gate)
        {
            _enabled = enabled;
            _lastActivityUtc = nowUtc ?? DateTimeOffset.UtcNow;
            _hasParkedSinceLastActivity = false;
            _lastParkedPos = null;
        }
    }

    /// <summary>
    /// Records remote touch or cursor activity from the phone so the 3-second idle timer resets cleanly.
    /// </summary>
    public void RecordRemoteActivity(DateTimeOffset? nowUtc = null)
    {
        lock (_gate)
        {
            _lastActivityUtc = nowUtc ?? DateTimeOffset.UtcNow;
            _hasParkedSinceLastActivity = false;
            _lastParkedPos = null;
            var (ok, pos) = _getCursorPos();
            if (ok)
            {
                _lastObservedPos = pos;
            }
        }
    }

    /// <summary>
    /// Evaluates whether the cursor has been idle for at least `IdleTimeout` inside `displayBounds`
    /// without physical mouse movement. Returns true if the cursor was parked on this tick.
    /// </summary>
    public bool Tick(Rectangle displayBounds, DateTimeOffset? nowUtc = null)
    {
        if (displayBounds.Width <= 0 || displayBounds.Height <= 0) return false;

        var now = nowUtc ?? DateTimeOffset.UtcNow;
        lock (_gate)
        {
            if (!_enabled)
            {
                _hasParkedSinceLastActivity = false;
                return false;
            }

            var (ok, curPos) = _getCursorPos();
            if (!ok) return false;

            var parkTarget = new Point(displayBounds.Right - 1, displayBounds.Bottom - 1);

            // Detect physical mouse movement (position changed externally and isn't our own park point):
            // immediately reset idle timer so we NEVER fight the user's physical mouse!
            if (_lastObservedPos.HasValue && curPos != _lastObservedPos.Value && curPos != _lastParkedPos)
            {
                _lastObservedPos = curPos;
                _lastActivityUtc = now;
                _hasParkedSinceLastActivity = false;
                _lastParkedPos = null;
                return false;
            }

            _lastObservedPos = curPos;

            // Only park if cursor is currently inside the streamed display bounds
            if (!SecondScreenService.IsPointInsideBounds(curPos.X, curPos.Y, displayBounds))
            {
                return false;
            }

            // Already parked since last activity — do not call SetCursorPos repeatedly
            if (_hasParkedSinceLastActivity)
            {
                return false;
            }

            if (now - _lastActivityUtc < _idleTimeout)
            {
                return false;
            }

            if (curPos == parkTarget)
            {
                _hasParkedSinceLastActivity = true;
                _lastParkedPos = parkTarget;
                return false;
            }

            if (_setCursorPos(parkTarget.X, parkTarget.Y))
            {
                _hasParkedSinceLastActivity = true;
                _lastParkedPos = parkTarget;
                _lastObservedPos = parkTarget;
                return true;
            }

            return false;
        }
    }

    private static (bool Ok, Point Pos) TryGetWin32CursorPos()
    {
        try
        {
            return GetCursorPos(out var pt)
                ? (true, new Point(pt.X, pt.Y))
                : (false, Point.Empty);
        }
        catch
        {
            return (false, Point.Empty);
        }
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetCursorPos(int x, int y);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }
}
