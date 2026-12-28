using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record DesktopActiveContextSummary(
    string ProcessName,
    string WindowTitle,
    string? FocusedElementName,
    bool IsBrowser,
    int ControlCount,
    long Hwnd = 0,
    string? AppName = null);

public sealed record DesktopUiControlItem(
    int Index,
    string Name,
    string ControlType,
    double X,
    double Y,
    int ScreenX = 0,
    int ScreenY = 0);

public sealed record DesktopUiClickResult(
    bool Ok,
    bool Found,
    string? ControlName,
    string? ControlType,
    double X,
    double Y,
    string Message);

/// <summary>
/// Lightweight, zero-NuGet Windows UI Automation COM service (~10ms, 0 Vision tokens, D3cold-safe).
/// Inspects foreground window controls (browsers, Electron apps like Antigravity/Discord/Spotify/Refryt,
/// Explorer, native Win32/WinUI apps) and clicks matched controls via TouchInputService / SendInput.
/// Instantiates CUIAutomation strictly on demand so idle CPU/GPU stays at 0%.
/// </summary>
public sealed class DesktopUiAutomationService
{
    private const int UiaButtonControlTypeId = 50000;
    private const int UiaCheckBoxControlTypeId = 50002;
    private const int UiaComboBoxControlTypeId = 50003;
    private const int UiaEditControlTypeId = 50004;
    private const int UiaHyperlinkControlTypeId = 50005;
    private const int UiaListItemControlTypeId = 50007;
    private const int UiaMenuItemControlTypeId = 50011;
    private const int UiaRadioButtonControlTypeId = 50013;
    private const int UiaSliderControlTypeId = 50015;
    private const int UiaTabItemControlTypeId = 50019;
    private const int UiaTreeItemControlTypeId = 50024;
    private const int UiaSplitButtonControlTypeId = 50031;

    private static readonly string[] KnownBrowserTokens =
    {
        "helium", "chrome", "msedge", "edge", "brave", "firefox", "opera", "vivaldi", "arc"
    };

    private static readonly Regex HiddenActiveContextLineRegex = new(
        @"\[Active:\s*[^\]]*\]\s*",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex WhitespaceRegex = new(@"\s+", RegexOptions.Compiled);

    private readonly WindowManagerService _windows;
    private readonly TouchInputService _touch;
    private readonly object _uiaGate = new();
    private IUIAutomation? _uia;

    public DesktopUiAutomationService(
        WindowManagerService? windows = null,
        TouchInputService? touch = null)
    {
        _windows = windows ?? new WindowManagerService();
        _touch = touch ?? new TouchInputService();
    }

    public static bool IsBrowserProcessOrTitle(string? processName, string? appName, string? windowTitle)
    {
        var combined = $"{processName} {appName} {windowTitle}".ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(combined)) return false;
        foreach (var token in KnownBrowserTokens)
        {
            if (combined.Contains(token, StringComparison.Ordinal)) return true;
        }
        return false;
    }

    /// <summary>
    /// Formats the hidden internal active context line injected strictly into LLM prompts:
    /// `[Active: app=... | tab=... | title=...]`
    /// Never echo this string into visible user/assistant chat bubbles.
    /// </summary>
    public static string FormatHiddenActiveContext(
        string? appName,
        string? tabLabel,
        string? windowTitle,
        string? focusedElementName = null)
    {
        var app = CleanSingleLine(appName, 48);
        var tab = CleanSingleLine(tabLabel, 96);
        var title = CleanSingleLine(windowTitle, 110);
        var focus = CleanSingleLine(focusedElementName, 64);

        var parts = new List<string>(4);
        if (!string.IsNullOrEmpty(app)) parts.Add($"app={app}");
        if (!string.IsNullOrEmpty(tab)) parts.Add($"tab={tab}");
        if (!string.IsNullOrEmpty(title)) parts.Add($"title={title}");
        if (!string.IsNullOrEmpty(focus) &&
            !string.Equals(focus, title, StringComparison.OrdinalIgnoreCase))
        {
            parts.Add($"focus={focus}");
        }

        if (parts.Count == 0) return string.Empty;
        return $"[Active: {string.Join(" | ", parts)}]";
    }

