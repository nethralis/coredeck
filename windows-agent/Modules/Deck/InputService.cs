using System.Diagnostics;
using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Deck;

/// <summary>
/// Pure Win32 SendInput service for Touchpad, Remote Keyboard, and Shortcut Pad.
/// Uses zero global hooks (no SetWindowsHookEx / GetAsyncKeyState) to avoid Windows Defender false positives.
/// </summary>
public sealed class InputService
{
    private const uint InputMouse = 0;
    private const uint InputKeyboard = 1;

    private const uint MouseEventfMove = 0x0001;
    private const uint MouseEventfLeftDown = 0x0002;
    private const uint MouseEventfLeftUp = 0x0004;
    private const uint MouseEventfRightDown = 0x0008;
    private const uint MouseEventfRightUp = 0x0010;
    private const uint MouseEventfMiddleDown = 0x0020;
    private const uint MouseEventfMiddleUp = 0x0040;
    private const uint MouseEventfWheel = 0x0800;
    private const uint MouseEventfHWheel = 0x1000;

    private const uint KeyEventfKeyUp = 0x0002;
    private const uint KeyEventfUnicode = 0x0004;

    private static readonly Dictionary<string, ushort> KeyMap = new(StringComparer.OrdinalIgnoreCase)
    {
        ["CTRL"] = 0x11, ["CONTROL"] = 0x11,
        ["SHIFT"] = 0x10,
        ["ALT"] = 0x12,
        ["WIN"] = 0x5B, ["LWIN"] = 0x5B,
        ["TAB"] = 0x09,
        ["ENTER"] = 0x0D, ["RETURN"] = 0x0D,
        ["ESC"] = 0x1B, ["ESCAPE"] = 0x1B,
        ["SPACE"] = 0x20,
        ["BACKSPACE"] = 0x08, ["BS"] = 0x08,
        ["DELETE"] = 0x2E, ["DEL"] = 0x2E,
        ["HOME"] = 0x24, ["END"] = 0x23,
        ["PGUP"] = 0x21, ["PGDN"] = 0x22,
        ["UP"] = 0x26, ["DOWN"] = 0x28, ["LEFT"] = 0x25, ["RIGHT"] = 0x27,
        ["PLUS"] = 0xBB, ["+"] = 0xBB, ["OEM_PLUS"] = 0xBB, ["EQUAL"] = 0xBB, ["="] = 0xBB,
        ["MINUS"] = 0xBD, ["-"] = 0xBD, ["OEM_MINUS"] = 0xBD,
        ["PRINTSCREEN"] = 0x2C,
        ["VOLUME_MUTE"] = 0xAD,
        ["VOLUME_DOWN"] = 0xAE,
        ["VOLUME_UP"] = 0xAF,
        ["MEDIA_NEXT"] = 0xB0,
        ["MEDIA_PREV"] = 0xB1,
        ["MEDIA_STOP"] = 0xB2,
        ["MEDIA_PLAY_PAUSE"] = 0xB3,
        ["F1"] = 0x70, ["F2"] = 0x71, ["F3"] = 0x72, ["F4"] = 0x73,
        ["F5"] = 0x74, ["F6"] = 0x75, ["F7"] = 0x76, ["F8"] = 0x77,
        ["F9"] = 0x78, ["F10"] = 0x79, ["F11"] = 0x7A, ["F12"] = 0x7B,
    };

    public static bool TryResolveVirtualKey(string keyName, out ushort vk)
    {
        vk = 0;
        if (string.IsNullOrWhiteSpace(keyName)) return false;
        var k = keyName.Trim();

        if (KeyMap.TryGetValue(k, out vk)) return true;

        if (k.Length == 1)
        {
            var c = char.ToUpperInvariant(k[0]);
            if (c is >= 'A' and <= 'Z' or >= '0' and <= '9')
            {
                vk = c;
                return true;
            }
        }

        return false;
    }

