using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase1V0181Tests
{
    private sealed class FakeCaptureSwitch : IPhoneMicCaptureSwitch
    {
        public CaptureDeviceEndpoint? CurrentDefault { get; set; }
        public CaptureDeviceEndpoint? CableOutput { get; set; }
        public List<string> SwitchedIds { get; } = new();

        public CaptureDeviceEndpoint? GetDefaultCaptureDevice() => CurrentDefault;
        public CaptureDeviceEndpoint? FindCableOutputCaptureDevice() => CableOutput;

        public bool SetDefaultCaptureDevice(string deviceId)
        {
            SwitchedIds.Add(deviceId);
            if (CableOutput is not null && deviceId == CableOutput.Id)
            {
                CurrentDefault = CableOutput;
                return true;
            }
            if (deviceId == "dev-realtek")
            {
                CurrentDefault = new CaptureDeviceEndpoint("dev-realtek", "Microphone Array (Realtek(R) Audio)");
                return true;
            }
            return true;
        }
    }

    [Theory]
    [InlineData("pindah ke speaker HP", "phone")]
    [InlineData("audio HP", "phone")]
    [InlineData("speaker pc", "pc")]
    [InlineData("pindah ke laptop", "pc")]
    [InlineData("audio both", "both")]
    [InlineData("speaker pc dan hp", "both")]
    [InlineData("both", "both")]
    public void FastPath_AudioOutput_RoutesToSetAudioOutput_NeverMute(string input, string expectedMode)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("setAudioOutput", hit.Intent);
        Assert.NotEqual("mute", hit.Intent);
        Assert.Equal(expectedMode, hit.Target);
        Assert.Equal("local", hit.Provider);
        Assert.Equal("fast-path", hit.Model);
    }

    [Theory]
    [InlineData("reload extension")]
    [InlineData("nara reload extension")]
    [InlineData("muat ulang extension")]
    [InlineData("refresh ekstensi")]
    public void FastPath_ReloadExtension_MatchesDeterministically(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("reloadExtension", hit.Intent);
        Assert.Equal("local", hit.Provider);
    }

    [Theory]
    [InlineData("mode auto", "auto")]
    [InlineData("ganti ke groq", "groq")]
    [InlineData("mode gemini", "gemini")]
    [InlineData("ganti ke openrouter", "openrouter")]
    [InlineData("switch to groq", "groq")]
    public void FastPath_SetAiProvider_MatchesDeterministically(string input, string expectedProvider)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("setAiProvider", hit.Intent);
        Assert.Equal(expectedProvider, hit.Target);
    }

    [Fact]
    public async Task ResolveIntentAsync_SetAiProvider_UpdatesConfigAndSyncsBadgeWithoutApiKey()
    {
        var tempSecret = Path.Combine(Path.GetTempPath(), $"coredeck_v0181_sec_{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempSecret);
            var nara = new NaraAssistantService(store);

            // Works with 0 tokens / 0 API keys configured!
            var groqRes = await nara.ResolveIntentAsync("ganti ke groq", "id_ID");
            Assert.True(groqRes.Ok);
            Assert.Equal("setAiProvider", groqRes.Intent);
            Assert.Equal("groq", groqRes.Provider);
            Assert.Equal(NaraAssistantService.GroqDefaultModel, groqRes.Model);
            Assert.Equal("groq", nara.GetPublicConfig().RoutingMode);

            var autoRes = await nara.ResolveIntentAsync("mode auto", "id_ID");
            Assert.True(autoRes.Ok);
            Assert.Equal("setAiProvider", autoRes.Intent);
            Assert.Equal("auto", autoRes.Provider);
            Assert.Equal("smart_hybrid", autoRes.Model);
            Assert.Equal("smart_hybrid", nara.GetPublicConfig().RoutingMode);
        }
        finally
        {
            try { if (File.Exists(tempSecret)) File.Delete(tempSecret); } catch { }
        }
    }

    [Theory]
    [InlineData("mic HP on", "on")]
    [InlineData("nyalakan mic HP", "on")]
    [InlineData("mic HP off", "off")]
    [InlineData("matikan mic HP", "off")]
    [InlineData("phone mic on", "on")]
    [InlineData("phone mic off", "off")]
    public void FastPath_PhoneMicToggle_MatchesDeterministically(string input, string expectedState)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("togglePhoneMic", hit.Intent);
        Assert.Equal(expectedState, hit.Target);
    }

    [Fact]
    public void GeminiPrimaryTimeouts_AreTrimmedTo4To5Seconds()
    {
        Assert.InRange(NaraAssistantService.GeminiPrimaryVisionTimeoutSec, 4, 5);
        Assert.InRange(NaraAssistantService.GeminiPrimaryTextTimeoutSec, 4, 5);
    }

    [Fact]
    public void VisionJsonParser_EvaluatesFractionExpressions_AndHandlesTruncatedJson()
    {
        // Exact failure observed in nara_ai.log: `"y": 485.0 / 1080.0`
        const string fractionJson = """
            {"found": true, "x": 0.954, "y": 485.0 / 1080.0, "label": "scroll down button", "reason": "The scroll down arrow button is located on the right side."}
            """;
        var res = NaraAssistantService.ParseVisionClickJson(fractionJson, "gemini-vision:gemini-3.5-flash-lite", 1920, 1080);
        Assert.True(res.Ok);
        Assert.True(res.Found);
        Assert.InRange(res.X, 0.95, 0.96);
        Assert.InRange(res.Y, 0.445, 0.453);
        Assert.Equal("scroll down button", res.Label);

        // Truncated AFTER coordinates arrived -> recovers cleanly!
        const string truncatedWithCoords = """{"found": true, "x": 0.954, "y": 486.0 / 1080.0, "label": "scroll""";
        var resRecovered = NaraAssistantService.ParseVisionClickJson(truncatedWithCoords, "gemini-vision:gemini-3.8-flash", 1920, 1080);
        Assert.True(resRecovered.Ok);
        Assert.True(resRecovered.Found);
        Assert.InRange(resRecovered.Y, 0.448, 0.452);

        // Truncated BEFORE coordinates arrived (observed in nara_ai.log: `{"found": true, "x":`) -> flags parse_error for fallback!
        const string truncatedNoCoords = """{"found": true, "x":""";
        var resTrunc = NaraAssistantService.ParseVisionClickJson(truncatedNoCoords, "gemini-vision:gemini-3.8-flash", 1920, 1080);
        Assert.False(resTrunc.Ok);
        Assert.False(resTrunc.Found);
        Assert.EndsWith(":parse_error", resTrunc.Provider);
    }

    [Fact]
    public void PhoneMicService_AutoSwitchesDefaultMicToCableOutput_AndRestoresRealtekOnStop()
    {
        var realtek = new CaptureDeviceEndpoint("dev-realtek", "Microphone Array (Realtek(R) Audio)");
        var cableOut = new CaptureDeviceEndpoint("dev-cable-out", "CABLE Output (VB-Audio Virtual Cable)");
        var fakeSwitch = new FakeCaptureSwitch
        {
            CurrentDefault = realtek,
            CableOutput = cableOut
        };
        IReadOnlyList<PhoneMicDeviceInfo> FakeOutputs() => new[]
        {
            new PhoneMicDeviceInfo(0, "Speakers (Realtek(R) Audio)", false),
            new PhoneMicDeviceInfo(1, "CABLE Input (VB-Audio Virtual Cable)", true)
        };

        using var svc = new PhoneMicService(captureSwitch: fakeSwitch, outputDeviceLister: FakeOutputs);

        var idle = svc.GetStatus();
        Assert.True(idle.VbCableDetected);
        Assert.True(idle.CableInputDetected);
        Assert.True(idle.CableOutputDetected);
        Assert.False(idle.AutoSwitchedDefaultMic);
        Assert.Equal(realtek.FriendlyName, idle.ActiveDefaultCaptureDevice);

        // ON -> switches Windows default recording device to CABLE Output
        var on = svc.Start();
        Assert.True(on.Streaming);
        Assert.True(on.AutoSwitchedDefaultMic);
        Assert.Equal(cableOut.Id, fakeSwitch.CurrentDefault?.Id);
        Assert.Equal(realtek.FriendlyName, on.PreviousDefaultCaptureDevice);
        Assert.Contains(cableOut.Id, fakeSwitch.SwitchedIds);

        // OFF -> automatically restores original Realtek microphone
        svc.Stop();
        var off = svc.GetStatus();
        Assert.False(off.Streaming);
        Assert.False(off.AutoSwitchedDefaultMic);
        Assert.Equal(realtek.Id, fakeSwitch.CurrentDefault?.Id);
        Assert.Equal(realtek.Id, fakeSwitch.SwitchedIds.Last());
    }

    [Fact]
    public void PhoneMicService_ReportsClearWarningWhenVbCableIsMissing()
    {
        var fakeSwitch = new FakeCaptureSwitch
        {
            CurrentDefault = new CaptureDeviceEndpoint("dev-realtek", "Microphone Array (Realtek(R) Audio)"),
            CableOutput = null
        };
        IReadOnlyList<PhoneMicDeviceInfo> FakeOutputs() => new[]
        {
            new PhoneMicDeviceInfo(0, "Speakers (Realtek(R) Audio)", false)
        };

        using var svc = new PhoneMicService(captureSwitch: fakeSwitch, outputDeviceLister: FakeOutputs);
        var st = svc.GetStatus();
        Assert.False(st.VbCableDetected);
        Assert.False(st.CableInputDetected);
        Assert.False(st.CableOutputDetected);
        Assert.False(string.IsNullOrWhiteSpace(st.StatusMessage));
        Assert.Contains("VB-Cable", st.StatusMessage!, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void AudioStreamService_SetModePhoneWithoutSubscriber_DoesNotSilentlyMutePcOnly()
    {
        using var svc = new AudioStreamService();
        var status = svc.SetMode(AudioRoutingMode.PhoneOnly);
        Assert.Equal("phone", status.Mode);
        Assert.False(status.PcMutedByRouting);
    }
}