    /// <summary>
    /// Strips any accidental `[Active: ...]` internal context line from visible assistant text.
    /// </summary>
    public static string StripHiddenActiveContext(string? text)
    {
        if (string.IsNullOrEmpty(text)) return string.Empty;
        return HiddenActiveContextLineRegex.Replace(text, string.Empty);
    }

    public string BuildHiddenActiveContextLine(
        ForegroundWindowMeta? fgOverride = null,
        string? browserTabTitle = null,
        string? browserTabUrl = null)
    {
        var summary = GetActiveContextSummary(fgOverride, maxNodesForCount: 0);
        var app = !string.IsNullOrWhiteSpace(summary.AppName) ? summary.AppName : summary.ProcessName;
        var tab = !string.IsNullOrWhiteSpace(browserTabTitle)
            ? browserTabTitle
            : (!string.IsNullOrWhiteSpace(browserTabUrl) ? browserTabUrl : (summary.IsBrowser ? summary.WindowTitle : null));
        return FormatHiddenActiveContext(app, tab, summary.WindowTitle, summary.FocusedElementName);
    }

    public DesktopActiveContextSummary GetActiveContextSummary(
        ForegroundWindowMeta? fgOverride = null,
        int maxNodesForCount = 60)
    {
        var fg = fgOverride ?? _windows.GetForegroundWindowMeta();
        var isBrowser = IsBrowserProcessOrTitle(fg.ProcessName, fg.AppName, fg.Title);
        string? focusedName = null;
        int controlCount = 0;

        try
        {
            var uia = GetOrCreateUia();
            if (uia is not null)
            {
                if (uia.GetFocusedElement(out var focused) == 0 && focused is not null)
                {
                    try
                    {
                        if (focused.get_CurrentName(out var rawName) == 0 && !string.IsNullOrWhiteSpace(rawName))
                        {
                            focusedName = CleanSingleLine(rawName, 80);
                        }
                    }
                    finally
                    {
                        ReleaseComObjectSafe(focused);
                    }
                }

                if (maxNodesForCount > 0 && fg.Hwnd != 0)
                {
                    controlCount = WalkControlsForWindow(
                        uia,
                        new IntPtr(fg.Hwnd),
                        maxItems: 30,
                        maxVisitedNodes: maxNodesForCount,
                        budgetMs: 45).Count;
                }
            }
        }
        catch
        {
            // UIA is strictly best-effort and must never throw to caller.
        }

        return new DesktopActiveContextSummary(
            ProcessName: fg.ProcessName,
            WindowTitle: fg.Title,
            FocusedElementName: focusedName,
            IsBrowser: isBrowser,
            ControlCount: controlCount,
            Hwnd: fg.Hwnd,
            AppName: fg.AppName);
    }

    public IReadOnlyList<DesktopUiControlItem> InspectForegroundControls(int maxItems = 25)
    {
        var clampedMax = Math.Clamp(maxItems, 1, 60);
        var fg = _windows.GetForegroundWindowMeta();
        if (fg.Hwnd == 0) return Array.Empty<DesktopUiControlItem>();

        try
        {
            var uia = GetOrCreateUia();
            if (uia is null) return Array.Empty<DesktopUiControlItem>();
            return WalkControlsForWindow(uia, new IntPtr(fg.Hwnd), clampedMax, maxVisitedNodes: 260, budgetMs: 180);
        }
        catch
        {
            return Array.Empty<DesktopUiControlItem>();
        }
    }