    public void MoveCursor(int dx, int dy)
    {
        if (dx == 0 && dy == 0) return;
        var input = new INPUT
        {
            type = InputMouse,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = Math.Clamp(dx, -200, 200),
                    dy = Math.Clamp(dy, -200, 200),
                    dwFlags = MouseEventfMove
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    public void MouseClick(string button = "left", bool doubleClick = false)
    {
        var (down, up) = (button ?? "left").Trim().ToLowerInvariant() switch
        {
            "right" => (MouseEventfRightDown, MouseEventfRightUp),
            "middle" => (MouseEventfMiddleDown, MouseEventfMiddleUp),
            _ => (MouseEventfLeftDown, MouseEventfLeftUp)
        };

        var clicks = doubleClick ? 2 : 1;
        for (int i = 0; i < clicks; i++)
        {
            var inputs = new[]
            {
                new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = down } } },
                new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dwFlags = up } } }
            };
            SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());
        }
    }

    public void MouseScroll(int dy, int dx = 0)
    {
        var list = new List<INPUT>(2);
        if (dy != 0)
        {
            list.Add(new INPUT
            {
                type = InputMouse,
                u = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = unchecked((uint)Math.Clamp(dy, -2400, 2400)),
                        dwFlags = MouseEventfWheel
                    }
                }
            });
        }
        if (dx != 0)
        {
            list.Add(new INPUT
            {
                type = InputMouse,
                u = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = unchecked((uint)Math.Clamp(dx, -2400, 2400)),
                        dwFlags = MouseEventfHWheel
                    }
                }
            });
        }

        if (list.Count > 0)
        {
            SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf<INPUT>());
        }
    }

    /// <summary>
    /// Detects the Windows Snipping Tool hotkey (WIN+SHIFT+S).
    /// </summary>
    public static bool IsSnipToolCombo(IReadOnlyList<string> keys)
    {
        if (keys.Count != 3) return false;
        bool hasWin = false, hasShift = false, hasS = false;
        foreach (var raw in keys)
        {
            var k = (raw ?? string.Empty).Trim().ToUpperInvariant();
            if (k is "WIN" or "LWIN") hasWin = true;
            else if (k == "SHIFT") hasShift = true;
            else if (k == "S") hasS = true;
        }
        return hasWin && hasShift && hasS;
    }

    /// <summary>
    /// Emits a tiny +1px / -1px relative MOUSEEVENTF_MOVE pair so Windows restores the visible
    /// hardware cursor (e.g. Snipping Tool crosshair) after touch-only input hid the pointer.
    /// </summary>
    public void WakeCursorPointer()
    {
        var inputs = new[]
        {
            new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dx = 1, dy = 0, dwFlags = MouseEventfMove } } },
            new INPUT { type = InputMouse, u = new InputUnion { mi = new MOUSEINPUT { dx = -1, dy = 0, dwFlags = MouseEventfMove } } }
        };
        SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());
    }

    /// <summary>
    /// Closes ONLY the active tab (Ctrl+W) — never closes the entire application window.
    /// </summary>
    public bool SendCloseTab() => SendKeyCombo(new[] { "CTRL", "W" });

    public bool SendKeyCombo(IReadOnlyList<string> keys)
    {
        if (keys.Count == 0 || keys.Count > 5) return false;

        var vks = new List<ushort>(keys.Count);
        foreach (var k in keys)
        {
            if (!TryResolveVirtualKey(k, out var vk)) return false;
            vks.Add(vk);
        }

        var inputs = new List<INPUT>(vks.Count * 2);
        foreach (var vk in vks)
        {
            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wVk = vk } }
            });
        }

        for (int i = vks.Count - 1; i >= 0; i--)
        {
            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wVk = vks[i], dwFlags = KeyEventfKeyUp } }
            });
        }

        SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf<INPUT>());

        // When triggering Snip Tool (Win+Shift+S), wake the mouse cursor ~180ms later so Windows
        // unhides the crosshair cursor even if the last input on the PC was touch.
        if (IsSnipToolCombo(keys))
        {
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(180);
                    WakeCursorPointer();
                }
                catch { }
            });
        }

        return true;
    }

    public bool SendKeyState(string keyName, bool keyDown)
    {
        if (!TryResolveVirtualKey(keyName, out var vk)) return false;
        var input = new INPUT
        {
            type = InputKeyboard,
            u = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = vk,
                    dwFlags = keyDown ? 0u : KeyEventfKeyUp
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
        return true;
    }

    public void TypeText(string text)
    {
        if (string.IsNullOrEmpty(text)) return;
        var capped = text.Length > 256 ? text[..256] : text;
        var inputs = new List<INPUT>(capped.Length * 2);

        foreach (var ch in capped)
        {
            if (ch == '\r') continue;
            if (ch == '\n')
            {
                inputs.Add(new INPUT { type = InputKeyboard, u = new InputUnion { ki = new KEYBDINPUT { wVk = 0x0D } } });
                inputs.Add(new INPUT { type = InputKeyboard, u = new InputUnion { ki = new KEYBDINPUT { wVk = 0x0D, dwFlags = KeyEventfKeyUp } } });
                continue;
            }

            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wScan = ch, dwFlags = KeyEventfUnicode } }
            });
            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wScan = ch, dwFlags = KeyEventfUnicode | KeyEventfKeyUp } }
            });
        }

        if (inputs.Count > 0)
        {
            SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf<INPUT>());
        }
    }

    public static bool TryOpenSafeUrl(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return false;
        if (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp) return false;

        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = uri.ToString(),
                UseShellExecute = true
            });
            return true;
        }
        catch
        {
            return false;
        }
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
        [FieldOffset(0)] public KEYBDINPUT ki;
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

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }
}
