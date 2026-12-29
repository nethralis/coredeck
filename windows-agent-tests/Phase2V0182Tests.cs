using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Media;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase2V0182Tests
{
    private sealed class FakePeakCaptureSwitch : IPhoneMicCaptureSwitch
    {
        public double Peak { get; set; }
        public CaptureDeviceEndpoint? GetDefaultCaptureDevice() =>
            new("dev-realtek", "Microphone Array (Realtek(R) Audio)");
        public CaptureDeviceEndpoint? FindCableOutputCaptureDevice() =>
            new("dev-cable-out", "CABLE Output (VB-Audio Virtual Cable)");
        public bool SetDefaultCaptureDevice(string deviceId) => true;
        public double ReadDefaultCapturePeakLevel() => Peak;
    }

    [Theory]
    [InlineData("undo")]
    [InlineData("batalkan aksi terakhir")]
    [InlineData("buka lagi tab tadi")]
    [InlineData("undo last action")]
    public void FastPath_UndoLastAction_MatchesDeterministically(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("undoLastAction", hit.Intent);
        Assert.Equal("local", hit.Provider);
    }

    [Theory]
    [InlineData("cek status sistem")]
    [InlineData("suhu laptop")]
    [InlineData("status pc")]
    [InlineData("system status")]
    [InlineData("cek baterai")]
    [InlineData("cek ram")]
    public void FastPath_GetSystemStatus_MatchesDeterministically(string input)
    {
        var hit = NaraAssistantService.TryMatchDeterministicFastPath(input, isEn: false);
        Assert.NotNull(hit);
        Assert.True(hit!.Ok);
        Assert.Equal("getSystemStatus", hit.Intent);
        Assert.Equal("local", hit.Provider);
    }

    [Fact]
    public async Task NaraLiveProxyService_UndoLastAction_RestoresAudioOutput_AndHandlesEmptyStack()
    {
        var tempSecret = Path.Combine(Path.GetTempPath(), $"coredeck_v0182_sec_{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempSecret);
            using var audioStream = new AudioStreamService();
            using var audioSwitcher = new AudioOutputSwitcher();
            using var audioMixer = new AudioMixerService(audioSwitcher);
            using var discord = new DiscordIpcService();
            var proxy = new NaraLiveProxyService(
                store,
                audioMixer,
                new InputService(),
                new WindowManagerService(),
                discord,
                new ScreenshotService(),
                new FileTransferService(),
                audioStream: audioStream);

            // Empty stack -> honest ok=false
            var (emptyOk, _) = await proxy.ExecuteLiveToolAsync("undo_last_action", null, CancellationToken.None);
            Assert.False(emptyOk);

            // Switch audio output pc -> phone, then undo -> restores pc!
            using var setArgs = JsonDocument.Parse("""{"mode":"phone"}""");
            var (setOk, _) = await proxy.ExecuteLiveToolAsync("set_audio_output", setArgs.RootElement, CancellationToken.None);
            Assert.True(setOk);
            Assert.Equal("phone", audioStream.GetStatus().Mode);
            Assert.True(proxy.HasUndoAction);

            var (undoOk, undoMsg) = await proxy.ExecuteLiveToolAsync("undo_last_action", null, CancellationToken.None);
            Assert.True(undoOk);
            Assert.Equal("pc", audioStream.GetStatus().Mode);
            Assert.Contains("pc", undoMsg, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            try { if (File.Exists(tempSecret)) File.Delete(tempSecret); } catch { }
        }
    }

    [Fact]
    public async Task NaraLiveProxyService_GetSystemStatus_ReportsD3ColdSafeTelemetry()
    {
        var tempSecret = Path.Combine(Path.GetTempPath(), $"coredeck_v0182_sys_{Guid.NewGuid():N}.bin");
        try
        {
            var store = new DpapiSecretStore(tempSecret);
            using var audioSwitcher = new AudioOutputSwitcher();
            using var audioMixer = new AudioMixerService(audioSwitcher);
            using var discord = new DiscordIpcService();
            var proxy = new NaraLiveProxyService(
                store,
                audioMixer,
                new InputService(),
                new WindowManagerService(),
                discord,
                new ScreenshotService(),
                new FileTransferService());

            proxy.AttachCoreDeckBridge(getSystemStatus: () => Task.FromResult<object>(new
            {
                ok = true,
                cpuLoadPercent = 18.0,
                cpuTempC = 49.5,
                gpuPolled = false,
                dgpuState = "D3cold (sleeping)",
                ramUsedGb = 8.4,
                ramTotalGb = 16.0,
                ramUsedPercent = 52.5,
                batteryPercent = 85,
                isAcPlugged = true,
                isCharging = true
            }));

            var (ok, summary) = await proxy.ExecuteLiveToolAsync("get_system_status", null, CancellationToken.None, isEn: false);
            Assert.True(ok);
            Assert.Contains("49.5", summary);
            Assert.Contains("53%", summary);
            Assert.Contains("8.4/16.0 GB", summary);
            Assert.Contains("85%", summary);
            Assert.Contains("D3cold", summary);
        }
        finally
        {
            try { if (File.Exists(tempSecret)) File.Delete(tempSecret); } catch { }
        }
    }

    [Fact]
    public void PhoneMicService_LiveDiagnostic_ReportsVbCableDefaultMicAndLiveVolumeMeter()
    {
        var fakeCap = new FakePeakCaptureSwitch { Peak = 0.25 };
        IReadOnlyList<PhoneMicDeviceInfo> FakeOutputs() => new[]
        {
            new PhoneMicDeviceInfo(0, "CABLE Input (VB-Audio Virtual Cable)", true)
        };

        using var svc = new PhoneMicService(captureSwitch: fakeCap, outputDeviceLister: FakeOutputs);
        var diag = svc.GetLiveDiagnostic();
        Assert.True(diag.VbCableDetected);
        Assert.Equal("Microphone Array (Realtek(R) Audio)", diag.ActiveDefaultCaptureDevice);
        Assert.InRange(diag.LiveLevel, 0.24, 0.26);
        Assert.InRange(diag.LiveDb, -13.0, -11.5);

        // High-amplitude PCM16 stream raises live meter peak cleanly
        svc.Start();
        var loudPcm = new byte[320];
        for (int i = 0; i < loudPcm.Length; i += 2)
        {
            short sample = 16384; // 0.5 amplitude
            loudPcm[i] = (byte)(sample & 0xFF);
            loudPcm[i + 1] = (byte)((sample >> 8) & 0xFF);
        }
        svc.FeedPcm16(loudPcm, loudPcm.Length);
        var activeDiag = svc.GetLiveDiagnostic();
        Assert.True(activeDiag.LiveLevel > 0.7);
        Assert.True(activeDiag.LiveDb > -4.0);
        svc.Stop();
    }

    [Fact]
    public void NaraToolRegistry_ContainsPhase2Tools()
    {
        var names = NaraToolRegistry.AllTools.Select(t => t.Name).ToHashSet(StringComparer.Ordinal);
        Assert.Contains("undo_last_action", names);
        Assert.Contains("get_system_status", names);
    }
}