    public DesktopUiClickResult TryClickControlByName(string? query, bool isEn = false)
    {
        var cleanQuery = (query ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(cleanQuery))
        {
            return new DesktopUiClickResult(false, false, null, null, 0, 0,
                isEn ? "Specify which control to click." : "Sebutkan tombol atau kontrol yang mau diklik.");
        }

        var controls = InspectForegroundControls(maxItems: 45);
        var matched = FindBestMatchingControl(cleanQuery, controls);
        if (matched is null)
        {
            return new DesktopUiClickResult(false, false, null, null, 0, 0,
                isEn
                    ? $"Control \"{cleanQuery}\" not found via UI Automation. Try click_on_screen or scan_screen as Vision fallback."
                    : $"Kontrol \"{cleanQuery}\" tidak ketemu lewat UI Automation. Coba pakai click_on_screen atau scan_screen sebagai cadangan.");
        }

        try
        {
            ClickScreenPoint(matched.ScreenX, matched.ScreenY, matched.X, matched.Y);
            return new DesktopUiClickResult(
                Ok: true,
                Found: true,
                ControlName: matched.Name,
                ControlType: matched.ControlType,
                X: matched.X,
                Y: matched.Y,
                Message: isEn
                    ? $"Clicked {matched.Name}."
                    : $"Klik {matched.Name}.");
        }
        catch (Exception ex)
        {
            return new DesktopUiClickResult(false, true, matched.Name, matched.ControlType, matched.X, matched.Y,
                isEn ? $"Failed to click {matched.Name}: {ex.Message}" : $"Gagal klik {matched.Name}: {ex.Message}");
        }
    }

    public static DesktopUiControlItem? FindBestMatchingControl(
        string? rawQuery,
        IReadOnlyList<DesktopUiControlItem> controls)
    {
        if (string.IsNullOrWhiteSpace(rawQuery) || controls.Count == 0) return null;

        var cleanQuery = NormalizeText(rawQuery);
        if (string.IsNullOrWhiteSpace(cleanQuery)) return null;

        var queryTokens = cleanQuery.Split(' ', StringSplitOptions.RemoveEmptyEntries)
            .Where(t => t.Length >= 2 && t is not ("tombol" or "button" or "klik" or "click" or "pencet" or "tekan" or "tap" or "the" or "icon" or "ikon" or "di" or "yang"))
            .ToArray();
        if (queryTokens.Length == 0)
        {
            queryTokens = cleanQuery.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        }

        DesktopUiControlItem? best = null;
        double bestScore = 0;

        foreach (var ctrl in controls)
        {
            var cand = NormalizeText(ctrl.Name);
            if (string.IsNullOrWhiteSpace(cand)) continue;

            double score = 0;
            if (cand == cleanQuery)
            {
                score = 100.0;
            }
            else if (cand.StartsWith(cleanQuery, StringComparison.Ordinal) ||
                     cleanQuery.StartsWith(cand, StringComparison.Ordinal))
            {
                score = 88.0;
            }
            else if (cand.Contains(cleanQuery, StringComparison.Ordinal) ||
                     cleanQuery.Contains(cand, StringComparison.Ordinal))
            {
                score = 78.0;
            }

            var candTokens = cand.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (queryTokens.Length > 0 && candTokens.Length > 0)
            {
                int overlap = 0;
                foreach (var qt in queryTokens)
                {
                    if (candTokens.Any(ct => ct == qt || ct.Contains(qt, StringComparison.Ordinal) || qt.Contains(ct, StringComparison.Ordinal)))
                    {
                        overlap++;
                    }
                }

                if (overlap > 0)
                {
                    double ratio = (double)overlap / Math.Max(queryTokens.Length, candTokens.Length);
                    double tokenScore = 45.0 + ratio * 45.0;
                    if (overlap == queryTokens.Length) tokenScore += 12.0;
                    score = Math.Max(score, tokenScore);
                }
            }

            if (score > bestScore)
            {
                bestScore = score;
                best = ctrl;
            }
        }

        return bestScore >= 60.0 ? best : null;
    }

    private void ClickScreenPoint(int screenX, int screenY, double fallbackNormX, double fallbackNormY)
    {
        var screens = Screen.AllScreens;
        if (screens.Length == 0) return;

        int targetIdx = 0;
        double normX = fallbackNormX;
        double normY = fallbackNormY;

        if (screenX != 0 || screenY != 0)
        {
            for (int i = 0; i < screens.Length; i++)
            {
                var b = screens[i].Bounds;
                if (b.Contains(screenX, screenY))
                {
                    targetIdx = i;
                    normX = Math.Clamp((screenX - b.Left) / (double)Math.Max(1, b.Width - 1), 0.01, 0.99);
                    normY = Math.Clamp((screenY - b.Top) / (double)Math.Max(1, b.Height - 1), 0.01, 0.99);
                    break;
                }
            }
        }

        _touch.InjectTouch(targetIdx, "tap", normX, normY);
    }

