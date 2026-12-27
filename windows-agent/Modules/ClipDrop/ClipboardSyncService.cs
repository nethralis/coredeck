using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Forms;

namespace CoreDeck.Agent.Modules.ClipDrop;

public sealed record ClipboardEntry(
    string Text,
    string Hash,
    string Source,
    DateTimeOffset UpdatedAtUtc);

/// <summary>
/// Event-driven 2-way Windows Clipboard sync using AddClipboardFormatListener (WM_CLIPBOARDUPDATE).
/// Supports 15-item text history AND event-driven Auto-Clip for Win+Shift+S clipboard images!
/// Zero polling timers — idle CPU stays at 0%.
/// </summary>
public sealed class ClipboardSyncService : IDisposable
{
    public const int MaxClipboardTextLength = 256 * 1024; // 256 KB text cap
    private const int MaxHistoryItems = 15;

    private readonly object _gate = new();
    private readonly LinkedList<ClipboardEntry> _history = new();
    private string _lastKnownHash = string.Empty;
    private string _lastKnownImageHash = string.Empty;
    private ClipboardListenerWindow? _listenerWindow;
    private bool _disposed;

    public event Action<ClipboardEntry>? PcClipboardChanged;
    public event Action<byte[]>? PcClipboardImageCaptured;

    public void StartListening()
    {
        if (_listenerWindow is not null) return;
        _listenerWindow = new ClipboardListenerWindow(OnOsClipboardUpdated);
    }

    public ClipboardEntry? GetLatest()
    {
        lock (_gate)
        {
            return _history.First?.Value;
        }
    }

    public IReadOnlyList<ClipboardEntry> GetHistory()
    {
        lock (_gate)
        {
            return _history.ToList();
        }
    }

    public static string ComputeTextHash(string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        var hash = SHA256.HashData(bytes);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    /// <summary>
    /// Pushes text received from Android into the Windows clipboard without triggering an echo broadcast.
    /// </summary>
    public (bool Success, ClipboardEntry? Entry, string? Error) PushFromRemote(string? text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return (false, null, "Teks clipboard kosong.");
        }

        var normalized = text.Length > MaxClipboardTextLength
            ? text[..MaxClipboardTextLength]
            : text;

        var hash = ComputeTextHash(normalized);
        lock (_gate)
        {
            // Record hash BEFORE setting OS clipboard so WM_CLIPBOARDUPDATE ignores our own write.
            _lastKnownHash = hash;
        }

        if (!TrySetWindowsClipboardText(normalized))
        {
            return (false, null, "Gagal menulis ke Windows Clipboard.");
        }

        var entry = RecordEntry(normalized, hash, "remote");
        return (true, entry, null);
    }

    /// <summary>
    /// Reads current Windows clipboard text on-demand (e.g., if user opens ClipDrop before first copy event).
    /// </summary>
    public ClipboardEntry? ReadCurrentFromOs()
    {
        var text = TryGetWindowsClipboardText();
        if (string.IsNullOrEmpty(text)) return GetLatest();

        var capped = text.Length > MaxClipboardTextLength ? text[..MaxClipboardTextLength] : text;
        var hash = ComputeTextHash(capped);

        lock (_gate)
        {
            if (string.Equals(_lastKnownHash, hash, StringComparison.Ordinal) && _history.First is not null)
            {
                return _history.First.Value;
            }
            _lastKnownHash = hash;
        }

        return RecordEntry(capped, hash, "pc");
    }

    /// <summary>
    /// Processes an incoming OS clipboard text value with loop-prevention deduplication.
    /// Exposed internally/publicly for deterministic unit testing.
    /// </summary>
    public ClipboardEntry? ProcessOsClipboardText(string? text)
    {
        if (string.IsNullOrEmpty(text)) return null;

        var capped = text.Length > MaxClipboardTextLength ? text[..MaxClipboardTextLength] : text;
        var hash = ComputeTextHash(capped);

        lock (_gate)
        {
            if (string.Equals(_lastKnownHash, hash, StringComparison.Ordinal))
            {
                return null;
            }
            _lastKnownHash = hash;
        }

        var entry = RecordEntry(capped, hash, "pc");
        PcClipboardChanged?.Invoke(entry);
        return entry;
    }

