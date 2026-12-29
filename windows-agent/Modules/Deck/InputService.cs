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

    private const uint KeyEventfExtendedKey = 0x0001;
    private const uint KeyEventfKeyUp = 0x0002;
    private const uint KeyEventfUnicode = 0x0004;

    public const int MaxTypeTextLength = 16384;
    public const int DefaultTypeTextBatchChars = 64;
    public const int InterBatchDelayMs = 4;

    private static readonly Dictionary<string, ushort> KeyMap = new(StringComparer.OrdinalIgnoreCase)
    {
        ["CTRL"] = 0x11, ["CONTROL"] = 0x11, ["LCTRL"] = 0xA2, ["RCTRL"] = 0xA3,
        ["SHIFT"] = 0x10, ["LSHIFT"] = 0xA0, ["RSHIFT"] = 0xA1,
        ["ALT"] = 0x12, ["LALT"] = 0xA4, ["RALT"] = 0xA5,
        ["WIN"] = 0x5B, ["LWIN"] = 0x5B, ["RWIN"] = 0x5C, ["META"] = 0x5B, ["SUPER"] = 0x5B,
        ["TAB"] = 0x09,
        ["ENTER"] = 0x0D, ["RETURN"] = 0x0D,
        ["ESC"] = 0x1B, ["ESCAPE"] = 0x1B,
        ["SPACE"] = 0x20, ["SPACEBAR"] = 0x20,
        ["BACKSPACE"] = 0x08, ["BS"] = 0x08, ["BACK"] = 0x08,
        ["DELETE"] = 0x2E, ["DEL"] = 0x2E,
        ["INSERT"] = 0x2D, ["INS"] = 0x2D,
        ["HOME"] = 0x24, ["END"] = 0x23,
        ["PGUP"] = 0x21, ["PAGEUP"] = 0x21, ["PAGE_UP"] = 0x21,
        ["PGDN"] = 0x22, ["PAGEDOWN"] = 0x22, ["PAGE_DOWN"] = 0x22,
        ["UP"] = 0x26, ["ARROW_UP"] = 0x26, ["ARROWUP"] = 0x26,
        ["DOWN"] = 0x28, ["ARROW_DOWN"] = 0x28, ["ARROWDOWN"] = 0x28,
        ["LEFT"] = 0x25, ["ARROW_LEFT"] = 0x25, ["ARROWLEFT"] = 0x25,
        ["RIGHT"] = 0x27, ["ARROW_RIGHT"] = 0x27, ["ARROWRIGHT"] = 0x27,
        ["CAPS"] = 0x14, ["CAPSLOCK"] = 0x14, ["CAPS_LOCK"] = 0x14,
        ["NUMLOCK"] = 0x90, ["NUM_LOCK"] = 0x90,
        ["SCROLLLOCK"] = 0x91, ["SCROLL_LOCK"] = 0x91,
        ["PAUSE"] = 0x13, ["BREAK"] = 0x13,
        ["APPS"] = 0x5D, ["MENU"] = 0x5D, ["CONTEXT"] = 0x5D,
        ["PRINTSCREEN"] = 0x2C, ["PRTSC"] = 0x2C, ["SNAPSHOT"] = 0x2C,

        // OEM punctuation & symbols (fixes slash '/', period '.', comma ',', etc.)
        ["/"] = 0xBF, ["SLASH"] = 0xBF, ["FORWARD_SLASH"] = 0xBF, ["OEM_2"] = 0xBF, ["QUESTION"] = 0xBF, ["?"] = 0xBF,
        ["."] = 0xBE, ["PERIOD"] = 0xBE, ["DOT"] = 0xBE, ["OEM_PERIOD"] = 0xBE,
        [","] = 0xBC, ["COMMA"] = 0xBC, ["OEM_COMMA"] = 0xBC,
        [";"] = 0xBA, ["SEMICOLON"] = 0xBA, ["COLON"] = 0xBA, ["OEM_1"] = 0xBA,
        ["'"] = 0xDE, ["QUOTE"] = 0xDE, ["APOSTROPHE"] = 0xDE, ["OEM_7"] = 0xDE,
        ["`"] = 0xC0, ["BACKTICK"] = 0xC0, ["GRAVE"] = 0xC0, ["TILDE"] = 0xC0, ["OEM_3"] = 0xC0,
        ["["] = 0xDB, ["LBRACKET"] = 0xDB, ["OPEN_BRACKET"] = 0xDB, ["BRACKET_LEFT"] = 0xDB, ["OEM_4"] = 0xDB,
        ["\\"] = 0xDC, ["BACKSLASH"] = 0xDC, ["PIPE"] = 0xDC, ["OEM_5"] = 0xDC,
        ["]"] = 0xDD, ["RBRACKET"] = 0xDD, ["CLOSE_BRACKET"] = 0xDD, ["BRACKET_RIGHT"] = 0xDD, ["OEM_6"] = 0xDD,
        ["PLUS"] = 0xBB, ["+"] = 0xBB, ["OEM_PLUS"] = 0xBB, ["EQUAL"] = 0xBB, ["EQUALS"] = 0xBB, ["="] = 0xBB,
        ["MINUS"] = 0xBD, ["-"] = 0xBD, ["DASH"] = 0xBD, ["HYPHEN"] = 0xBD, ["OEM_MINUS"] = 0xBD,

        // Browser & Media keys
        ["BROWSER_BACK"] = 0xA6, ["BROWSER_FORWARD"] = 0xA7, ["BROWSER_REFRESH"] = 0xA8,
        ["BROWSER_STOP"] = 0xA9, ["BROWSER_SEARCH"] = 0xAA, ["BROWSER_HOME"] = 0xAC,
        ["VOLUME_MUTE"] = 0xAD, ["MUTE"] = 0xAD,
        ["VOLUME_DOWN"] = 0xAE, ["VOL_DOWN"] = 0xAE,
        ["VOLUME_UP"] = 0xAF, ["VOL_UP"] = 0xAF,
        ["MEDIA_NEXT"] = 0xB0, ["NEXT_TRACK"] = 0xB0,
        ["MEDIA_PREV"] = 0xB1, ["PREV_TRACK"] = 0xB1,
        ["MEDIA_STOP"] = 0xB2, ["STOP_MEDIA"] = 0xB2,
        ["MEDIA_PLAY_PAUSE"] = 0xB3, ["PLAY_PAUSE"] = 0xB3,

        // Numpad
        ["NUMPAD0"] = 0x60, ["NUM0"] = 0x60,
        ["NUMPAD1"] = 0x61, ["NUM1"] = 0x61,
        ["NUMPAD2"] = 0x62, ["NUM2"] = 0x62,
        ["NUMPAD3"] = 0x63, ["NUM3"] = 0x63,
        ["NUMPAD4"] = 0x64, ["NUM4"] = 0x64,
        ["NUMPAD5"] = 0x65, ["NUM5"] = 0x65,
        ["NUMPAD6"] = 0x66, ["NUM6"] = 0x66,
        ["NUMPAD7"] = 0x67, ["NUM7"] = 0x67,
        ["NUMPAD8"] = 0x68, ["NUM8"] = 0x68,
        ["NUMPAD9"] = 0x69, ["NUM9"] = 0x69,
        ["MULTIPLY"] = 0x6A, ["NUMPAD_MULTIPLY"] = 0x6A,
        ["ADD"] = 0x6B, ["NUMPAD_ADD"] = 0x6B,
        ["SUBTRACT"] = 0x6D, ["NUMPAD_SUBTRACT"] = 0x6D,
        ["DECIMAL"] = 0x6E, ["NUMPAD_DECIMAL"] = 0x6E,
        ["DIVIDE"] = 0x6F, ["NUMPAD_DIVIDE"] = 0x6F,

        // Function keys F1-F24
        ["F1"] = 0x70, ["F2"] = 0x71, ["F3"] = 0x72, ["F4"] = 0x73,
        ["F5"] = 0x74, ["F6"] = 0x75, ["F7"] = 0x76, ["F8"] = 0x77,
        ["F9"] = 0x78, ["F10"] = 0x79, ["F11"] = 0x7A, ["F12"] = 0x7B,
        ["F13"] = 0x7C, ["F14"] = 0x7D, ["F15"] = 0x7E, ["F16"] = 0x7F,
        ["F17"] = 0x80, ["F18"] = 0x81, ["F19"] = 0x82, ["F20"] = 0x83,
        ["F21"] = 0x84, ["F22"] = 0x85, ["F23"] = 0x86, ["F24"] = 0x87,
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
    /// Returns true for Win32 extended keys (arrows, navigation cluster, media/volume/browser keys,
    /// right Ctrl/Alt, Win keys, PrintScreen) that require KEYEVENTF_EXTENDEDKEY in SendInput so
    /// media players and full-screen apps reliably process synthetic key presses.
    /// </summary>
    public static bool IsExtendedVirtualKey(ushort vk) => vk switch
    {
        0x21 or 0x22 or 0x23 or 0x24 => true, // PGUP, PGDN, END, HOME
        0x25 or 0x26 or 0x27 or 0x28 => true, // LEFT, UP, RIGHT, DOWN
        0x2C or 0x2D or 0x2E => true,         // PRINTSCREEN, INSERT, DELETE
        0x5B or 0x5C or 0x5D => true,         // LWIN, RWIN, APPS
        0xA3 or 0xA5 => true,                 // RCTRL, RALT
        >= 0xA6 and <= 0xB3 => true,          // BROWSER_*, VOLUME_*, MEDIA_*
        0x6F => true,                         // NUMPAD_DIVIDE
        _ => false
    };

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
            uint ext = IsExtendedVirtualKey(vk) ? KeyEventfExtendedKey : 0u;
            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wVk = vk, dwFlags = ext } }
            });
        }

        for (int i = vks.Count - 1; i >= 0; i--)
        {
            uint ext = IsExtendedVirtualKey(vks[i]) ? KeyEventfExtendedKey : 0u;
            inputs.Add(new INPUT
            {
                type = InputKeyboard,
                u = new InputUnion { ki = new KEYBDINPUT { wVk = vks[i], dwFlags = ext | KeyEventfKeyUp } }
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
        uint ext = IsExtendedVirtualKey(vk) ? KeyEventfExtendedKey : 0u;
        var input = new INPUT
        {
            type = InputKeyboard,
            u = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = vk,
                    dwFlags = keyDown ? ext : (ext | KeyEventfKeyUp)
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
        return true;
    }

    /// <summary>
    /// Normalizes line endings, caps safely at <paramref name="maxTotalLength"/> without cutting
    /// surrogate pairs, and splits text into small Win32 SendInput-safe batches.
    /// </summary>
    public static IReadOnlyList<string> SplitTextIntoSafeBatches(
        string? text,
        int maxTotalLength = MaxTypeTextLength,
        int maxBatchChars = DefaultTypeTextBatchChars)
    {
        if (string.IsNullOrEmpty(text)) return Array.Empty<string>();

        int safeCap = Math.Max(1, maxTotalLength);
        int safeBatch = Math.Max(2, maxBatchChars);

        // Normalize CRLF and stray CR into LF cleanly so every newline becomes one Enter press.
        var normalized = text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        if (normalized.Length > safeCap)
        {
            int cut = safeCap;
            if (cut > 0 && char.IsHighSurrogate(normalized[cut - 1]))
            {
                cut--;
            }
            normalized = normalized[..cut];
        }

        if (normalized.Length == 0) return Array.Empty<string>();

        var batches = new List<string>((normalized.Length + safeBatch - 1) / safeBatch);
        int offset = 0;
        while (offset < normalized.Length)
        {
            int len = Math.Min(safeBatch, normalized.Length - offset);
            // Never split a UTF-16 surrogate pair across two SendInput batches
            if (offset + len < normalized.Length &&
                len > 1 &&
                char.IsHighSurrogate(normalized[offset + len - 1]) &&
                char.IsLowSurrogate(normalized[offset + len]))
            {
                len--;
            }

            batches.Add(normalized.Substring(offset, len));
            offset += len;
        }

        return batches;
    }

    public static void TypeTextWithDispatcher(
        string? text,
        Action<string> batchDispatcher,
        Action<int>? delayAction = null,
        int maxTotalLength = MaxTypeTextLength,
        int maxBatchChars = DefaultTypeTextBatchChars,
        int interBatchDelayMs = InterBatchDelayMs)
    {
        var batches = SplitTextIntoSafeBatches(text, maxTotalLength, maxBatchChars);
        for (int i = 0; i < batches.Count; i++)
        {
            batchDispatcher(batches[i]);
            if (i + 1 < batches.Count && interBatchDelayMs > 0)
            {
                (delayAction ?? Thread.Sleep)(interBatchDelayMs);
            }
        }
    }

    public void TypeText(string text)
    {
        if (string.IsNullOrEmpty(text)) return;
        TypeTextWithDispatcher(text, SendTextBatch, Thread.Sleep);
    }

    private void SendTextBatch(string batch)
    {
        if (string.IsNullOrEmpty(batch)) return;
        var inputs = new List<INPUT>(batch.Length * 2);

        foreach (var ch in batch)
        {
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
