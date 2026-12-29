using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Maps normalized [0..1] touch coordinates on a specific target display (including negative/secondary
/// virtual monitor coordinates) into Win32 SendInput MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK events.
/// </summary>
public sealed class TouchInputService
{
    private const uint InputMouse = 0;
    private const uint MouseEventfMove = 0x0001;
    private const uint MouseEventfLeftDown = 0x0002;
    private const uint MouseEventfLeftUp = 0x0004;
    private const uint MouseEventfRightDown = 0x0008;
    private const uint MouseEventfRightUp = 0x0010;
    private const uint MouseEventfWheel = 0x0800;
    private const uint MouseEventfHWheel = 0x1000;
    private const uint MouseEventfVirtualDesk = 0x4000;
    private const uint MouseEventfAbsolute = 0x8000;
    private const uint CursorShowing = 0x00000001;
    private static readonly IntPtr IdcIBeam = new(32513);

    /// <summary>
    /// Pure helper to check whether a Win32 CURSORINFO handle matches the system IDC_IBEAM text cursor.
    /// </summary>
    public static bool IsIBeamCursorHandle(IntPtr currentCursor, IntPtr systemIBeamHandle, uint flags)
    {
        return (flags & CursorShowing) != 0 &&
               currentCursor != IntPtr.Zero &&
               systemIBeamHandle != IntPtr.Zero &&
               currentCursor == systemIBeamHandle;
    }

    /// <summary>
    /// Returns true for touch actions that end a click/tap interaction and should trigger
    /// an event-driven text-input check to auto-show the Android soft keyboard.
    /// </summary>
    public static bool ShouldCheckTextInputAfterAction(string? action)
    {
        if (string.IsNullOrWhiteSpace(action)) return false;
        var normalized = action.Trim();
        return string.Equals(normalized, "tap", StringComparison.OrdinalIgnoreCase) ||
               string.Equals(normalized, "up", StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>
    /// Event-driven Win32 GetCursorInfo check (zero polling / zero hooks) to detect if Windows
    /// is currently displaying the standard I-beam text input cursor (IDC_IBEAM).
    /// </summary>
    public static bool IsCurrentCursorIBeam()
    {
        try
        {
            var pci = new CURSORINFO { cbSize = Marshal.SizeOf<CURSORINFO>() };
            if (!GetCursorInfo(ref pci)) return false;
            var iBeamHandle = LoadCursor(IntPtr.Zero, IdcIBeam);
            return IsIBeamCursorHandle(pci.hCursor, iBeamHandle, pci.flags);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Computes Win32 virtual desktop absolute coordinates (0..65535) for a normalized touch point
    /// within targetBounds inside the overall virtualScreen bounds.
    /// </summary>
    public static (int AbsX, int AbsY) MapNormalizedToVirtualDesktop(
        double normX,
        double normY,
        Rectangle targetBounds,
        Rectangle virtualScreen)
    {
        var cx = Math.Clamp(normX, 0.0, 1.0);
        var cy = Math.Clamp(normY, 0.0, 1.0);

        var pxX = targetBounds.Left + cx * Math.Max(1, targetBounds.Width - 1);
        var pxY = targetBounds.Top + cy * Math.Max(1, targetBounds.Height - 1);

        var vWidth = Math.Max(1, virtualScreen.Width - 1);
        var vHeight = Math.Max(1, virtualScreen.Height - 1);

        var absX = (int)Math.Round((pxX - virtualScreen.Left) * 65535.0 / vWidth);
        var absY = (int)Math.Round((pxY - virtualScreen.Top) * 65535.0 / vHeight);

        return (Math.Clamp(absX, 0, 65535), Math.Clamp(absY, 0, 65535));
    }

    public void InjectTouch(int displayIndex, string action, double normX, double normY, int scrollDy = 0, int scrollDx = 0)
    {
        var screens = Screen.AllScreens;
        if (screens.Length == 0) return;

        var idx = Math.Clamp(displayIndex, 0, screens.Length - 1);
        var target = screens[idx].Bounds;
        var virtualBounds = SystemInformation.VirtualScreen;
        var (absX, absY) = MapNormalizedToVirtualDesktop(normX, normY, target, virtualBounds);

        var normalizedAction = (action ?? string.Empty).Trim().ToLowerInvariant();
        switch (normalizedAction)
        {
            case "down":
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftDown);
                break;

            case "move":
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                break;

            case "up":
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftUp);
                break;

            case "tap":
                // Deliver hover/WM_SETCURSOR at the target coordinates first so modern apps
                // (Chrome/Edge/Electron/WinUI) update cursor shape cleanly on single-tap.
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftDown);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftUp);
                break;

            case "double_click":
            case "double_tap":
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftDown);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftUp);
                Thread.Sleep(55);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftDown);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftUp);
                break;

            case "hover":
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                break;

            case "right_click":
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfRightDown);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfRightUp);
                break;

            case "scroll":
                SendMouseAbsolute(absX, absY, MouseEventfMove);
                var wheels = new List<INPUT>(2);
                if (scrollDy != 0)
                {
                    wheels.Add(new INPUT
                    {
                        type = InputMouse,
                        u = new InputUnion
                        {
                            mi = new MOUSEINPUT
                            {
                                mouseData = unchecked((uint)Math.Clamp(scrollDy, -600, 600)),
                                dwFlags = MouseEventfWheel
                            }
                        }
                    });
                }
                if (scrollDx != 0)
                {
                    wheels.Add(new INPUT
                    {
                        type = InputMouse,
                        u = new InputUnion
                        {
                            mi = new MOUSEINPUT
                            {
                                mouseData = unchecked((uint)Math.Clamp(scrollDx, -600, 600)),
                                dwFlags = MouseEventfHWheel
                            }
                        }
                    });
                }
                if (wheels.Count > 0)
                {
                    SendInput((uint)wheels.Count, wheels.ToArray(), Marshal.SizeOf<INPUT>());
                }
                break;
        }
    }

    /// <summary>
    /// Smoothly performs an interpolated Win32 SendInput click-and-drag between two normalized
    /// [0..1] screen coordinates (used for IDLIX / Netflix transform carousels & desktop drag).
    /// </summary>
    public async Task DragNormalizedAsync(
        int displayIndex,
        double startX,
        double startY,
        double endX,
        double endY,
        int durationMs = 260,
        CancellationToken ct = default)
    {
        var screens = Screen.AllScreens;
        if (screens.Length == 0) return;

        var idx = Math.Clamp(displayIndex, 0, screens.Length - 1);
        var target = screens[idx].Bounds;
        var virtualBounds = SystemInformation.VirtualScreen;

        var sx = Math.Clamp(startX, 0.0, 1.0);
        var sy = Math.Clamp(startY, 0.0, 1.0);
        var ex = Math.Clamp(endX, 0.0, 1.0);
        var ey = Math.Clamp(endY, 0.0, 1.0);

        var (absSx, absSy) = MapNormalizedToVirtualDesktop(sx, sy, target, virtualBounds);
        SendMouseAbsolute(absSx, absSy, MouseEventfMove);
        await Task.Delay(20, ct);
        SendMouseAbsolute(absSx, absSy, MouseEventfMove | MouseEventfLeftDown);

        const int steps = 12;
        var stepDelay = Math.Max(8, Math.Clamp(durationMs, 100, 900) / steps);
        for (int i = 1; i <= steps; i++)
        {
            ct.ThrowIfCancellationRequested();
            // Ease-out cubic for natural carousel momentum
            var rawT = (double)i / steps;
            var easedT = 1.0 - Math.Pow(1.0 - rawT, 3.0);
            var nx = sx + (ex - sx) * easedT;
            var ny = sy + (ey - sy) * easedT;
            var (ax, ay) = MapNormalizedToVirtualDesktop(nx, ny, target, virtualBounds);
            SendMouseAbsolute(ax, ay, MouseEventfMove);
            await Task.Delay(stepDelay, ct);
        }

        var (absEx, absEy) = MapNormalizedToVirtualDesktop(ex, ey, target, virtualBounds);
        SendMouseAbsolute(absEx, absEy, MouseEventfMove | MouseEventfLeftUp);
    }

    public void InjectRelativeCursor(string action, int dx = 0, int dy = 0)
    {
        var normalized = (action ?? string.Empty).Trim().ToLowerInvariant();
        switch (normalized)
        {
            case "move":
                if (dx == 0 && dy == 0) return;
                SendMouseRelative(Math.Clamp(dx, -250, 250), Math.Clamp(dy, -250, 250), MouseEventfMove);
                break;

            case "click":
            case "left_click":
            case "tap":
                SendInput(2, new[]
                {
                    new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = MouseEventfLeftDown } } },
                    new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = MouseEventfLeftUp } } }
                }, Marshal.SizeOf<INPUT>());
                break;

            case "right_click":
                SendInput(2, new[]
                {
                    new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = MouseEventfRightDown } } },
                    new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = MouseEventfRightUp } } }
                }, Marshal.SizeOf<INPUT>());
                break;

            case "down":
                SendMouseRelative(0, 0, MouseEventfLeftDown);
                break;

            case "up":
                SendMouseRelative(0, 0, MouseEventfLeftUp);
                break;

            case "scroll":
                var wheels = new List<INPUT>(2);
                if (dy != 0)
                {
                    wheels.Add(new INPUT
                    {
                        type = InputMouse,
                        u = new InputUnion
                        {
                            mi = new MOUSEINPUT
                            {
                                mouseData = unchecked((uint)Math.Clamp(dy, -600, 600)),
                                dwFlags = MouseEventfWheel
                            }
                        }
                    });
                }
                if (dx != 0)
                {
                    wheels.Add(new INPUT
                    {
                        type = InputMouse,
                        u = new InputUnion
                        {
                            mi = new MOUSEINPUT
                            {
                                mouseData = unchecked((uint)Math.Clamp(dx, -600, 600)),
                                dwFlags = MouseEventfHWheel
                            }
                        }
                    });
                }
                if (wheels.Count > 0)
                {
                    SendInput((uint)wheels.Count, wheels.ToArray(), Marshal.SizeOf<INPUT>());
                }
                break;
        }
    }

    private static void SendMouseRelative(int dx, int dy, uint flags)
    {
        var input = new INPUT
        {
            type = InputMouse,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = dx,
                    dy = dy,
                    dwFlags = flags
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    private static void SendMouseAbsolute(int absX, int absY, uint flags)
    {
        var input = new INPUT
        {
            type = InputMouse,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = absX,
                    dy = absY,
                    dwFlags = flags | MouseEventfAbsolute | MouseEventfVirtualDesk
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetCursorInfo(ref CURSORINFO pci);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr LoadCursor(IntPtr hInstance, IntPtr lpCursorName);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CURSORINFO
    {
        public int cbSize;
        public uint flags;
        public IntPtr hCursor;
        public POINT ptScreenPos;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion u;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }
}
