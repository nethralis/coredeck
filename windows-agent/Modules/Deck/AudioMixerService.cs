using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record AudioOutputDeviceInfo(
    string Id,
    string Name,
    bool IsDefault);

public sealed record AudioAppSessionInfo(
    int Pid,
    string Name,
    int VolumePercent,
    bool Muted,
    bool IsActive);

public sealed record AudioMasterAndMicState(
    int MasterVolumePercent,
    bool MasterMuted,
    bool HasMicrophone,
    bool MicMuted);

public sealed record AudioMixerSnapshot(
    int MasterVolumePercent,
    bool MasterMuted,
    bool HasMicrophone,
    bool MicMuted,
    string? DefaultOutputId,
    IReadOnlyList<AudioOutputDeviceInfo> OutputDevices,
    IReadOnlyList<AudioAppSessionInfo> Sessions);

/// <summary>
/// On-demand NAudio mixer service — zero background polling so idle CPU remains ~0%.
/// Optimized for sub-10ms responses: PID dedup before name lookup, QueryFullProcessImageName + PID cache,
/// strict COM RCW disposal, ~1ms GetMasterAndMicState(), and 650ms snapshot micro-cache.
/// </summary>
public sealed class AudioMixerService : IDisposable
{
    private const long SnapshotCacheTtlMs = 650;
    private const long PidNameCacheTtlMs = 30_000;
    private const uint ProcessQueryLimitedInformation = 0x1000;

    private readonly AudioOutputSwitcher _outputSwitcher;
    private readonly object _cacheLock = new();
    private AudioMixerSnapshot? _cachedSnapshot;
    private long _cachedSnapshotTickMs;
    private readonly ConcurrentDictionary<int, (string Name, long CachedTickMs)> _pidNameCache = new();
    private readonly object _duckLock = new();
    private int? _preDuckMasterVolumePercent;
    private bool _isPcSpeakerDucked;
    private System.Threading.Timer? _duckFailsafeTimer;
    private CancellationTokenSource? _duckRampCts;

    public AudioMixerService(AudioOutputSwitcher outputSwitcher)
    {
        _outputSwitcher = outputSwitcher;
    }

    public void InvalidateCache()
    {
        lock (_cacheLock)
        {
            _cachedSnapshot = null;
            _cachedSnapshotTickMs = 0;
        }
    }

    /// <summary>
    /// Fast ~1ms master volume + mute + mic mute reader (skips audio session & output device enumeration).
    /// </summary>
    public AudioMasterAndMicState GetMasterAndMicState()
    {
        using var enumerator = new MMDeviceEnumerator();
        int masterVol = 0;
        bool masterMuted = false;
        try
        {
            using var defaultRender = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            masterVol = (int)Math.Round(defaultRender.AudioEndpointVolume.MasterVolumeLevelScalar * 100f);
            masterMuted = defaultRender.AudioEndpointVolume.Mute;
        }
        catch { }

        bool hasMic = false;
        bool micMuted = false;
        using var mic = TryGetDefaultCaptureEndpoint(enumerator);
        if (mic is not null)
        {
            try
            {
                hasMic = true;
                micMuted = mic.AudioEndpointVolume.Mute;
            }
            catch
            {
                hasMic = false;
            }
        }

        return new AudioMasterAndMicState(
            Math.Clamp(masterVol, 0, 100),
            masterMuted,
            hasMic,
            micMuted);
    }

