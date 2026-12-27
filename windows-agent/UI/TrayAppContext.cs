using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Update;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;

namespace CoreDeck.Agent.UI;

public sealed class TrayAppContext : ApplicationContext
{
    private readonly NotifyIcon _trayIcon;
    private readonly PairingService _pairingService;
    private readonly DpapiSecretStore _secretStore;
    private readonly LocalApiHost _apiHost;
    private readonly int _port;
    private readonly string? _clipDropFolder;
    private readonly PhoneWebcamService? _phoneWebcam;
    private readonly BrowserBridgeService? _browserBridge;
    private readonly SelfUpdaterService _updaterService;
    private QrPairingForm? _activeQrForm;
    private bool _checkingUpdates;

    public TrayAppContext(
        PairingService pairingService,
        DpapiSecretStore secretStore,
        LocalApiHost apiHost,
        int port,
        string? clipDropFolder = null,
        PhoneWebcamService? phoneWebcam = null,
        BrowserBridgeService? browserBridge = null)
    {
        _pairingService = pairingService;
        _secretStore = secretStore;
        _apiHost = apiHost;
        _port = port;
        _clipDropFolder = clipDropFolder;
        _phoneWebcam = phoneWebcam;
        _browserBridge = browserBridge;
        _updaterService = new SelfUpdaterService(LocalApiHost.AgentVersion);

        var menu = new ContextMenuStrip();

        var headerItem = new ToolStripMenuItem($"CoreDeck Agent v{LocalApiHost.AgentVersion}")
        {
            Enabled = false
        };
        menu.Items.Add(headerItem);
        menu.Items.Add(new ToolStripSeparator());

        var pairItem = new ToolStripMenuItem("Pair New Device (QR)...", null, (_, _) => ShowPairingForm());
        var usbItem = new ToolStripMenuItem("Setup USB Bridge (adb reverse)", null, async (_, _) => await RunUsbBridgeAsync());
        var filesFolderItem = new ToolStripMenuItem("Open CoreDeck Files Folder", null, (_, _) => OpenClipDropFolder());
        var sendToItem = new ToolStripMenuItem("Enable 'Send to CoreDeck' Right-Click Menu")
        {
            Checked = WindowsContextMenuService.IsRegistered(),
            CheckOnClick = true
        };
        sendToItem.Click += (_, _) =>
        {
            var (ok, msg) = WindowsContextMenuService.SetRegistered(sendToItem.Checked);
            if (!ok) sendToItem.Checked = WindowsContextMenuService.IsRegistered();
            _trayIcon?.ShowBalloonTip(2500, "CoreDeck Explorer Menu", msg, ok ? ToolTipIcon.Info : ToolTipIcon.Warning);
        };
        var obsUrlItem = new ToolStripMenuItem("Copy OBS Phone Webcam URL", null, (_, _) => CopyObsWebcamUrl());
        var browserTokenItem = new ToolStripMenuItem("Copy Browser Extension Token", null, (_, _) => CopyBrowserExtensionToken());
        var statusItem = new ToolStripMenuItem("Status & Active IP...", null, (_, _) => ShowStatusDialog());
        var updateItem = new ToolStripMenuItem("Check for Updates...", null, async (_, _) => await CheckForUpdatesAsync());
        var exitItem = new ToolStripMenuItem("Exit CoreDeck", null, (_, _) => ExitThread());

        menu.Items.Add(pairItem);
        menu.Items.Add(usbItem);
        menu.Items.Add(filesFolderItem);
        menu.Items.Add(sendToItem);
        menu.Items.Add(obsUrlItem);
        menu.Items.Add(browserTokenItem);
        menu.Items.Add(statusItem);
        menu.Items.Add(updateItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(exitItem);

        _trayIcon = new NotifyIcon
        {
            Icon = CreateCoreDeckIcon(),
            Text = $"CoreDeck v{LocalApiHost.AgentVersion} (Port {_port})",
            ContextMenuStrip = menu,
            Visible = true
        };
        _trayIcon.DoubleClick += (_, _) => ShowPairingForm();
    }

    private void ShowPairingForm()
    {
        if (_activeQrForm is not null && !_activeQrForm.IsDisposed)
        {
            _activeQrForm.Activate();
            return;
        }

        _activeQrForm = new QrPairingForm(_pairingService, _port);
        _activeQrForm.FormClosed += (_, _) => _activeQrForm = null;
        _activeQrForm.Show();
    }

    private async Task RunUsbBridgeAsync()
    {
        var result = await UsbAdbBridge.SetupReverseAsync(_port);
        _trayIcon.ShowBalloonTip(
            3000,
            "CoreDeck USB Bridge",
            result.Message,
            result.Success ? ToolTipIcon.Info : ToolTipIcon.Warning);
    }

    private void OpenClipDropFolder()
    {
        if (string.IsNullOrWhiteSpace(_clipDropFolder)) return;
        try
        {
            Directory.CreateDirectory(_clipDropFolder);
            Process.Start(new ProcessStartInfo
            {
                FileName = _clipDropFolder,
                UseShellExecute = true
            });
        }
        catch
        {
            // Ignore shell open errors.
        }
    }

    private void CopyBrowserExtensionToken()
    {
        if (_browserBridge is null) return;
        try
        {
            var token = _browserBridge.EnsureAuthToken();
            Clipboard.SetText(token);
            _trayIcon.ShowBalloonTip(
                2500,
                "Browser Extension Token Disalin",
                "Paste token ke popup CoreDeck Browser Extension di Helium/Chrome.",
                ToolTipIcon.Info);
        }
        catch { }
    }

    private void CopyObsWebcamUrl()
    {
        var st = _phoneWebcam?.GetStatus();
        if (st is null || !st.IsStreaming || string.IsNullOrEmpty(st.LocalViewerUrl))
        {
            _trayIcon.ShowBalloonTip(
                2500,
                "CoreDeck Phone Webcam",
                "Mulai stream Phone Webcam dari HP dulu untuk mendapatkan URL OBS.",
                ToolTipIcon.Info);
            return;
        }

        try
        {
            Clipboard.SetText(st.LocalViewerUrl);
            _trayIcon.ShowBalloonTip(
                2500,
                "OBS Browser Source URL Disalin",
                "Paste URL ke OBS Browser Source lalu aktifkan OBS Virtual Camera.",
                ToolTipIcon.Info);
        }
        catch
        {
            // Ignore clipboard contention.
        }
    }

    private async Task CheckForUpdatesAsync()
    {
        if (_checkingUpdates) return;
        _checkingUpdates = true;
        try
        {
            _trayIcon.ShowBalloonTip(
                2000,
                "CoreDeck Updater",
                $"Memeriksa update terbaru (saat ini v{LocalApiHost.AgentVersion})...",
                ToolTipIcon.Info);

            var release = await _updaterService.CheckLatestReleaseAsync();
            if (release is null)
            {
                MessageBox.Show(
                    "Belum ditemukan paket Windows Agent di GitHub Release terbaru.",
                    "CoreDeck Updater",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
                return;
            }

            if (!release.IsNewerThanCurrent)
            {
                MessageBox.Show(
                    $"CoreDeck Agent v{LocalApiHost.AgentVersion} sudah versi terbaru.\n(Release terbaru di GitHub: {release.TagName})",
                    "CoreDeck Updater",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
                return;
            }

            var shaLabel = !string.IsNullOrWhiteSpace(release.ExpectedSha256)
                ? "SHA-256: Tersedia (akan diverifikasi otomatis)"
                : "SHA-256: Tidak tercantum di release ini";

            var confirm = MessageBox.Show(
                $"Versi baru tersedia: {release.TagName}\n" +
                $"Versi saat ini: v{LocalApiHost.AgentVersion}\n" +
                $"{shaLabel}\n\n" +
                $"Download, timpa file Agent, dan restart otomatis sekarang?",
                "Update CoreDeck Agent",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Question);

            if (confirm != DialogResult.Yes) return;

            _trayIcon.ShowBalloonTip(
                3000,
                "CoreDeck Updater",
                $"Mengunduh {release.AssetName} ({release.TagName})...",
                ToolTipIcon.Info);

            var result = await _updaterService.DownloadAndStageUpdateAsync(release);
            if (!result.Success)
            {
                MessageBox.Show(
                    result.Message,
                    "Update Gagal",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Warning);
                return;
            }

            _trayIcon.ShowBalloonTip(
                2500,
                "CoreDeck Updater",
                result.Message,
                ToolTipIcon.Info);

            // Exit current tray process cleanly so the detached helper replaces binaries and restarts Agent.
            ExitThread();
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                $"Gagal memeriksa update dari GitHub:\n{ex.Message}",
                "CoreDeck Updater",
                MessageBoxButtons.OK,
                MessageBoxIcon.Warning);
        }
        finally
        {
            _checkingUpdates = false;
        }
    }

    private void ShowStatusDialog()
    {
        var ips = NetworkInterfaceHelper.GetActiveIpv4Addresses();
        var ipText = ips.Count > 0 ? string.Join("\n  • ", ips) : "(Tidak ada IPv4 LAN aktif)";
        var pairedCount = _secretStore.Count;
        var wsCount = _apiHost.ConnectedWebSocketCount;

        MessageBox.Show(
            $"Version: v{LocalApiHost.AgentVersion}\n" +
            $"Host: {Environment.MachineName}\n" +
            $"Port: {_port}\n" +
            $"Paired Devices (DPAPI): {pairedCount}\n" +
            $"Active WebSocket: {wsCount}\n\n" +
            $"Active LAN IPv4:\n  • {ipText}",
            "CoreDeck Status",
            MessageBoxButtons.OK,
            MessageBoxIcon.Information);
    }

    private static Icon CreateCoreDeckIcon()
    {
        try
        {
            using var stream = typeof(TrayAppContext).Assembly
                .GetManifestResourceStream("CoreDeck.Agent.Assets.coredeck.ico");
            if (stream is not null)
            {
                return new Icon(stream, new Size(32, 32));
            }
        }
        catch { }

        try
        {
            var exePath = Environment.ProcessPath;
            if (!string.IsNullOrWhiteSpace(exePath) && File.Exists(exePath))
            {
                var assoc = Icon.ExtractAssociatedIcon(exePath);
                if (assoc is not null) return assoc;
            }
        }
        catch { }

        using var bmp = new Bitmap(32, 32);
        using var g = Graphics.FromImage(bmp);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.Transparent);
        using var bgBrush = new SolidBrush(Color.FromArgb(20, 22, 27));
        using var borderPen = new Pen(Color.FromArgb(16, 185, 129), 2.5f);
        g.FillEllipse(bgBrush, 2, 2, 28, 28);
        g.DrawEllipse(borderPen, 2, 2, 28, 28);
        return Icon.FromHandle(bmp.GetHicon());
    }

    protected override void ExitThreadCore()
    {
        _activeQrForm?.Close();
        _trayIcon.Visible = false;
        _trayIcon.Dispose();
        base.ExitThreadCore();
    }
}