    private IUIAutomation? GetOrCreateUia()
    {
        lock (_uiaGate)
        {
            if (_uia is not null) return _uia;
            try
            {
                var uiaType = Type.GetTypeFromCLSID(new Guid("FF48DBA4-60EF-4201-AA87-54103EEF594E"));
                if (uiaType is null) return null;
                _uia = Activator.CreateInstance(uiaType) as IUIAutomation;
                return _uia;
            }
            catch
            {
                return null;
            }
        }
    }

    private static List<DesktopUiControlItem> WalkControlsForWindow(
        IUIAutomation uia,
        IntPtr hwnd,
        int maxItems,
        int maxVisitedNodes,
        int budgetMs)
    {
        var results = new List<DesktopUiControlItem>(Math.Min(maxItems, 32));
        if (hwnd == IntPtr.Zero) return results;

        if (uia.ElementFromHandle(hwnd, out var root) != 0 || root is null)
        {
            return results;
        }

        IUIAutomationTreeWalker? walker = null;
        var queue = new Queue<IUIAutomationElement>();
        var sw = Stopwatch.StartNew();

        try
        {
            if (uia.get_ControlViewWalker(out walker) != 0 || walker is null)
            {
                return results;
            }

            var virtualBounds = SystemInformation.VirtualScreen;
            int vLeft = virtualBounds.Left;
            int vTop = virtualBounds.Top;
            int vWidth = Math.Max(1, virtualBounds.Width);
            int vHeight = Math.Max(1, virtualBounds.Height);

            var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            queue.Enqueue(root);
            root = null; // owned by queue now

            int visited = 0;
            while (queue.Count > 0 && results.Count < maxItems && visited < maxVisitedNodes && sw.ElapsedMilliseconds < budgetMs)
            {
                var current = queue.Dequeue();
                visited++;

                try
                {
                    if (visited > 1)
                    {
                        TryCollectControl(current, vLeft, vTop, vWidth, vHeight, seenKeys, results);
                    }

                    if (results.Count < maxItems && visited < maxVisitedNodes && sw.ElapsedMilliseconds < budgetMs)
                    {
                        if (walker.GetFirstChildElement(current, out var child) == 0 && child is not null)
                        {
                            int siblingGuard = 0;
                            while (child is not null && siblingGuard < 64 && visited + queue.Count < maxVisitedNodes * 2)
                            {
                                siblingGuard++;
                                queue.Enqueue(child);
                                if (walker.GetNextSiblingElement(child, out var next) == 0 && next is not null)
                                {
                                    child = next;
                                }
                                else
                                {
                                    child = null;
                                }
                            }
                        }
                    }
                }
                finally
                {
                    ReleaseComObjectSafe(current);
                }
            }
        }
        finally
        {
            while (queue.Count > 0)
            {
                ReleaseComObjectSafe(queue.Dequeue());
            }
            ReleaseComObjectSafe(root);
            ReleaseComObjectSafe(walker);
        }

        return results;
    }

