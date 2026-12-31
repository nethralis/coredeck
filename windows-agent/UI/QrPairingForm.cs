using System.Drawing;
using System.Windows.Forms;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using QRCoder;

namespace CoreDeck.Agent.UI;

public sealed class QrPairingForm : Form
{
    private readonly PairingService _pairingService;
    private readonly int _port;
    private readonly PictureBox _qrBox;
    private readonly Label _statusLabel;
    private readonly Label _infoLabel;
    private readonly Button _refreshButton;
    private readonly System.Windows.Forms.Timer _countdownTimer;
    private PairingSession? _currentSession;

    public QrPairingForm(PairingService pairingService, int port)
    {
        _pairingService = pairingService;
        _port = port;

        Text = "Qove — Pair New Device";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(360, 470);
        BackColor = Color.FromArgb(28, 27, 26);
        ForeColor = Color.FromArgb(237, 230, 218);

        var title = new Label
        {
            Text = "Scan QR di Qove Android",
            Font = new Font("Segoe UI", 12, FontStyle.Bold),
            ForeColor = Color.FromArgb(237, 230, 218),
            AutoSize = false,
            TextAlign = ContentAlignment.MiddleCenter,
            Dock = DockStyle.Top,
            Height = 42
        };

        _qrBox = new PictureBox
        {
            Size = new Size(256, 256),
            Location = new Point(52, 52),
            SizeMode = PictureBoxSizeMode.Zoom,
            BackColor = Color.White
        };

        _statusLabel = new Label
        {
            Location = new Point(20, 322),
            Size = new Size(320, 26),
            TextAlign = ContentAlignment.MiddleCenter,
            Font = new Font("Segoe UI", 10, FontStyle.Bold),
            ForeColor = Color.FromArgb(217, 167, 115)
        };

        _infoLabel = new Label
        {
            Location = new Point(20, 352),
            Size = new Size(320, 48),
            TextAlign = ContentAlignment.MiddleCenter,
            Font = new Font("Segoe UI", 8.5f),
            ForeColor = Color.FromArgb(143, 136, 126)
        };

        _refreshButton = new Button
        {
            Text = "Generate QR Baru",
            Location = new Point(100, 412),
            Size = new Size(160, 36),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(38, 37, 35),
            ForeColor = Color.FromArgb(237, 230, 218)
        };
        _refreshButton.FlatAppearance.BorderColor = Color.FromArgb(58, 56, 53);
        _refreshButton.Click += (_, _) => GenerateNewQr();

        Controls.Add(title);
        Controls.Add(_qrBox);
        Controls.Add(_statusLabel);
        Controls.Add(_infoLabel);
        Controls.Add(_refreshButton);

        _countdownTimer = new System.Windows.Forms.Timer { Interval = 500 };
        _countdownTimer.Tick += (_, _) => UpdateCountdown();

        _pairingService.PairingClaimed += OnPairingClaimed;
        FormClosed += OnFormClosed;

        GenerateNewQr();
        _countdownTimer.Start();
    }

    private void GenerateNewQr()
    {
        var ips = NetworkInterfaceHelper.GetActiveIpv4Addresses();
        _currentSession = _pairingService.CreatePairingSession(Environment.MachineName, ips, _port);

        using var generator = new QRCodeGenerator();
        using var data = generator.CreateQrCode(_currentSession.QrPayloadJson, QRCodeGenerator.ECCLevel.M);
        using var qrCode = new QRCode(data);
        var bmp = qrCode.GetGraphic(8, Color.Black, Color.White, true);

        var oldImg = _qrBox.Image;
        _qrBox.Image = bmp;
        oldImg?.Dispose();

        var ipSummary = ips.Count > 0 ? string.Join(", ", ips) : "USB Only (127.0.0.1)";
        _infoLabel.Text = $"Host: {Environment.MachineName} · Port: {_port}\nIP LAN: {ipSummary}\nQR berlaku sekali pakai (120 detik).";
        UpdateCountdown();
    }

    private void UpdateCountdown()
    {
        if (_currentSession is null) return;
        var remaining = _currentSession.ExpiresAtUtc - DateTimeOffset.UtcNow;
        if (remaining <= TimeSpan.Zero)
        {
            _statusLabel.Text = "QR Expired — klik Generate QR Baru";
            _statusLabel.ForeColor = Color.FromArgb(209, 105, 105);
            _pairingService.CancelActiveSession();
        }
        else
        {
            _statusLabel.Text = $"Aktif · Expired dalam {(int)Math.Ceiling(remaining.TotalSeconds)} dtk";
            _statusLabel.ForeColor = Color.FromArgb(217, 167, 115);
        }
    }

    private void OnPairingClaimed(PairedClientPublicInfo info)
    {
        if (IsDisposed) return;
        try
        {
            BeginInvoke(() =>
            {
                _countdownTimer.Stop();
                MessageBox.Show(
                    this,
                    $"Berhasil pairing dengan {info.DeviceName}!\nCredential tersimpan aman di Windows DPAPI.",
                    "Qove Pairing",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
                Close();
            });
        }
        catch
        {
            // Form closing race.
        }
    }

    private void OnFormClosed(object? sender, FormClosedEventArgs e)
    {
        _countdownTimer.Stop();
        _countdownTimer.Dispose();
        _pairingService.PairingClaimed -= OnPairingClaimed;
        _pairingService.CancelActiveSession();
        _qrBox.Image?.Dispose();
    }
}
