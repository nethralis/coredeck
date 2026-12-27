using System.Windows.Forms;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class TextInputDetectorTests
{
    [Theory]
    [InlineData("tap", true)]
    [InlineData("TAP", true)]
    [InlineData(" up ", true)]
    [InlineData("up", true)]
    [InlineData("down", false)]
    [InlineData("move", false)]
    [InlineData("scroll", false)]
    [InlineData("right_click", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void ShouldCheckAfterTouchAction_TriggersOnlyOnTapAndMouseUp(string? action, bool expected)
    {
        Assert.Equal(expected, TextInputDetector.ShouldCheckAfterTouchAction(action));
        Assert.Equal(expected, TouchInputService.ShouldCheckTextInputAfterAction(action));
    }

    [Fact]
    public void EvaluateUiaElement_DetectsRealEditableControlsAndFiltersReadOnlyOrWebpageBody()
    {
        // 1. Standard Edit (Chrome/Edge address bar, search box, VS Code textarea, Windows Search)
        var edit = new TextInputDetector.UiaElementSnapshot(
            ControlType: TextInputDetector.UiaEditControlTypeId,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: true,
            ValueIsReadOnly: false,
            IsTextPatternAvailable: true,
            IsTextEditPatternAvailable: false,
            ClassName: "Chrome_WidgetWin_1",
            FrameworkId: "Chrome");
        Assert.Equal((true, "uia_edit"), TextInputDetector.EvaluateUiaElement(edit));

        // 2. Read-only Edit -> rejected
        var readOnlyEdit = edit with { ValueIsReadOnly = true };
        Assert.Equal((false, "uia_readonly"), TextInputDetector.EvaluateUiaElement(readOnlyEdit));

        // 3. Disabled Edit -> rejected
        var disabledEdit = edit with { IsEnabled = false };
        Assert.Equal((false, "uia_disabled"), TextInputDetector.EvaluateUiaElement(disabledEdit));

        // 4. Password input -> accepted
        var password = edit with { ControlType = 50025, IsPassword = true };
        Assert.Equal((true, "uia_password"), TextInputDetector.EvaluateUiaElement(password));

        // 5. Editable Document (Win11 Notepad RichEditD2DPT / contenteditable with TextEditPattern)
        var editableDocTextEdit = new TextInputDetector.UiaElementSnapshot(
            ControlType: TextInputDetector.UiaDocumentControlTypeId,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: false,
            ValueIsReadOnly: null,
            IsTextPatternAvailable: true,
            IsTextEditPatternAvailable: true,
            ClassName: "RichEditD2DPT");
        Assert.Equal((true, "uia_document_textedit"), TextInputDetector.EvaluateUiaElement(editableDocTextEdit));

        // 6. Editable Document with ValuePattern (WinForms RichTextBox / WordPad)
        var editableDocValue = editableDocTextEdit with
        {
            IsValuePatternAvailable = true,
            ValueIsReadOnly = false,
            IsTextEditPatternAvailable = false
        };
        Assert.Equal((true, "uia_document_value"), TextInputDetector.EvaluateUiaElement(editableDocValue));

        // 7. Non-editable Chrome/Edge webpage body Document -> rejected (prevents false keyboard popups!)
        var chromeWebpageBody = new TextInputDetector.UiaElementSnapshot(
            ControlType: TextInputDetector.UiaDocumentControlTypeId,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: false,
            ValueIsReadOnly: null,
            IsTextPatternAvailable: true,
            IsTextEditPatternAvailable: false,
            ClassName: "Chrome_RenderWidgetHostHWND",
            FrameworkId: "Chrome");
        Assert.Equal((false, "uia_document_noneditable"), TextInputDetector.EvaluateUiaElement(chromeWebpageBody));

        // 8. Editable ComboBox (Explorer address bar, Run dialog)
        var editableCombo = new TextInputDetector.UiaElementSnapshot(
            ControlType: TextInputDetector.UiaComboBoxControlTypeId,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: true,
            ValueIsReadOnly: false,
            IsTextPatternAvailable: false,
            IsTextEditPatternAvailable: false);
        Assert.Equal((true, "uia_combobox_editable"), TextInputDetector.EvaluateUiaElement(editableCombo));

        // 9. Non-editable Dropdown ComboBox (no ValuePattern) -> rejected
        var nonEditableCombo = editableCombo with { IsValuePatternAvailable = false };
        Assert.Equal((false, "uia_combobox_noneditable"), TextInputDetector.EvaluateUiaElement(nonEditableCombo));

        // 10. Custom editor exposing TextEditPattern -> accepted
        var customTextEdit = new TextInputDetector.UiaElementSnapshot(
            ControlType: 50025,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: false,
            ValueIsReadOnly: null,
            IsTextPatternAvailable: true,
            IsTextEditPatternAvailable: true);
        Assert.Equal((true, "uia_custom_textedit"), TextInputDetector.EvaluateUiaElement(customTextEdit));

        // 11. Normal Button -> rejected
        var button = new TextInputDetector.UiaElementSnapshot(
            ControlType: 50000,
            IsEnabled: true,
            IsPassword: false,
            IsValuePatternAvailable: false,
            ValueIsReadOnly: null,
            IsTextPatternAvailable: false,
            IsTextEditPatternAvailable: false);
        Assert.Equal((false, "uia_non_text"), TextInputDetector.EvaluateUiaElement(button));

        // 12. Null snapshot -> rejected
        Assert.Equal((false, "uia_none"), TextInputDetector.EvaluateUiaElement(null));
    }

    [Fact]
    public void IsActiveCaret_ValidatesHandleFlagsAndRect()
    {
        var hwnd = new IntPtr(0x12345);

        Assert.False(TextInputDetector.IsActiveCaret(IntPtr.Zero, 0x1, 0, 0, 2, 16));
        Assert.True(TextInputDetector.IsActiveCaret(hwnd, 0x1, 0, 0, 0, 0));
        Assert.True(TextInputDetector.IsActiveCaret(hwnd, 0x0, 10, 10, 12, 26));
        Assert.False(TextInputDetector.IsActiveCaret(hwnd, 0x0, 10, 10, 10, 10));
    }

    [Fact]
    public async Task DetectTextInputAsync_StrictDefault_TriggersOnlyOnIBeamAndIgnoresUiaOrCaret()
    {
        // Strict default (allowUiAutomationFallback = false): clicking adjacent UI buttons must NOT trigger keyboard
        bool uiaCalled = false;
        bool caretCalled = false;
        var editSnap = new TextInputDetector.UiaElementSnapshot(
            TextInputDetector.UiaEditControlTypeId, true, false, true, false, true, false, "Edit", "Win32");

        var strictMiss = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => false,
            uiaProbe: _ => { uiaCalled = true; return Task.FromResult<TextInputDetector.UiaElementSnapshot?>(editSnap); },
            caretProbe: () => { caretCalled = true; return true; },
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None);

        Assert.False(strictMiss.IsTextInput);
        Assert.Equal("not_ibeam", strictMiss.Source);
        Assert.False(uiaCalled);
        Assert.False(caretCalled);

        // Real IDC_IBEAM cursor -> triggers immediately
        var strictHit = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => true,
            uiaProbe: _ => { uiaCalled = true; return Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null); },
            caretProbe: () => { caretCalled = true; return false; },
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None);

        Assert.True(strictHit.IsTextInput);
        Assert.Equal("ibeam", strictHit.Source);
        Assert.False(uiaCalled);
        Assert.False(caretCalled);
    }

    [Fact]
    public async Task DetectTextInputAsync_OptInUiaFallback_ShortCircuitsOnIBeamAndFallsBackToUiaAndCaret()
    {
        // Case 1: I-beam cursor hit -> skips UIA and caret completely
        bool uiaCalled = false;
        bool caretCalled = false;
        var resIBeam = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => true,
            uiaProbe: _ => { uiaCalled = true; return Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null); },
            caretProbe: () => { caretCalled = true; return false; },
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None,
            allowUiAutomationFallback: true);

        Assert.True(resIBeam.IsTextInput);
        Assert.Equal("ibeam", resIBeam.Source);
        Assert.False(uiaCalled);
        Assert.False(caretCalled);

        // Case 2: Non-I-beam cursor -> falls back to UIA Edit when explicitly opted-in
        var editSnap = new TextInputDetector.UiaElementSnapshot(
            TextInputDetector.UiaEditControlTypeId, true, false, true, false, true, false, "Edit", "Win32");
        var resUia = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => false,
            uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(editSnap),
            caretProbe: () => { caretCalled = true; return false; },
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None,
            allowUiAutomationFallback: true);

        Assert.True(resUia.IsTextInput);
        Assert.Equal("uia_edit", resUia.Source);
        Assert.Equal(TextInputDetector.UiaEditControlTypeId, resUia.UiaControlType);
        Assert.False(caretCalled);

        // Case 3: Non-I-beam + UIA unavailable -> falls back to Win32 GetGUIThreadInfo caret
        var resCaret = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => false,
            uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null),
            caretProbe: () => true,
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None,
            allowUiAutomationFallback: true);

        Assert.True(resCaret.IsTextInput);
        Assert.Equal("gui_caret", resCaret.Source);

        // Case 4: Non-I-beam + UIA explicitly says read-only -> caret MUST NOT override
        var roSnap = editSnap with { ValueIsReadOnly = true };
        var resReadOnly = await TextInputDetector.DetectTextInputAsync(
            isIBeamProbe: () => false,
            uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(roSnap),
            caretProbe: () => true,
            delayMs: 0,
            writeLog: false,
            ct: CancellationToken.None,
            allowUiAutomationFallback: true);

        Assert.False(resReadOnly.IsTextInput);
        Assert.Equal("uia_readonly", resReadOnly.Source);
    }

    [Fact]
    public async Task DetectTextInputAsync_RespectsCancellationAndWritesCappedDiagnosticLog()
    {
        using var cts = new CancellationTokenSource();
        cts.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            TextInputDetector.DetectTextInputAsync(
                isIBeamProbe: () => true,
                uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null),
                caretProbe: () => false,
                delayMs: 50,
                writeLog: false,
                ct: cts.Token));

        var tempLog = Path.Combine(Path.GetTempPath(), $"coredeck_kb_test_{Guid.NewGuid():N}.log");
        try
        {
            var res = await TextInputDetector.DetectTextInputAsync(
                isIBeamProbe: () => true,
                uiaProbe: _ => Task.FromResult<TextInputDetector.UiaElementSnapshot?>(null),
                caretProbe: () => false,
                delayMs: 0,
                writeLog: true,
                ct: CancellationToken.None,
                logPathOverride: tempLog);

            Assert.True(res.IsTextInput);
            Assert.True(File.Exists(tempLog));
            var content = await File.ReadAllTextAsync(tempLog);
            Assert.Contains("show=True source=ibeam", content);
        }
        finally
        {
            try { if (File.Exists(tempLog)) File.Delete(tempLog); } catch { }
        }
    }

    [Fact]
    public async Task NativeComUiAutomation_LiveInspectsRealWin32ControlsAccurately()
    {
        // Spin up offscreen real Win32 controls on an STA thread (never shown/activated so desktop focus isn't stolen)
        // and verify native COM CUIAutomation -> IUIAutomationElement works end-to-end on net8.0-windows!
        var ready = new TaskCompletionSource<(Form HostForm, IntPtr Edit, IntPtr ReadOnlyEdit, IntPtr DisabledEdit, IntPtr PasswordEdit, IntPtr RichDoc, IntPtr EditableCombo, IntPtr Button)>();

        var staThread = new Thread(() =>
        {
            using var form = new Form();
            using var edit = new TextBox { Text = "hello" };
            using var readOnlyEdit = new TextBox { Text = "locked", ReadOnly = true };
            using var disabledEdit = new TextBox { Text = "disabled", Enabled = false };
            using var passwordEdit = new TextBox { UseSystemPasswordChar = true };
            using var richDoc = new RichTextBox { Text = "document" };
            using var editableCombo = new ComboBox { DropDownStyle = ComboBoxStyle.DropDown };
            using var button = new Button { Text = "Click" };

            form.Controls.AddRange(new Control[]
            {
                edit, readOnlyEdit, disabledEdit, passwordEdit, richDoc, editableCombo, button
            });

            // Force real HWND creation without displaying or activating the form
            _ = form.Handle;
            var handles = (
                form,
                edit.Handle,
                readOnlyEdit.Handle,
                disabledEdit.Handle,
                passwordEdit.Handle,
                richDoc.Handle,
                editableCombo.Handle,
                button.Handle);

            ready.TrySetResult(handles);

            // Real Win32 message loop so cross-apartment UIA SendMessage calls dispatch immediately
            Application.Run();
        });
        staThread.SetApartmentState(ApartmentState.STA);
        staThread.IsBackground = true;
        staThread.Start();

        Form? hostForm = null;
        try
        {
            var h = await ready.Task.WaitAsync(TimeSpan.FromSeconds(5));
            hostForm = h.HostForm;

            var editSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.Edit, timeoutMs: 2000);
            Assert.NotNull(editSnap);
            Assert.Equal(TextInputDetector.UiaEditControlTypeId, editSnap!.ControlType);
            Assert.True(TextInputDetector.EvaluateUiaElement(editSnap).IsTextInput);

            var roSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.ReadOnlyEdit, timeoutMs: 2000);
            Assert.NotNull(roSnap);
            Assert.True(roSnap!.ValueIsReadOnly);
            Assert.False(TextInputDetector.EvaluateUiaElement(roSnap).IsTextInput);

            var disSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.DisabledEdit, timeoutMs: 2000);
            Assert.NotNull(disSnap);
            Assert.False(disSnap!.IsEnabled);
            Assert.False(TextInputDetector.EvaluateUiaElement(disSnap).IsTextInput);

            var pwdSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.PasswordEdit, timeoutMs: 2000);
            Assert.NotNull(pwdSnap);
            Assert.True(pwdSnap!.IsPassword);
            Assert.True(TextInputDetector.EvaluateUiaElement(pwdSnap).IsTextInput);

            var richSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.RichDoc, timeoutMs: 2000);
            Assert.NotNull(richSnap);
            Assert.True(TextInputDetector.EvaluateUiaElement(richSnap).IsTextInput);

            var comboSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.EditableCombo, timeoutMs: 2000);
            Assert.NotNull(comboSnap);
            Assert.Equal(TextInputDetector.UiaComboBoxControlTypeId, comboSnap!.ControlType);
            Assert.True(TextInputDetector.EvaluateUiaElement(comboSnap).IsTextInput);

            var btnSnap = await TextInputDetector.InspectUiaElementByHandleAsync(h.Button, timeoutMs: 2000);
            Assert.NotNull(btnSnap);
            Assert.False(TextInputDetector.EvaluateUiaElement(btnSnap).IsTextInput);

            // Also verify live end-to-end DetectTextInputAsync runs cleanly with zero exceptions
            var liveResult = await TextInputDetector.DetectTextInputAsync(delayMs: 0, writeLog: false);
            Assert.False(string.IsNullOrWhiteSpace(liveResult.Source));
        }
        finally
        {
            if (hostForm is not null && hostForm.IsHandleCreated)
            {
                try { hostForm.BeginInvoke(new Action(Application.ExitThread)); } catch { }
            }
            staThread.Join(2000);
        }
    }
}