    public AudioMixerSnapshot GetSnapshot(bool forceRefresh = false)
    {
        var nowTick = Environment.TickCount64;
        if (!forceRefresh)
        {
            lock (_cacheLock)
            {
                if (_cachedSnapshot is not null && (nowTick - _cachedSnapshotTickMs) <= SnapshotCacheTtlMs)
                {
                    return _cachedSnapshot;
                }
            }
        }

        using var enumerator = new MMDeviceEnumerator();

        int masterVol = 0;
        bool masterMuted = false;
        string? defaultOutputId = null;
        var outputs = new List<AudioOutputDeviceInfo>();
        var sessions = new List<AudioAppSessionInfo>();

        MMDevice? defaultRender = null;
        try
        {
            defaultRender = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            defaultOutputId = defaultRender.ID;
            masterVol = (int)Math.Round(defaultRender.AudioEndpointVolume.MasterVolumeLevelScalar * 100f);
            masterMuted = defaultRender.AudioEndpointVolume.Mute;

            var sessionCollection = defaultRender.AudioSessionManager.Sessions;
            // 1. Dedup by PID FIRST while strictly disposing every AudioSessionControl COM RCW.
            var rawByPid = new Dictionary<int, (int VolumePercent, bool Muted, bool IsActive, bool IsSystemSounds, string? DisplayName)>();

            for (int i = 0; i < sessionCollection.Count; i++)
            {
                using var session = sessionCollection[i];
                var state = session.State;
                if (state == AudioSessionState.AudioSessionStateExpired) continue;

                var pid = (int)session.GetProcessID;
                var isActive = state == AudioSessionState.AudioSessionStateActive;
                var vol = Math.Clamp((int)Math.Round(session.SimpleAudioVolume.Volume * 100f), 0, 100);
                var muted = session.SimpleAudioVolume.Mute;
                var isSys = pid == 0 || session.IsSystemSoundsSession;

                if (!rawByPid.TryGetValue(pid, out var existing) || (isActive && !existing.IsActive))
                {
                    string? displayName = null;
                    if (!isSys)
                    {
                        try { displayName = session.DisplayName; } catch { }
                    }
                    rawByPid[pid] = (vol, muted, isActive, isSys, displayName);
                }
            }

            // 2. Resolve process name strictly ONCE per deduplicated PID (zero MainWindowTitle / EnumWindows!).
            foreach (var kv in rawByPid)
            {
                var pid = kv.Key;
                var raw = kv.Value;
                var name = ResolveSessionNameCached(pid, raw.IsSystemSounds, raw.DisplayName, nowTick);
                sessions.Add(new AudioAppSessionInfo(pid, name, raw.VolumePercent, raw.Muted, raw.IsActive));
            }

            sessions.Sort((a, b) =>
            {
                var actCmp = b.IsActive.CompareTo(a.IsActive);
                return actCmp != 0 ? actCmp : StringComparer.OrdinalIgnoreCase.Compare(a.Name, b.Name);
            });
        }
        catch
        {
            // No active playback device attached.
        }
        finally
        {
            defaultRender?.Dispose();
        }

        try
        {
            var activeDevices = enumerator.EnumerateAudioEndPoints(DataFlow.Render, DeviceState.Active);
            foreach (var dev in activeDevices)
            {
                using (dev)
                {
                    outputs.Add(new AudioOutputDeviceInfo(
                        dev.ID,
                        dev.FriendlyName,
                        string.Equals(dev.ID, defaultOutputId, StringComparison.OrdinalIgnoreCase)));
                }
            }
        }
        catch
        {
            // Ignore enumeration failure.
        }

        bool hasMic = false;
        bool micMuted = false;
        using var mic = TryGetDefaultCaptureEndpoint(enumerator);
        if (mic is not null)
        {
            try
            {
                hasMic = true;
                micMuted = mic.AudioEndpointVolume.Mute;
            }
            catch
            {
                hasMic = false;
            }
        }

        var snapshot = new AudioMixerSnapshot(
            Math.Clamp(masterVol, 0, 100),
            masterMuted,
            hasMic,
            micMuted,
            defaultOutputId,
            outputs,
            sessions);

        lock (_cacheLock)
        {
            _cachedSnapshot = snapshot;
            _cachedSnapshotTickMs = Environment.TickCount64;
        }

        return snapshot;
    }

    public bool IsPcSpeakerDucked
    {
        get { lock (_duckLock) return _isPcSpeakerDucked; }
    }

    /// <summary>
    /// Computes smooth intermediate volume ramp steps from [fromPercent] to [toPercent]
    /// using ease-out (fade-down) or ease-in-out (fade-up) so volume changes never teleport.
    /// </summary>
    public static int[] BuildVolumeRampSteps(int fromPercent, int toPercent, int steps)
    {
        var clampedSteps = Math.Clamp(steps, 1, 20);
        var from = Math.Clamp(fromPercent, 0, 100);
        var to = Math.Clamp(toPercent, 0, 100);
        if (from == to) return new[] { to };

        var result = new int[clampedSteps];
        var fadingDown = to < from;
        for (int i = 1; i <= clampedSteps; i++)
        {
            double t = (double)i / clampedSteps;
            double eased = fadingDown
                ? 1.0 - Math.Pow(1.0 - t, 2.0) // Crisp ease-out fade-down
                : (t < 0.5 ? 2.0 * t * t : 1.0 - Math.Pow(-2.0 * t + 2.0, 2.0) / 2.0); // Smooth ease-in-out fade-up
            result[i - 1] = i == clampedSteps
                ? to
                : Math.Clamp((int)Math.Round(from + (to - from) * eased), 0, 100);
        }
        return result;
    }