    private static void TryCollectControl(
        IUIAutomationElement el,
        int vLeft,
        int vTop,
        int vWidth,
        int vHeight,
        HashSet<string> seenKeys,
        List<DesktopUiControlItem> results)
    {
        if (el.get_CurrentControlType(out var controlTypeId) != 0) return;
        var typeName = MapInteractiveControlType(controlTypeId);
        if (typeName is null) return;

        if (el.get_CurrentIsOffscreen(out var isOffscreen) == 0 && isOffscreen) return;
        if (el.get_CurrentIsEnabled(out var isEnabled) == 0 && !isEnabled) return;

        if (el.get_CurrentName(out var rawName) != 0 || string.IsNullOrWhiteSpace(rawName)) return;
        var name = CleanSingleLine(rawName, 72);
        if (string.IsNullOrEmpty(name)) return;

        if (el.get_CurrentBoundingRectangle(out var rect) != 0) return;
        int w = rect.Right - rect.Left;
        int h = rect.Bottom - rect.Top;
        if (w <= 2 || h <= 2 || w > 4000 || h > 3000) return;

        int cx = rect.Left + w / 2;
        int cy = rect.Top + h / 2;
        double normX = Math.Round(Math.Clamp((cx - vLeft) / (double)vWidth, 0.01, 0.99), 3);
        double normY = Math.Round(Math.Clamp((cy - vTop) / (double)vHeight, 0.01, 0.99), 3);

        var dedupKey = $"{name}|{typeName}|{cx / 12}|{cy / 12}";
        if (!seenKeys.Add(dedupKey)) return;

        results.Add(new DesktopUiControlItem(
            Index: results.Count + 1,
            Name: name,
            ControlType: typeName,
            X: normX,
            Y: normY,
            ScreenX: cx,
            ScreenY: cy));
    }

    public static string? MapInteractiveControlType(int controlTypeId) => controlTypeId switch
    {
        UiaButtonControlTypeId => "Button",
        UiaCheckBoxControlTypeId => "CheckBox",
        UiaComboBoxControlTypeId => "ComboBox",
        UiaEditControlTypeId => "Edit",
        UiaHyperlinkControlTypeId => "Hyperlink",
        UiaListItemControlTypeId => "ListItem",
        UiaMenuItemControlTypeId => "MenuItem",
        UiaRadioButtonControlTypeId => "RadioButton",
        UiaSliderControlTypeId => "Slider",
        UiaTabItemControlTypeId => "TabItem",
        UiaTreeItemControlTypeId => "TreeItem",
        UiaSplitButtonControlTypeId => "SplitButton",
        _ => null
    };

