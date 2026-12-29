using System.Collections.Concurrent;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace CoreDeck.Agent.Core.Diagnostics;

/// <summary>
/// Unified, secret-redacted diagnostic logger & ZIP exporter for %LOCALAPPDATA%\CoreDeck\logs\.
/// Handles client_latency.log, extension.log, and redacted ZIP bundling (last 200 lines per log).
/// </summary>
public static class CoreDeckDiagnosticsLogger
{
    private static readonly ConcurrentDictionary<string, object> FileLocks = new(StringComparer.OrdinalIgnoreCase);

    private static readonly Regex SecretPattern = new(
        @"(?:AIzaSy[A-Za-z0-9_\-]{10,}|gsk_[A-Za-z0-9_\-]{10,}|sk-or-v1-[A-Za-z0-9_\-]{10,}|gh[pousr]_[A-Za-z0-9_\-]{10,}|(?:Bearer\s+)[A-Za-z0-9._\-]{12,}|(?:""?(?:apiKey|clientSecret|client_secret|authorization|token|secret)""?\s*[:=]\s*""?)[^\s""',}&]{6,})",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static string LogsDirectory => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "logs");

    public static string Redact(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        var flat = text.Replace('\r', ' ').Replace('\n', ' ');
        return SecretPattern.Replace(flat, "[REDACTED]");
    }

    public static void AppendLine(string fileName, string message, long maxBytes = 512 * 1024)
    {
        try
        {
            var dir = LogsDirectory;
            Directory.CreateDirectory(dir);
            var path = Path.Combine(dir, fileName);
            var safe = Redact(message);
            var line = $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff}] {safe}{Environment.NewLine}";
            var gate = FileLocks.GetOrAdd(fileName, _ => new object());
            lock (gate)
            {
                if (File.Exists(path) && new FileInfo(path).Length > maxBytes)
                {
                    File.WriteAllText(path, line, Encoding.UTF8);
                }
                else
                {
                    File.AppendAllText(path, line, Encoding.UTF8);
                }
            }
        }
        catch { }
    }

    public static int AppendClientLatencyBatch(JsonElement root)
    {
        int written = 0;
        if (root.TryGetProperty("samples", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in arr.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                AppendSingleClientLatency(item);
                written++;
                if (written >= 64) break;
            }
        }
        else if (root.ValueKind == JsonValueKind.Object)
        {
            AppendSingleClientLatency(root);
            written = 1;
        }
        return written;
    }

    private static void AppendSingleClientLatency(JsonElement item)
    {
        var pingMs = ReadNum(item, "pingMs");
        var decMs = ReadNum(item, "decodeMs");
        var qDepth = ReadNum(item, "queueDepth");
        var drop = ReadNum(item, "droppedFrames");
        var kbps = ReadNum(item, "bitrateKbps");
        var wifiLock = item.TryGetProperty("wifiLock", out var wl) && wl.ValueKind == JsonValueKind.True;
        var thermal = item.TryGetProperty("thermalStatus", out var th) && th.ValueKind == JsonValueKind.String
            ? th.GetString()
            : "unknown";
        var transport = item.TryGetProperty("transport", out var tr) && tr.ValueKind == JsonValueKind.String
            ? tr.GetString()
            : "lan";

        AppendLine(
            "client_latency.log",
            $"CLIENT_LATENCY transport={transport} pingMs={pingMs} decodeMs={decMs} queueDepth={qDepth} dropped={drop} bitrateKbps={kbps} wifiLock={wifiLock} thermal={thermal}");
    }

    public static void AppendExtensionLog(JsonElement root)
    {
        var reqId = ReadStr(root, "reqId") ?? "-";
        var cmd = ReadStr(root, "command") ?? "-";
        var ok = !root.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
        var durMs = ReadNum(root, "durationMs");
        var framesOk = ReadNum(root, "framesOk");
        var framesFailed = ReadNum(root, "framesFailed");
        var swAgeMs = ReadNum(root, "swAgeMs");
        var lastPongMs = ReadNum(root, "lastPongMs");
        var err = ReadStr(root, "error");
        var errPart = string.IsNullOrWhiteSpace(err) ? string.Empty : $" error=\"{TrimSnippet(err, 160)}\"";

        AppendLine(
            "extension.log",
            $"EXT_CMD reqId={reqId} cmd={cmd} ok={ok} ms={durMs} framesOk={framesOk} framesFailed={framesFailed} swAgeMs={swAgeMs} lastPongMs={lastPongMs}{errPart}");
    }

    public static byte[] BuildExportZipBytes(string agentVersion, int maxLinesPerFile = 200)
    {
        using var ms = new MemoryStream();
        var included = new List<object>();

        using (var zip = new ZipArchive(ms, ZipArchiveMode.Create, leaveOpen: true))
        {
            var dir = LogsDirectory;
            if (Directory.Exists(dir))
            {
                foreach (var filePath in Directory.GetFiles(dir, "*.log").OrderBy(f => f, StringComparer.OrdinalIgnoreCase))
                {
                    var name = Path.GetFileName(filePath);
                    var lines = ReadTailLinesRedacted(filePath, maxLinesPerFile);
                    var entry = zip.CreateEntry(name, CompressionLevel.Optimal);
                    using var sw = new StreamWriter(entry.Open(), Encoding.UTF8);
                    foreach (var line in lines)
                    {
                        sw.WriteLine(line);
                    }
                    included.Add(new { file = name, lines = lines.Count });
                }
            }

            var metaEntry = zip.CreateEntry("meta.json", CompressionLevel.Optimal);
            using (var metaWriter = new StreamWriter(metaEntry.Open(), Encoding.UTF8))
            {
                var metaJson = JsonSerializer.Serialize(new
                {
                    app = "CoreDeck",
                    agentVersion,
                    host = Environment.MachineName,
                    os = Environment.OSVersion.ToString(),
                    exportedAtUtc = DateTimeOffset.UtcNow.ToString("O"),
                    maxLinesPerFile,
                    logs = included
                }, new JsonSerializerOptions { WriteIndented = true });
                metaWriter.Write(metaJson);
            }
        }

        return ms.ToArray();
    }

    private static List<string> ReadTailLinesRedacted(string filePath, int maxLines)
    {
        var result = new List<string>();
        try
        {
            using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            var ring = new Queue<string>(Math.Max(16, maxLines));
            string? line;
            while ((line = sr.ReadLine()) is not null)
            {
                if (ring.Count >= maxLines) ring.Dequeue();
                ring.Enqueue(Redact(line));
            }
            result.AddRange(ring);
        }
        catch (Exception ex)
        {
            result.Add($"[read_error: {Redact(ex.Message)}]");
        }
        return result;
    }

    private static string ReadNum(JsonElement el, string prop)
    {
        if (!el.TryGetProperty(prop, out var v)) return "-";
        return v.ValueKind switch
        {
            JsonValueKind.Number => v.GetRawText(),
            JsonValueKind.String => v.GetString() ?? "-",
            _ => "-"
        };
    }

    private static string? ReadStr(JsonElement el, string prop)
    {
        return el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString()
            : null;
    }

    public static string TrimSnippet(string? text, int maxLen = 160)
    {
        var safe = Redact(text).Trim();
        return safe.Length <= maxLen ? safe : safe[..maxLen] + "...";
    }
}