    private void StartVolumeRampAsync(int fromPercent, int toPercent, int steps, int totalDurationMs, CancellationToken ct)
    {
        var seq = BuildVolumeRampSteps(fromPercent, toPercent, steps);
        var stepDelayMs = Math.Max(15, totalDurationMs / Math.Max(1, seq.Length));
        _ = Task.Run(async () =>
        {
            try
            {
                for (int i = 0; i < seq.Length; i++)
                {
                    if (ct.IsCancellationRequested) return;
                    SetMaster(seq[i], mute: null);
                    if (i + 1 < seq.Length)
                    {
                        await Task.Delay(stepDelayMs, ct);
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch { }
        }, ct);
    }

    /// <summary>
    /// Smart Auto-Ducking: smoothly fades PC speaker master volume down to [targetPercent] (15–20%)
    /// over ~270ms (9 steps) while Nara is listening/speaking, with a 25s fail-safe restore timer.
    /// </summary>
    public bool DuckPcSpeaker(int targetPercent = 18)
    {
        var clampedTarget = Math.Clamp(targetPercent, 10, 35);
        int startVol;
        CancellationToken rampToken;
        lock (_duckLock)
        {
            if (_isPcSpeakerDucked)
            {
                _duckFailsafeTimer?.Change(TimeSpan.FromSeconds(25), Timeout.InfiniteTimeSpan);
                return true;
            }
            var cur = GetMasterAndMicState();
            if (cur.MasterMuted || cur.MasterVolumePercent <= clampedTarget)
            {
                return false;
            }
            startVol = cur.MasterVolumePercent;
            _preDuckMasterVolumePercent = startVol;
            _isPcSpeakerDucked = true;
            _duckRampCts?.Cancel();
            _duckRampCts?.Dispose();
            _duckRampCts = new CancellationTokenSource();
            rampToken = _duckRampCts.Token;
            _duckFailsafeTimer?.Dispose();
            _duckFailsafeTimer = new System.Threading.Timer(_ =>
            {
                try { RestorePcSpeakerDuck(); } catch { }
            }, null, TimeSpan.FromSeconds(25), Timeout.InfiniteTimeSpan);
        }
        StartVolumeRampAsync(startVol, clampedTarget, steps: 9, totalDurationMs: 270, rampToken);
        return true;
    }

    /// <summary>
    /// Smoothly fades PC speaker master volume back up over ~480ms (12 steps) to the level saved
    /// prior to [DuckPcSpeaker]. Pass [immediate: true] only during shutdown/dispose.
    /// </summary>
    public bool RestorePcSpeakerDuck(bool immediate = false)
    {
        int? restoreVol;
        CancellationToken rampToken;
        lock (_duckLock)
        {
            if (!_isPcSpeakerDucked) return false;
            restoreVol = _preDuckMasterVolumePercent;
            _preDuckMasterVolumePercent = null;
            _isPcSpeakerDucked = false;
            _duckFailsafeTimer?.Dispose();
            _duckFailsafeTimer = null;
            _duckRampCts?.Cancel();
            _duckRampCts?.Dispose();
            if (immediate)
            {
                _duckRampCts = null;
                rampToken = CancellationToken.None;
            }
            else
            {
                _duckRampCts = new CancellationTokenSource();
                rampToken = _duckRampCts.Token;
            }
        }
        if (!restoreVol.HasValue) return false;
        if (immediate)
        {
            return SetMaster(restoreVol.Value, mute: null);
        }
        var currentVol = GetMasterAndMicState().MasterVolumePercent;
        StartVolumeRampAsync(currentVol, restoreVol.Value, steps: 12, totalDurationMs: 480, rampToken);
        return true;
    }

    public bool SetMaster(int? volumePercent, bool? mute)
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            if (volumePercent.HasValue)
            {
                device.AudioEndpointVolume.MasterVolumeLevelScalar = Math.Clamp(volumePercent.Value, 0, 100) / 100f;
            }
            if (mute.HasValue)
            {
                device.AudioEndpointVolume.Mute = mute.Value;
            }
            InvalidateCache();
            return true;
        }
        catch
        {
            return false;
        }
    }

    public (bool Success, bool Muted) SetMicMute(bool? mute, bool toggle = false)
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var mic = TryGetDefaultCaptureEndpoint(enumerator);
            if (mic is null) return (false, false);
            var target = toggle ? !mic.AudioEndpointVolume.Mute : (mute ?? mic.AudioEndpointVolume.Mute);
            mic.AudioEndpointVolume.Mute = target;
            InvalidateCache();
            return (true, target);
        }
        catch
        {
            return (false, false);
        }
    }

    private static MMDevice? TryGetDefaultCaptureEndpoint(MMDeviceEnumerator enumerator)
    {
        try { return enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications); }
        catch
        {
            try { return enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Multimedia); }
            catch { return null; }
        }
    }

    public bool SetAppAudio(int pid, int? volumePercent, bool? mute)
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            var sessions = device.AudioSessionManager.Sessions;
            var updated = false;

            for (int i = 0; i < sessions.Count; i++)
            {
                using var session = sessions[i];
                if ((int)session.GetProcessID != pid) continue;
                if (volumePercent.HasValue)
                {
                    session.SimpleAudioVolume.Volume = Math.Clamp(volumePercent.Value, 0, 100) / 100f;
                }
                if (mute.HasValue)
                {
                    session.SimpleAudioVolume.Mute = mute.Value;
                }
                updated = true;
            }

            if (updated) InvalidateCache();
            return updated;
        }
        catch
        {
            return false;
        }
    }

    public async Task<(bool Success, string Message)> SwitchOutputAsync(string deviceId)
    {
        var res = await _outputSwitcher.SetDefaultOutputAsync(deviceId);
        InvalidateCache();
        return res;
    }

    private string ResolveSessionNameCached(int pid, bool isSystemSounds, string? displayName, long nowTick)
    {
        if (pid == 0 || isSystemSounds)
        {
            return "System Sounds";
        }

        if (_pidNameCache.TryGetValue(pid, out var cached) && (nowTick - cached.CachedTickMs) < PidNameCacheTtlMs)
        {
            return cached.Name;
        }

        string? resolved = TryQueryProcessImageFriendlyName(pid);
        if (string.IsNullOrWhiteSpace(resolved))
        {
            try
            {
                using var proc = Process.GetProcessById(pid);
                if (!string.IsNullOrWhiteSpace(proc.ProcessName))
                {
                    resolved = FormatFriendlyAppName(proc.ProcessName);
                }
            }
            catch
            {
                // Process may be elevated or short-lived.
            }
        }

        if (string.IsNullOrWhiteSpace(resolved))
        {
            resolved = string.IsNullOrWhiteSpace(displayName) ? $"App ({pid})" : displayName!;
        }

        if (_pidNameCache.Count > 128)
        {
            _pidNameCache.Clear();
        }
        _pidNameCache[pid] = (resolved, nowTick);
        return resolved;
    }

    private static string? TryQueryProcessImageFriendlyName(int pid)
    {
        var handle = OpenProcess(ProcessQueryLimitedInformation, false, pid);
        if (handle == IntPtr.Zero) return null;
        try
        {
            var sb = new StringBuilder(260);
            int size = sb.Capacity;
            if (QueryFullProcessImageName(handle, 0, sb, ref size) && size > 0)
            {
                var exeName = Path.GetFileNameWithoutExtension(sb.ToString(0, size));
                if (!string.IsNullOrWhiteSpace(exeName))
                {
                    return FormatFriendlyAppName(exeName);
                }
            }
        }
        catch { }
        finally
        {
            CloseHandle(handle);
        }
        return null;
    }

    private static string FormatFriendlyAppName(string rawName)
    {
        var clean = rawName.Trim();
        if (clean.Length == 0) return clean;
        return clean.ToLowerInvariant() switch
        {
            "chrome" => "Chrome",
            "msedge" => "Edge",
            "firefox" => "Firefox",
            "brave" => "Brave",
            "opera" => "Opera",
            "helium" => "Helium",
            "spotify" => "Spotify",
            "discord" => "Discord",
            "code" => "VS Code",
            "vlc" => "VLC",
            "mpv" => "mpv",
            _ => char.ToUpperInvariant(clean[0]) + clean[1..]
        };
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr hProcess, int dwFlags, StringBuilder lpExeName, ref int lpdwSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public void Dispose()
    {
        try { RestorePcSpeakerDuck(immediate: true); } catch { }
        lock (_duckLock)
        {
            _duckFailsafeTimer?.Dispose();
            _duckFailsafeTimer = null;
            _duckRampCts?.Cancel();
            _duckRampCts?.Dispose();
            _duckRampCts = null;
        }
        _outputSwitcher.Dispose();
    }
}