    private void OnOsClipboardUpdated()
    {
        var text = TryGetWindowsClipboardText();
        if (!string.IsNullOrEmpty(text))
        {
            ProcessOsClipboardText(text);
            return;
        }

        if (PcClipboardImageCaptured is not null)
        {
            var imgBytes = TryGetWindowsClipboardImageJpeg();
            if (imgBytes is not null && imgBytes.Length > 256)
            {
                var imgHash = Convert.ToHexString(SHA256.HashData(imgBytes)).ToLowerInvariant();
                lock (_gate)
                {
                    if (string.Equals(_lastKnownImageHash, imgHash, StringComparison.Ordinal)) return;
                    _lastKnownImageHash = imgHash;
                }
                PcClipboardImageCaptured?.Invoke(imgBytes);
            }
        }
    }

    private static byte[]? TryGetWindowsClipboardImageJpeg()
    {
        byte[]? result = null;
        RunOnSta(() =>
        {
            try
            {
                if (!Clipboard.ContainsImage()) return;
                using var img = Clipboard.GetImage();
                if (img is null) return;
                using var ms = new MemoryStream();
                var jpeg = ImageCodecInfo.GetImageEncoders().FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
                if (jpeg is not null)
                {
                    using var ep = new EncoderParameters(1);
                    ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 88L);
                    img.Save(ms, jpeg, ep);
                }
                else
                {
                    img.Save(ms, ImageFormat.Jpeg);
                }
                result = ms.ToArray();
            }
            catch { }
        });
        return result;
    }

    private ClipboardEntry RecordEntry(string text, string hash, string source)
    {
        var entry = new ClipboardEntry(text, hash, source, DateTimeOffset.UtcNow);
        lock (_gate)
        {
            _history.AddFirst(entry);
            while (_history.Count > MaxHistoryItems)
            {
                _history.RemoveLast();
            }
        }
        return entry;
    }

    private static string? TryGetWindowsClipboardText()
    {
        string? result = null;
        RunOnSta(() =>
        {
            try
            {
                if (Clipboard.ContainsText(TextDataFormat.UnicodeText))
                {
                    result = Clipboard.GetText(TextDataFormat.UnicodeText);
                }
            }
            catch
            {
                // Clipboard may be momentarily locked by another process.
            }
        });
        return result;
    }

    private static bool TrySetWindowsClipboardText(string text)
    {
        bool ok = false;
        RunOnSta(() =>
        {
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    Clipboard.SetText(text, TextDataFormat.UnicodeText);
                    ok = true;
                    return;
                }
                catch
                {
                    Thread.Sleep(40);
                }
            }
        });
        return ok;
    }

    private static void RunOnSta(Action action)
    {
        if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA)
        {
            action();
            return;
        }

        var thread = new Thread(() => action())
        {
            IsBackground = true
        };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join(1500);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _listenerWindow?.Dispose();
        _listenerWindow = null;
    }

    private sealed class ClipboardListenerWindow : NativeWindow, IDisposable
    {
        private const int WmClipboardUpdate = 0x031D;
        private static readonly IntPtr HwndMessage = new(-3);

        private readonly Action _onUpdate;
        private bool _registered;

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool AddClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

        public ClipboardListenerWindow(Action onUpdate)
        {
            _onUpdate = onUpdate;
            CreateHandle(new CreateParams
            {
                Caption = "CoreDeck.ClipboardListener",
                Parent = HwndMessage
            });

            if (Handle != IntPtr.Zero)
            {
                _registered = AddClipboardFormatListener(Handle);
            }
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WmClipboardUpdate)
            {
                _onUpdate();
            }
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (_registered && Handle != IntPtr.Zero)
            {
                RemoveClipboardFormatListener(Handle);
                _registered = false;
            }
            if (Handle != IntPtr.Zero)
            {
                DestroyHandle();
            }
        }
    }
}