    private static string CleanSingleLine(string? text, int maxLen)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        var single = WhitespaceRegex.Replace(text.Replace('\r', ' ').Replace('\n', ' '), " ").Trim();
        return single.Length > maxLen ? single[..(maxLen - 3)] + "..." : single;
    }

    private static string NormalizeText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        var sb = new StringBuilder(text.Length);
        foreach (var ch in text.ToLowerInvariant())
        {
            sb.Append(char.IsLetterOrDigit(ch) ? ch : ' ');
        }
        return WhitespaceRegex.Replace(sb.ToString(), " ").Trim();
    }

    private static void ReleaseComObjectSafe(object? obj)
    {
        if (obj is null) return;
        try
        {
            if (Marshal.IsComObject(obj))
            {
                Marshal.ReleaseComObject(obj);
            }
        }
        catch { }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TagRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TagPoint
    {
        public int X;
        public int Y;
    }

    [ComImport]
    [Guid("352ffba8-0973-437c-a61f-f64cafd81df9")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationCondition
    {
    }

    [ComImport]
    [Guid("14314595-b4bc-4055-95f2-58f2e42c9855")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElementArray
    {
        [PreserveSig] int get_Length(out int length);
        [PreserveSig] int GetElement(int index, out IUIAutomationElement element);
    }

    [ComImport]
    [Guid("4042c624-389c-4afc-a630-9df854a541fc")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationTreeWalker
    {
        [PreserveSig] int GetParentElement(IUIAutomationElement element, out IUIAutomationElement parent);
        [PreserveSig] int GetFirstChildElement(IUIAutomationElement element, out IUIAutomationElement first);
        [PreserveSig] int GetLastChildElement(IUIAutomationElement element, out IUIAutomationElement last);
        [PreserveSig] int GetNextSiblingElement(IUIAutomationElement element, out IUIAutomationElement next);
        [PreserveSig] int GetPreviousSiblingElement(IUIAutomationElement element, out IUIAutomationElement previous);
        [PreserveSig] int NormalizeElement(IUIAutomationElement element, out IUIAutomationElement normalized);
    }

    // Exact vtable slot order verified against Windows SDK UIAutomationClient.h
    [ComImport]
    [Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElement
    {
        [PreserveSig] int SetFocus();
        [PreserveSig] int GetRuntimeId(out IntPtr runtimeId);
        [PreserveSig] int FindFirst(int scope, IUIAutomationCondition condition, out IUIAutomationElement found);
        [PreserveSig] int FindAll(int scope, IUIAutomationCondition condition, out IUIAutomationElementArray found);
        [PreserveSig] int FindFirstBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest, out IUIAutomationElement found);
        [PreserveSig] int FindAllBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest, out IUIAutomationElementArray found);
        [PreserveSig] int BuildUpdatedCache(IntPtr cacheRequest, out IUIAutomationElement updatedElement);
        [PreserveSig] int GetCurrentPropertyValue(int propertyId, out object retVal);
        [PreserveSig] int GetCurrentPropertyValueEx(int propertyId, int ignoreDefaultValue, out object retVal);
        [PreserveSig] int GetCachedPropertyValue(int propertyId, out object retVal);
        [PreserveSig] int GetCachedPropertyValueEx(int propertyId, int ignoreDefaultValue, out object retVal);
        [PreserveSig] int GetCurrentPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCachedPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCurrentPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object patternObject);
        [PreserveSig] int GetCachedPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object patternObject);
        [PreserveSig] int GetCachedParent(out IUIAutomationElement parent);
        [PreserveSig] int GetCachedChildren(out IUIAutomationElementArray children);
        [PreserveSig] int get_CurrentProcessId(out int retVal);
        [PreserveSig] int get_CurrentControlType(out int retVal);
        [PreserveSig] int get_CurrentLocalizedControlType([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentName([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentAcceleratorKey([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentAccessKey([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentHasKeyboardFocus([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentIsKeyboardFocusable([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentIsEnabled([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentAutomationId([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentClassName([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentHelpText([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentCulture(out int retVal);
        [PreserveSig] int get_CurrentIsControlElement([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentIsContentElement([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentIsPassword([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentNativeWindowHandle(out IntPtr retVal);
        [PreserveSig] int get_CurrentItemType([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentIsOffscreen([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentOrientation(out int retVal);
        [PreserveSig] int get_CurrentFrameworkId([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentIsRequiredForForm([MarshalAs(UnmanagedType.Bool)] out bool retVal);
        [PreserveSig] int get_CurrentItemStatus([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentBoundingRectangle(out TagRect retVal);
    }

    // Exact vtable slot order verified against Windows SDK UIAutomationClient.h
    [ComImport]
    [Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomation
    {
        [PreserveSig] int CompareElements(IUIAutomationElement el1, IUIAutomationElement el2, [MarshalAs(UnmanagedType.Bool)] out bool areSame);
        [PreserveSig] int CompareRuntimeIds(IntPtr runtimeId1, IntPtr runtimeId2, [MarshalAs(UnmanagedType.Bool)] out bool areSame);
        [PreserveSig] int GetRootElement(out IUIAutomationElement root);
        [PreserveSig] int ElementFromHandle(IntPtr hwnd, out IUIAutomationElement element);
        [PreserveSig] int ElementFromPoint(TagPoint pt, out IUIAutomationElement element);
        [PreserveSig] int GetFocusedElement(out IUIAutomationElement element);
        [PreserveSig] int GetRootElementBuildCache(IntPtr cacheRequest, out IUIAutomationElement root);
        [PreserveSig] int ElementFromHandleBuildCache(IntPtr hwnd, IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int ElementFromPointBuildCache(TagPoint pt, IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int GetFocusedElementBuildCache(IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int CreateTreeWalker(IUIAutomationCondition pCondition, out IUIAutomationTreeWalker walker);
        [PreserveSig] int get_ControlViewWalker(out IUIAutomationTreeWalker walker);
        [PreserveSig] int get_ContentViewWalker(out IUIAutomationTreeWalker walker);
        [PreserveSig] int get_RawViewWalker(out IUIAutomationTreeWalker walker);
        [PreserveSig] int get_RawViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int get_ControlViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int get_ContentViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int CreateCacheRequest(out IntPtr cacheRequest);
        [PreserveSig] int CreateTrueCondition(out IUIAutomationCondition newCondition);
    }
}
