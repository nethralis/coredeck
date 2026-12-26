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
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftDown);
                SendMouseAbsolute(absX, absY, MouseEventfMove | MouseEventfLeftUp);
                break;

            case "right_click":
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
