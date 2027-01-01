using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase3V0190Tests
{
    [Fact]
    public void InputService_KeyMap_SupportsPunctuationNavMediaAndNumpad()
    {
        Assert.True(InputService.TryResolveVirtualKey("/", out var slashVk));
        Assert.Equal((ushort)0xBF, slashVk);
        Assert.True(InputService.TryResolveVirtualKey("SLASH", out var slashWordVk));
        Assert.Equal((ushort)0xBF, slashWordVk);
        Assert.True(InputService.TryResolveVirtualKey(".", out var dotVk));
        Assert.Equal((ushort)0xBE, dotVk);
        Assert.True(InputService.TryResolveVirtualKey(",", out var commaVk));
        Assert.Equal((ushort)0xBC, commaVk);
        Assert.True(InputService.TryResolveVirtualKey("PAGE_UP", out var pgUpVk));
        Assert.Equal((ushort)0x21, pgUpVk);
        Assert.True(InputService.TryResolveVirtualKey("NUMPAD5", out var num5Vk));
        Assert.Equal((ushort)0x65, num5Vk);
    }

    [Fact]
    public void NaraLiveProxyService_ParseKeyTokens_PreservesLiteralPunctuationAndMultiWordKeys()
    {
        using var d1 = JsonDocument.Parse("{\"keys\":\"/\"}");
        Assert.Equal(new[] { "/" }, NaraLiveProxyService.ParseKeyTokens(d1.RootElement));

        using var d2 = JsonDocument.Parse("{\"keys\":\"CTRL++\"}");
        Assert.Equal(new[] { "CTRL", "+" }, NaraLiveProxyService.ParseKeyTokens(d2.RootElement));

        using var d3 = JsonDocument.Parse("{\"keys\":\"PAGE UP\"}");
        Assert.Equal(new[] { "PAGE_UP" }, NaraLiveProxyService.ParseKeyTokens(d3.RootElement));

        using var d4 = JsonDocument.Parse("{\"keys\":\",\"}");
        Assert.Equal(new[] { "," }, NaraLiveProxyService.ParseKeyTokens(d4.RootElement));
    }

    [Fact]
    public void NaraLiveProxyService_GetIntAndGetBool_HandleStringsAndFloatsWithoutThrowing()
    {
        using var doc = JsonDocument.Parse("{\"steps\":\"2\",\"floatSteps\":3.6,\"flagStr\":\"true\",\"flagNum\":1,\"falseStr\":\"off\"}");
        var root = doc.RootElement;
        Assert.Equal(2, NaraLiveProxyService.GetInt(root, "steps"));
        Assert.Equal(4, NaraLiveProxyService.GetInt(root, "floatSteps"));
        Assert.Equal(true, NaraLiveProxyService.GetBool(root, "flagStr"));
        Assert.Equal(true, NaraLiveProxyService.GetBool(root, "flagNum"));
        Assert.Equal(false, NaraLiveProxyService.GetBool(root, "falseStr"));
    }

    [Fact]
    public void NaraLiveProxyService_NoiseAndGibberishFirewall_BlocksNoiseAndAllowsRealCommands()
    {
        Assert.True(NaraLiveProxyService.IsNoiseOrGibberishUtterance("<noise>"));
        Assert.True(NaraLiveProxyService.IsNoiseOrGibberishUtterance("."));
        Assert.True(NaraLiveProxyService.IsNoiseOrGibberishUtterance("4000000"));
        Assert.True(NaraLiveProxyService.IsNoiseOrGibberishUtterance("[inaudible]"));
        Assert.False(NaraLiveProxyService.IsNoiseOrGibberishUtterance("skip iklannya dong"));
        Assert.False(NaraLiveProxyService.IsNoiseOrGibberishUtterance("play video"));
    }

    [Fact]
    public void NaraAssistantService_DetectIsEnglish_RecognizesCasualIndonesian()
    {
        Assert.False(NaraAssistantService.DetectIsEnglish("lu lihat apa nih di layar?", "en_US"));
        Assert.False(NaraAssistantService.DetectIsEnglish("pencet play dong gak jalan nih", "en_US"));
        Assert.False(NaraAssistantService.DetectIsEnglish("geser kanan yg trending", "en_US"));
        Assert.True(NaraAssistantService.DetectIsEnglish("please open the settings screen", "id_ID"));
    }

    [Fact]
    public void NaraAssistantService_V0190FastPaths_AndToolRegistryExist()
    {
        var toolNames = NaraToolRegistry.AllTools.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        foreach (var req in new[]
        {
            "click_element", "drag_mouse", "hover_on_screen", "double_click", "right_click",
            "show_screen_numbers", "click_numbered_element", "set_media_guardian",
            "move_window_to_monitor", "run_voice_routine", "resume_last_watched"
        })
        {
            Assert.Contains(req, toolNames);
        }

        var som = NaraAssistantService.TryMatchDeterministicFastPath("kasih nomor dong", false);
        Assert.NotNull(som);
        Assert.Equal("showScreenNumbers", som!.Intent);

        var somClick = NaraAssistantService.TryMatchDeterministicFastPath("buka nomor 9", false);
        Assert.NotNull(somClick);
        Assert.Equal("clickNumberedElement", somClick!.Intent);
        Assert.Equal(9, somClick.NumberValue);

        var watch = NaraAssistantService.TryMatchDeterministicFastPath("mode nonton", false);
        Assert.NotNull(watch);
        Assert.Equal("runVoiceRoutine", watch!.Intent);
        Assert.Equal("watch", watch.Target);

        var sleep = NaraAssistantService.TryMatchDeterministicFastPath("mode tidur 45 menit", false);
        Assert.NotNull(sleep);
        Assert.Equal("runVoiceRoutine", sleep!.Intent);
        Assert.Equal("sleep", sleep.Target);
        Assert.Equal(45, sleep.NumberValue);
    }

    [Fact]
    public void NaraLiveProxyService_RollingMemory_AndPersonaTone_InjectIntoSetupPayload()
    {
        var tempSecret = Path.Combine(Path.GetTempPath(), $"coredeck_v0190_{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempSecret);
            using var audioSwitcher = new AudioOutputSwitcher();
            using var audioMixer = new AudioMixerService(audioSwitcher);
            using var discord = new DiscordIpcService();
            var proxy = new NaraLiveProxyService(
                store, audioMixer, new InputService(), new WindowManagerService(),
                discord, new ScreenshotService(), new FileTransferService());

            proxy.RecordRollingTurn("ini web apa?", "Lagi di Miruro nonton Kanata no Astra.");
            var memBlock = proxy.FormatRollingMemoryBlock();
            Assert.Contains("Miruro", memBlock);

            var casualSetup = NaraLiveProxyService.BuildSetupPayload(
                "models/gemini-2.5-flash-native-audio-preview-12-2025",
                isEn: false,
                personaTone: "casual",
                rollingMemoryBlock: memBlock);
            Assert.Contains("casual Windows PC companion", casualSetup);
            Assert.Contains("ACTION-FIRST", casualSetup);
            Assert.Contains("SCREEN SUMMARY RULE", casualSetup);
            Assert.Contains("Miruro", casualSetup);

            var neutralSetup = NaraLiveProxyService.BuildSetupPayload(
                "models/gemini-2.5-flash-native-audio-preview-12-2025",
                isEn: false,
                personaTone: "neutral");
            Assert.Contains("calm, polite", neutralSetup);
        }
        finally
        {
            try { if (File.Exists(tempSecret)) File.Delete(tempSecret); } catch { }
        }
    }
}
