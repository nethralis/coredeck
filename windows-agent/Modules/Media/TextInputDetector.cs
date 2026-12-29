using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Lightweight, event-driven Windows text input detector (zero continuous polling, zero hooks,
/// zero GPU wake, zero extra NuGet packages).
///
/// Triggered once after a touch tap or mouse-up (~100ms delay):
///   - Strict default mode: checks ONLY Win32 GetCursorInfo against system IDC_IBEAM (32513),
///     preventing false keyboard popups when clicking non-text buttons near chat inputs
///     (e.g. model thinking toggle, AI voice button, toolbar icons).
///   - Optional UI Automation / caret fallback helpers remain available for opt-in diagnostics/tests.
/// </summary>
public static class TextInputDetector
{
    public const int DefaultDetectionDelayMs = 100;
    public const int DefaultUiaTimeoutMs = 500;
    public const long MaxLogFileBytes = 256 * 1024;
    public const bool EnableUiAutomationFallbackByDefault = false;

    // Windows UI Automation ControlType IDs (from UIAutomationClient.h)
    public const int UiaComboBoxControlTypeId = 50003;
    public const int UiaEditControlTypeId = 50004;
    public const int UiaDocumentControlTypeId = 50030;

    // Windows UI Automation Property IDs (from UIAutomationClient.h)
    public const int UiaClassNamePropertyId = 30012;
    public const int UiaIsPasswordPropertyId = 30019;
    public const int UiaFrameworkIdPropertyId = 30024;
    public const int UiaIsTextPatternAvailablePropertyId = 30040;
    public const int UiaIsValuePatternAvailablePropertyId = 30043;
    public const int UiaValueIsReadOnlyPropertyId = 30046;
    public const int UiaIsTextEditPatternAvailablePropertyId = 30149;

    private const uint GuiCaretBlinking = 0x00000001;
    private static readonly Guid ClsidCUIAutomation = new("ff48dba4-60ef-4201-aa87-54103eef594e");
    private static readonly object LogLock = new();

    public sealed record TextInputDetectionResult(
        bool IsTextInput,
        string Source,
        int? UiaControlType = null,
        string? ClassName = null,
        string? FrameworkId = null);

    public sealed record UiaElementSnapshot(
        int ControlType,
        bool IsEnabled,
        bool IsPassword,
        bool IsValuePatternAvailable,
        bool? ValueIsReadOnly,
        bool IsTextPatternAvailable,
        bool IsTextEditPatternAvailable,
        string? ClassName = null,
        string? FrameworkId = null);

    /// <summary>
    /// Returns true if the touch action should trigger a post-click text-input detection pass.
    /// </summary>
    public static bool ShouldCheckAfterTouchAction(string? action) =>
        TouchInputService.ShouldCheckTextInputAfterAction(action);

    /// <summary>
    /// Pure evaluation of a Windows UI Automation element snapshot to determine whether it
    /// represents an active editable text input (and avoid false positives on read-only controls
    /// or non-editable browser webpage documents).
    /// </summary>
    public static (bool IsTextInput, string Source) EvaluateUiaElement(UiaElementSnapshot? element)
    {
        if (element is null)
        {
            return (false, "uia_none");
        }

        if (!element.IsEnabled)
        {
            return (false, "uia_disabled");
        }

        if (element.ValueIsReadOnly == true)
        {
            return (false, "uia_readonly");
        }

        if (element.IsPassword)
        {
            return (true, "uia_password");
        }

        switch (element.ControlType)
        {
            case UiaEditControlTypeId:
                return (true, "uia_edit");

            case UiaDocumentControlTypeId:
                if (element.IsTextEditPatternAvailable)
                {
                    return (true, "uia_document_textedit");
                }
                if (element.IsValuePatternAvailable)
                {
                    return (true, "uia_document_value");
                }
                // Non-editable webpage Document (e.g. Chrome/Edge page body)
                return (false, "uia_document_noneditable");

            case UiaComboBoxControlTypeId:
                if (element.IsValuePatternAvailable || element.IsTextEditPatternAvailable)
                {
                    return (true, "uia_combobox_editable");
                }
                return (false, "uia_combobox_noneditable");

            default:
                if (element.IsTextEditPatternAvailable)
                {
                    return (true, "uia_custom_textedit");
                }
                if (element.IsValuePatternAvailable && element.IsTextPatternAvailable)
                {
                    return (true, "uia_custom_textvalue");
                }
                return (false, "uia_non_text");
        }
    }

    /// <summary>
    /// Pure helper to validate whether a Win32 GUITHREADINFO caret represents a live active caret.
    /// </summary>
    public static bool IsActiveCaret(IntPtr hwndCaret, uint guiFlags, int left, int top, int right, int bottom)
    {
        if (hwndCaret == IntPtr.Zero) return false;
        if ((guiFlags & GuiCaretBlinking) != 0) return true;
        return right > left || bottom > top;
    }

    /// <summary>
    /// Zero-overhead Win32 GetGUIThreadInfo check for an active caret on the foreground window's thread.
    /// </summary>
    public static bool HasActiveGuiCaret()
    {
        try
        {
            var fg = GetForegroundWindow();
            if (fg == IntPtr.Zero) return false;

            var threadId = GetWindowThreadProcessId(fg, out _);
            if (threadId == 0) return false;

            var info = new GUITHREADINFO { cbSize = (uint)Marshal.SizeOf<GUITHREADINFO>() };
            if (!GetGUIThreadInfo(threadId, ref info)) return false;

            return IsActiveCaret(
                info.hwndCaret,
                info.flags,
                info.rcCaret.Left,
                info.rcCaret.Top,
                info.rcCaret.Right,
                info.rcCaret.Bottom);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Waits ~100ms after click/tap (mouse up) so target Windows apps settle cursor state,
    /// then checks ONLY Win32 GetCursorInfo against IDC_IBEAM (32513) by default.
    /// UI Automation / caret fallbacks are disabled by default to avoid false positives on
    /// adjacent buttons in chat apps (thinking toggle, voice button, etc.).
    /// Logs every check to %LOCALAPPDATA%\CoreDeck\logs\keyboard_auto.log.
    /// </summary>
    public static Task<TextInputDetectionResult> DetectTextInputAsync(
        CancellationToken ct = default,
        int delayMs = DefaultDetectionDelayMs,
        bool writeLog = true,
        bool allowUiAutomationFallback = EnableUiAutomationFallbackByDefault)
    {
        return DetectTextInputAsync(
            isIBeamProbe: TouchInputService.IsCurrentCursorIBeam,
            uiaProbe: token => InspectUiaFocusedElementAsync(token, DefaultUiaTimeoutMs),
            caretProbe: HasActiveGuiCaret,
            delayMs: delayMs,
            writeLog: writeLog,
            ct: ct,
            logPathOverride: null,
            allowUiAutomationFallback: allowUiAutomationFallback);
    }

    /// <summary>
    /// Testable pipeline entry point allowing injected probes while exercising the exact
    /// async delay, cancellation, strict IDC_IBEAM gating, and logging behavior.
    /// </summary>
    public static async Task<TextInputDetectionResult> DetectTextInputAsync(
        Func<bool> isIBeamProbe,
        Func<CancellationToken, Task<UiaElementSnapshot?>> uiaProbe,
        Func<bool> caretProbe,
        int delayMs,
        bool writeLog,
        CancellationToken ct,
        string? logPathOverride = null,
        bool allowUiAutomationFallback = EnableUiAutomationFallbackByDefault)
    {
        if (delayMs > 0)
        {
            await Task.Delay(delayMs, ct);
        }
        ct.ThrowIfCancellationRequested();

        // Check 1 (Strict primary): Fast Win32 GetCursorInfo against IDC_IBEAM (32513)
        bool isIBeam = false;
        try
        {
            isIBeam = isIBeamProbe();
        }
        catch
        {
            isIBeam = false;
        }

        if (isIBeam)
        {
            var hit = new TextInputDetectionResult(true, "ibeam");
            if (writeLog) AppendDetectionLog(hit, logPathOverride);
            return hit;
        }

        // Strict I-beam mode: stop immediately if cursor is not IDC_IBEAM
        if (!allowUiAutomationFallback)
        {
            var strictMiss = new TextInputDetectionResult(false, "not_ibeam");
            if (writeLog) AppendDetectionLog(strictMiss, logPathOverride);
            return strictMiss;
        }

        // Check 2: Fallback Windows UI Automation (Edit / Document / ComboBox / editable patterns)
        UiaElementSnapshot? snapshot = null;
        try
        {
            snapshot = await uiaProbe(ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            snapshot = null;
        }

        ct.ThrowIfCancellationRequested();

        var (uiaHit, uiaSource) = EvaluateUiaElement(snapshot);
        if (uiaHit)
        {
            var result = new TextInputDetectionResult(
                IsTextInput: true,
                Source: uiaSource,
                UiaControlType: snapshot?.ControlType,
                ClassName: snapshot?.ClassName,
                FrameworkId: snapshot?.FrameworkId);
            if (writeLog) AppendDetectionLog(result, logPathOverride);
            return result;
        }

        // If UIA explicitly confirmed disabled, read-only, or non-editable browser document,
        // respect that verdict instead of letting a caret override it.
        bool uiaExplicitReject = uiaSource is "uia_disabled" or "uia_readonly" or "uia_document_noneditable";
        if (!uiaExplicitReject)
        {
            // Check 3: Zero-overhead Win32 GetGUIThreadInfo (hwndCaret) bonus fallback
            bool hasCaret = false;
            try
            {
                hasCaret = caretProbe();
            }
            catch
            {
                hasCaret = false;
            }

            if (hasCaret)
            {
                var caretHit = new TextInputDetectionResult(
                    IsTextInput: true,
                    Source: "gui_caret",
                    UiaControlType: snapshot?.ControlType,
                    ClassName: snapshot?.ClassName,
                    FrameworkId: snapshot?.FrameworkId);
                if (writeLog) AppendDetectionLog(caretHit, logPathOverride);
                return caretHit;
            }
        }

        var miss = new TextInputDetectionResult(
            IsTextInput: false,
            Source: snapshot is not null ? uiaSource : "none",
            UiaControlType: snapshot?.ControlType,
            ClassName: snapshot?.ClassName,
            FrameworkId: snapshot?.FrameworkId);
        if (writeLog) AppendDetectionLog(miss, logPathOverride);
        return miss;
    }

    /// <summary>
    /// Queries the currently focused element via native Windows UI Automation COM (CUIAutomation)
    /// on an MTA background thread with a bounded timeout so hung foreground apps never stall the agent.
    /// </summary>
    public static Task<UiaElementSnapshot?> InspectUiaFocusedElementAsync(
        CancellationToken ct = default,
        int timeoutMs = DefaultUiaTimeoutMs)
    {
        return RunUiaQueryWithTimeoutAsync(automation =>
        {
            var hr = automation.GetFocusedElement(out var focused);
            if (hr != 0 || focused is null) return null;
            try
            {
                return ReadElementSnapshot(focused);
            }
            finally
            {
                ReleaseComQuietly(focused);
            }
        }, ct, timeoutMs);
    }

    /// <summary>
    /// Queries a specific Win32 window handle (HWND) via native Windows UI Automation COM
    /// (CUIAutomation.ElementFromHandle) using the exact same property-reading code path.
    /// Useful for targeted diagnostics and live unit tests without stealing desktop focus.
    /// </summary>
    public static Task<UiaElementSnapshot?> InspectUiaElementByHandleAsync(
        IntPtr hwnd,
        CancellationToken ct = default,
        int timeoutMs = DefaultUiaTimeoutMs)
    {
        if (hwnd == IntPtr.Zero) return Task.FromResult<UiaElementSnapshot?>(null);

        return RunUiaQueryWithTimeoutAsync(automation =>
        {
            var hr = automation.ElementFromHandle(hwnd, out var element);
            if (hr != 0 || element is null) return null;
            try
            {
                return ReadElementSnapshot(element);
            }
            finally
            {
                ReleaseComQuietly(element);
            }
        }, ct, timeoutMs);
    }

    private static async Task<UiaElementSnapshot?> RunUiaQueryWithTimeoutAsync(
        Func<IUIAutomation, UiaElementSnapshot?> query,
        CancellationToken ct,
        int timeoutMs)
    {
        // Always execute UIA on an MTA threadpool thread (never on an STA UI thread) to prevent
        // reentrancy deadlocks and keep COM interactions isolated and fast.
        var workTask = Task.Run(() =>
        {
            IUIAutomation? automation = null;
            try
            {
                var comType = Type.GetTypeFromCLSID(ClsidCUIAutomation, throwOnError: false);
                if (comType is null) return null;

                automation = Activator.CreateInstance(comType) as IUIAutomation;
                if (automation is null) return null;

                return query(automation);
            }
            catch
            {
                return null;
            }
            finally
            {
                ReleaseComQuietly(automation);
            }
        }, CancellationToken.None);

        try
        {
            var boundedTimeout = Math.Clamp(timeoutMs, 25, 2000);
            return await workTask.WaitAsync(TimeSpan.FromMilliseconds(boundedTimeout), ct);
        }
        catch (TimeoutException)
        {
            return null;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            return null;
        }
    }

    private static UiaElementSnapshot? ReadElementSnapshot(IUIAutomationElement element)
    {
        if (element.get_CurrentControlType(out var controlType) != 0)
        {
            return null;
        }

        bool isEnabled = element.get_CurrentIsEnabled(out var enabledInt) == 0 ? enabledInt != 0 : true;
        bool isPassword = ReadBoolProperty(element, UiaIsPasswordPropertyId) ?? false;
        bool isValuePattern = ReadBoolProperty(element, UiaIsValuePatternAvailablePropertyId) ?? false;
        bool? valueIsReadOnly = isValuePattern ? ReadBoolProperty(element, UiaValueIsReadOnlyPropertyId) : null;
        bool isTextPattern = ReadBoolProperty(element, UiaIsTextPatternAvailablePropertyId) ?? false;
        bool isTextEditPattern = ReadBoolProperty(element, UiaIsTextEditPatternAvailablePropertyId) ?? false;
        string? className = ReadStringProperty(element, UiaClassNamePropertyId);
        string? frameworkId = ReadStringProperty(element, UiaFrameworkIdPropertyId);

        return new UiaElementSnapshot(
            ControlType: controlType,
            IsEnabled: isEnabled,
            IsPassword: isPassword,
            IsValuePatternAvailable: isValuePattern,
            ValueIsReadOnly: valueIsReadOnly,
            IsTextPatternAvailable: isTextPattern,
            IsTextEditPatternAvailable: isTextEditPattern,
            ClassName: className,
            FrameworkId: frameworkId);
    }

    private static bool? ReadBoolProperty(IUIAutomationElement element, int propertyId)
    {
        try
        {
            if (element.GetCurrentPropertyValue(propertyId, out var val) != 0 || val is null)
            {
                return null;
            }
            return val switch
            {
                bool b => b,
                int i => i != 0,
                short s => s != 0,
                _ => null
            };
        }
        catch
        {
            return null;
        }
    }

    private static string? ReadStringProperty(IUIAutomationElement element, int propertyId)
    {
        try
        {
            if (element.GetCurrentPropertyValue(propertyId, out var val) != 0 || val is null)
            {
                return null;
            }
            var str = val as string;
            return string.IsNullOrWhiteSpace(str) ? null : str.Trim();
        }
        catch
        {
            return null;
        }
    }

    private static void ReleaseComQuietly(object? comObj)
    {
        if (comObj is null) return;
        try
        {
            if (Marshal.IsComObject(comObj))
            {
                Marshal.ReleaseComObject(comObj);
            }
        }
        catch
        {
            // Ignore cleanup errors.
        }
    }

    public static string GetDefaultLogPath()
    {
        var dir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CoreDeck",
            "logs");
        return Path.Combine(dir, "keyboard_auto.log");
    }

    /// <summary>
    /// Appends a single-line diagnostic entry to %LOCALAPPDATA%\CoreDeck\logs\keyboard_auto.log
    /// with size capping so logs stay bounded and never disrupt touch/streaming.
    /// Automatically suppressed (zero disk I/O) while a game is active in Gaming Companion Mode.
    /// </summary>
    public static void AppendDetectionLog(TextInputDetectionResult result, string? logPathOverride = null)
    {
        if (GamingCompanionService.ShouldSuppressBackgroundPolling())
        {
            return;
        }

        try
        {
            var logPath = string.IsNullOrWhiteSpace(logPathOverride) ? GetDefaultLogPath() : logPathOverride;
            var dir = Path.GetDirectoryName(logPath);
            if (!string.IsNullOrWhiteSpace(dir))
            {
                Directory.CreateDirectory(dir);
            }

            var ctrlPart = result.UiaControlType.HasValue ? $" ctrl={result.UiaControlType.Value}" : string.Empty;
            var clsPart = !string.IsNullOrWhiteSpace(result.ClassName) ? $" class={result.ClassName}" : string.Empty;
            var fwPart = !string.IsNullOrWhiteSpace(result.FrameworkId) ? $" fw={result.FrameworkId}" : string.Empty;
            var line =
                $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} show={result.IsTextInput} source={result.Source}" +
                $"{ctrlPart}{clsPart}{fwPart}{Environment.NewLine}";

            lock (LogLock)
            {
                if (File.Exists(logPath) && new FileInfo(logPath).Length > MaxLogFileBytes)
                {
                    File.WriteAllText(logPath, string.Empty);
                }
                File.AppendAllText(logPath, line);
            }
        }
        catch
        {
            // Logging must never disrupt touch or WebSocket handling.
        }
    }

    // --- Win32 P/Invoke (GetGUIThreadInfo) ---

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetGUIThreadInfo(uint idThread, ref GUITHREADINFO lpgui);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct GUITHREADINFO
    {
        public uint cbSize;
        public uint flags;
        public IntPtr hwndActive;
        public IntPtr hwndFocus;
        public IntPtr hwndCapture;
        public IntPtr hwndMenuOwner;
        public IntPtr hwndMoveSize;
        public IntPtr hwndCaret;
        public RECT rcCaret;
    }

    // --- Native COM Interop for Windows UI Automation (UIAutomationClient.h exact vtable order) ---

    [ComImport]
    [Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomation
    {
        [PreserveSig] int CompareElements(IntPtr el1, IntPtr el2, out int areSame);
        [PreserveSig] int CompareRuntimeIds(IntPtr runtimeId1, IntPtr runtimeId2, out int areSame);
        [PreserveSig] int GetRootElement([MarshalAs(UnmanagedType.Interface)] out IUIAutomationElement? root);
        [PreserveSig] int ElementFromHandle(IntPtr hwnd, [MarshalAs(UnmanagedType.Interface)] out IUIAutomationElement? element);
        [PreserveSig] int ElementFromPoint(POINT pt, [MarshalAs(UnmanagedType.Interface)] out IUIAutomationElement? element);
        [PreserveSig] int GetFocusedElement([MarshalAs(UnmanagedType.Interface)] out IUIAutomationElement? element);
    }

    [ComImport]
    [Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElement
    {
        [PreserveSig] int SetFocus();
        [PreserveSig] int GetRuntimeId(out IntPtr runtimeId);
        [PreserveSig] int FindFirst(int scope, IntPtr condition, out IntPtr found);
        [PreserveSig] int FindAll(int scope, IntPtr condition, out IntPtr found);
        [PreserveSig] int FindFirstBuildCache(int scope, IntPtr condition, IntPtr cacheRequest, out IntPtr found);
        [PreserveSig] int FindAllBuildCache(int scope, IntPtr condition, IntPtr cacheRequest, out IntPtr found);
        [PreserveSig] int BuildUpdatedCache(IntPtr cacheRequest, out IntPtr updatedElement);
        [PreserveSig] int GetCurrentPropertyValue(int propertyId, [MarshalAs(UnmanagedType.Struct)] out object? retVal);
        [PreserveSig] int GetCurrentPropertyValueEx(int propertyId, int ignoreDefaultValue, [MarshalAs(UnmanagedType.Struct)] out object? retVal);
        [PreserveSig] int GetCachedPropertyValue(int propertyId, [MarshalAs(UnmanagedType.Struct)] out object? retVal);
        [PreserveSig] int GetCachedPropertyValueEx(int propertyId, int ignoreDefaultValue, [MarshalAs(UnmanagedType.Struct)] out object? retVal);
        [PreserveSig] int GetCurrentPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCachedPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCurrentPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object? patternObject);
        [PreserveSig] int GetCachedPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object? patternObject);
        [PreserveSig] int GetCachedParent(out IntPtr parent);
        [PreserveSig] int GetCachedChildren(out IntPtr children);
        [PreserveSig] int get_CurrentProcessId(out int retVal);
        [PreserveSig] int get_CurrentControlType(out int retVal);
        [PreserveSig] int get_CurrentLocalizedControlType([MarshalAs(UnmanagedType.BStr)] out string? retVal);
        [PreserveSig] int get_CurrentName([MarshalAs(UnmanagedType.BStr)] out string? retVal);
        [PreserveSig] int get_CurrentAcceleratorKey([MarshalAs(UnmanagedType.BStr)] out string? retVal);
        [PreserveSig] int get_CurrentAccessKey([MarshalAs(UnmanagedType.BStr)] out string? retVal);
        [PreserveSig] int get_CurrentHasKeyboardFocus(out int retVal);
        [PreserveSig] int get_CurrentIsKeyboardFocusable(out int retVal);
        [PreserveSig] int get_CurrentIsEnabled(out int retVal);
    }
}
