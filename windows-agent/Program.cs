using System.Runtime.InteropServices;
using System.Windows.Forms;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.Guard;
using CoreDeck.Agent.Modules.Media;
using CoreDeck.Agent.Modules.Monitor;
using CoreDeck.Agent.Modules.WhatsApp;
using CoreDeck.Agent.UI;

namespace CoreDeck.Agent;

internal static class Program
{
    private const string SingleInstanceMutexName = @"Local\CoreDeck.Agent.SingleInstance.v1";

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetConsoleWindow();

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    private const int SwHide = 0;

    [STAThread]
    private static void Main(string[] args)
    {
        // Handle Windows Explorer right-click "Send to CoreDeck" (--send-file "<path>") immediately,
        // even if another CoreDeck.Agent instance is already running!
        var sendFileIdx = Array.FindIndex(args, a => string.Equals(a, "--send-file", StringComparison.OrdinalIgnoreCase));
        if (sendFileIdx >= 0 && sendFileIdx + 1 < args.Length)
        {
            HandleSendFileCli(args[sendFileIdx + 1]);
            return;
        }

        using var singleInstanceMutex = new Mutex(initiallyOwned: true, SingleInstanceMutexName, out var isFirstInstance);
        if (!isFirstInstance)
        {
            if (args.Contains("--console", StringComparer.OrdinalIgnoreCase))
            {
                Console.WriteLine("CoreDeck Agent sudah berjalan di instance lain.");
            }
            return;
        }

        var consoleMode = args.Contains("--console", StringComparer.OrdinalIgnoreCase);
        var port = ParsePortArg(args) ?? LocalApiHost.DefaultPort;

        var dbStore = new AppDbStore();
        var secretStore = new DpapiSecretStore();
        var pairingService = new PairingService(secretStore);
        var hmacVerifier = new HmacAuthVerifier(secretStore);

        using var audioSwitcher = new AudioOutputSwitcher();
        using var audioMixer = new AudioMixerService(audioSwitcher);
        var powerService = new PowerService();
        var inputService = new InputService();
        var windowManager = new WindowManagerService();
        using var discordIpc = new DiscordIpcService();
        var screenshotService = new ScreenshotService();
        var touchInputService = new TouchInputService();
        var fileTransferService = new FileTransferService();
        using var videoHlsTranscodeService = new VideoHlsTranscodeService();
        var fileBrowserService = new FileBrowserService(hlsTranscoder: videoHlsTranscodeService);
        var browserBridgeService = new BrowserBridgeService(secretStore);
        using var automationsService = new AutomationsService(dbStore, audioMixer, windowManager, inputService, fileTransferService);
        using var deckRouter = new DeckModuleRouter(
            powerService, audioMixer, inputService, windowManager, dbStore,
            discordIpc, secretStore, screenshot: screenshotService, touch: touchInputService, automations: automationsService, browser: browserBridgeService);

        using var clipboardService = new ClipboardSyncService();
        using var clipDropRouter = new ClipDropModuleRouter(
            clipboardService, screenshotService, fileTransferService, fileBrowserService, automationsService, videoHlsTranscodeService);
        automationsService.RunStartupMaintenance();

        using var telemetryService = new HardwareTelemetryService();
        using var monitorEngine = new MonitorEngine(telemetryService, powerService);
        using var monitorRouter = new MonitorModuleRouter(monitorEngine, telemetryService);

        using var alarmService = new AlarmService();
        var webcamService = new WebcamCaptureService();
        using var guardEngine = new GuardEngine(alarmService, webcamService);
        using var guardRouter = new GuardModuleRouter(guardEngine, alarmService, powerService);

        var phoneWebcamService = new PhoneWebcamService(port);
        using var audioStreamService = new AudioStreamService();
        using var phoneMicService = new PhoneMicService(audioSwitcher);
        using var laptopCameraService = new LaptopCameraService();
        var mediaRouter = new MediaModuleRouter(
            phoneWebcamService, touchInputService, audioStreamService, phoneMicService, laptopCameraService);

        using var refrytService = new RefrytService(audioMixer: audioMixer);
        var taskManagerService = new TaskManagerService();
        var obsControlService = new ObsControlService(phoneWebcamService);
        using var appsRouter = new AppsModuleRouter(
            refrytService, taskManagerService, obsControlService, browserBridgeService, inputService, deckRouter.Nara);

        using var waTransport = new WhatsAppSidecarTransport();
        using var waService = new WhatsAppService(waTransport, dbStore, deckRouter.Nara, fileBrowserService, fileTransferService);
        using var waRouter = new WhatsAppModuleRouter(waService);
        deckRouter.Nara.AttachWhatsAppService(waService);

        var naraLiveProxy = new NaraLiveProxyService(
            secretStore, audioMixer, inputService, windowManager, discordIpc,
            screenshotService, fileTransferService, browserBridgeService, refrytService,
            () => deckRouter.GetPersistedScrollStep(),
            dbStore,
            deckRouter.Nara,
            touchInputService,
            audioStreamService,
            phoneMicService);
        naraLiveProxy.AttachCoreDeckBridge(
            getStatus: () =>
            {
                var mixer = audioMixer.GetSnapshot();
                var routing = audioStreamService.GetStatus();
                var mic = phoneMicService.GetStatus();
                var cam = laptopCameraService.GetStatus();
                var displays = SecondScreenService.ListDisplays();
                var shortcuts = dbStore.ListShortcuts();
                var bridge = browserBridgeService.GetStatus();
                return Task.FromResult<object>(new
                {
                    ok = true,
                    version = LocalApiHost.AgentVersion,
                    audioOutput = routing.Mode,
                    volumePercent = mixer.MasterVolumePercent,
                    muted = mixer.MasterMuted,
                    phoneMicStreaming = mic.Streaming,
                    phoneMicLoopback = mic.LoopbackEnabled,
                    vbCableDetected = mic.VbCableDetected,
                    pcCameraAvailable = cam.Available,
                    pcCameraStreaming = cam.Streaming,
                    pcCameraRecording = cam.Recording,
                    displayCount = displays.Count,
                    shortcutsCount = shortcuts.Count,
                    extension = bridge
                });
            },
            setLoopback: enabled =>
            {
                var st = phoneMicService.SetLoopback(enabled);
                return Task.FromResult<object>(new
                {
                    ok = true,
                    loopbackEnabled = st.LoopbackEnabled,
                    streaming = st.Streaming
                });
            },
            takeCameraPhoto: async () =>
            {
                var res = await laptopCameraService.TakePhotoAsync();
                return new
                {
                    ok = res.Ok,
                    fileName = res.FileName,
                    path = res.Path,
                    sizeBytes = res.SizeBytes,
                    error = res.Error
                };
            },
            toggleCameraRecord: async start =>
            {
                var currentlyRecording = laptopCameraService.GetStatus().Recording;
                var wantStart = start ?? !currentlyRecording;
                var res = wantStart
                    ? await laptopCameraService.StartRecordingAsync()
                    : await laptopCameraService.StopRecordingAsync();
                return new
                {
                    ok = res.Ok,
                    recording = res.Recording,
                    fileName = res.FileName,
                    path = res.Path,
                    error = res.Error
                };
            },
            setDisplayMode: mode =>
            {
                var res = SecondScreenService.SetDisplayProjectionMode(mode);
                return Task.FromResult<object>(new
                {
                    ok = res.Ok,
                    mode = res.Mode,
                    error = res.Error
                });
            },
            searchFiles: query =>
            {
                var matches = new List<object>();
                foreach (var root in fileBrowserService.ListRoots())
                {
                    if (!root.Exists) continue;
                    var page = fileBrowserService.BrowsePaged(root.Id, null, query, 0, 8);
                    if (!page.Ok) continue;
                    foreach (var entry in page.Entries)
                    {
                        matches.Add(new
                        {
                            root = root.Id,
                            name = entry.Name,
                            path = entry.RelativePath,
                            isDirectory = entry.IsDirectory,
                            sizeBytes = entry.SizeBytes
                        });
                        if (matches.Count >= 15) break;
                    }
                    if (matches.Count >= 15) break;
                }
                return Task.FromResult<object>(new
                {
                    ok = true,
                    query,
                    count = matches.Count,
                    results = matches
                });
            },
            reloadExtension: async () =>
            {
                var res = await browserBridgeService.ReloadExtensionAsync();
                return new
                {
                    ok = res.Ok,
                    message = res.Message,
                    error = res.Error
                };
            },
            getSystemStatus: () =>
            {
                // Strictly D3cold-safe (never wakes GTX 1650 Ti): capture CPU/RAM/Battery without polling dGPU,
                // and immediately release sensor handles if Monitor is paused!
                var snap = telemetryService.Capture(includeGpu: false);
                if (monitorEngine.GetStatus().IsPaused)
                {
                    telemetryService.EnsureClosed();
                }
                return Task.FromResult<object>(new
                {
                    ok = true,
                    cpuLoadPercent = snap.CpuLoadPercent,
                    cpuTempC = snap.CpuTempC,
                    gpuPolled = false,
                    dgpuState = "D3cold (sleeping)",
                    gpuTempC = snap.GpuTempC,
                    gpuLoadPercent = snap.GpuLoadPercent,
                    ramUsedGb = snap.RamUsedGb,
                    ramTotalGb = snap.RamTotalGb,
                    ramUsedPercent = snap.RamUsedPercent,
                    batteryPercent = snap.BatteryPercent,
                    isAcPlugged = snap.IsAcPlugged,
                    isCharging = snap.IsCharging
                });
            });
        naraLiveProxy.AttachWhatsAppService(waService);
        deckRouter.AttachNaraLiveProxy(naraLiveProxy);

        var apiHost = new LocalApiHost(
            secretStore, pairingService, hmacVerifier, dbStore, port,
            deckRouter, clipDropRouter, monitorRouter, guardRouter, mediaRouter, appsRouter, waRouter);

        naraLiveProxy.AttachCoreDeckBridge(
            broadcastControl: payload =>
            {
                apiHost.BroadcastState(System.Text.Json.JsonSerializer.Serialize(payload));
                return Task.CompletedTask;
            });

        try
        {
            // Keep main thread synchronously on [STAThread] for WinForms / COM safety.
            apiHost.StartAsync().GetAwaiter().GetResult();

            if (consoleMode)
            {
                var ips = NetworkInterfaceHelper.GetActiveIpv4Addresses();
                Console.WriteLine($"=== CoreDeck Agent v{LocalApiHost.AgentVersion} (Console Mode) ===");
                Console.WriteLine($"Host     : {Environment.MachineName}");
                Console.WriteLine($"Port     : {port}");
                Console.WriteLine($"Active IP: {(ips.Count > 0 ? string.Join(", ", ips) : "(none)")}");
                Console.WriteLine($"DB Path  : {dbStore.DbPath}");
                Console.WriteLine($"DPAPI    : {secretStore.FilePath} ({secretStore.Count} paired device)");
                Console.WriteLine("Tekan Ctrl+C untuk berhenti.");

                var exitEvent = new ManualResetEventSlim(false);
                Console.CancelKeyPress += (_, e) =>
                {
                    e.Cancel = true;
                    exitEvent.Set();
                };
                exitEvent.Wait();
            }
            else
            {
                var consoleHandle = GetConsoleWindow();
                if (consoleHandle != IntPtr.Zero)
                {
                    ShowWindow(consoleHandle, SwHide);
                }

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                clipDropRouter.StartEventListeners();
                guardRouter.StartEventListeners();
                appsRouter.StartWatchers();
                Application.Run(new TrayAppContext(
                    pairingService, secretStore, apiHost, port,
                    fileTransferService.SharedFolderPath, phoneWebcamService, browserBridgeService));
            }
        }
        finally
        {
            apiHost.DisposeAsync().AsTask().GetAwaiter().GetResult();
            singleInstanceMutex.ReleaseMutex();
        }
    }

    private static void HandleSendFileCli(string rawPath)
    {
        try
        {
            var path = rawPath.Trim().Trim('"');
            if (!File.Exists(path)) return;
            var db = new AppDbStore();
            var autoSortRaw = db.GetPref("automation.autoSortFiles");
            var autoSort = !bool.TryParse(autoSortRaw, out var parsed) || parsed;
            var files = new FileTransferService();
            files.ImportLocalFile(path, autoSort: autoSort);
        }
        catch
        {
            // Ignore shell drop errors silently.
        }
    }

    private static int? ParsePortArg(string[] args)
    {
        var arg = args.FirstOrDefault(a => a.StartsWith("--port=", StringComparison.OrdinalIgnoreCase));
        if (arg is null) return null;
        if (int.TryParse(arg.Split('=')[1], out var parsed) && parsed is >= 1024 and <= 65535)
        {
            return parsed;
        }
        return null;
    }
}
