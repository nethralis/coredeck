using System.Diagnostics;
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
/// </summary>
public sealed class AudioMixerService : IDisposable
{
    private readonly AudioOutputSwitcher _outputSwitcher;

    public AudioMixerService(AudioOutputSwitcher outputSwitcher)
    {
        _outputSwitcher = outputSwitcher;
    }

    public AudioMixerSnapshot GetSnapshot()
    {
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
            var byPid = new Dictionary<int, AudioAppSessionInfo>();

            for (int i = 0; i < sessionCollection.Count; i++)
            {
                var session = sessionCollection[i];
                if (session.State == AudioSessionState.AudioSessionStateExpired) continue;

                var pid = (int)session.GetProcessID;
                var name = ResolveSessionName(session, pid);
                var vol = (int)Math.Round(session.SimpleAudioVolume.Volume * 100f);
                var muted = session.SimpleAudioVolume.Mute;
                var isActive = session.State == AudioSessionState.AudioSessionStateActive;

                if (!byPid.TryGetValue(pid, out var existing) || (isActive && !existing.IsActive))
                {
                    byPid[pid] = new AudioAppSessionInfo(pid, name, Math.Clamp(vol, 0, 100), muted, isActive);
                }
            }

            sessions.AddRange(byPid.Values
                .OrderByDescending(s => s.IsActive)
                .ThenBy(s => s.Name, StringComparer.OrdinalIgnoreCase));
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
        try
        {
            using var mic = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications);
            hasMic = true;
            micMuted = mic.AudioEndpointVolume.Mute;
        }
        catch
        {
            hasMic = false;
        }

        return new AudioMixerSnapshot(
            Math.Clamp(masterVol, 0, 100),
            masterMuted,
            hasMic,
            micMuted,
            defaultOutputId,
            outputs,
            sessions);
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
            using var mic = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications);
            var target = toggle ? !mic.AudioEndpointVolume.Mute : (mute ?? mic.AudioEndpointVolume.Mute);
            mic.AudioEndpointVolume.Mute = target;
            return (true, target);
        }
        catch
        {
            return (false, false);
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
                var session = sessions[i];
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

            return updated;
        }
        catch
        {
            return false;
        }
    }

    public Task<(bool Success, string Message)> SwitchOutputAsync(string deviceId)
    {
        return _outputSwitcher.SetDefaultOutputAsync(deviceId);
    }

    private static string ResolveSessionName(AudioSessionControl session, int pid)
    {
        if (pid == 0 || session.IsSystemSoundsSession)
        {
            return "System Sounds";
        }

        try
        {
            using var proc = Process.GetProcessById(pid);
            if (!string.IsNullOrWhiteSpace(proc.MainWindowTitle) && proc.MainWindowTitle.Length <= 32)
            {
                return proc.MainWindowTitle;
            }
            if (!string.IsNullOrWhiteSpace(proc.ProcessName))
            {
                var p = proc.ProcessName;
                return char.ToUpperInvariant(p[0]) + p[1..];
            }
        }
        catch
        {
            // Process may be elevated or short-lived.
        }

        return string.IsNullOrWhiteSpace(session.DisplayName) ? $"App ({pid})" : session.DisplayName;
    }

    public void Dispose()
    {
        _outputSwitcher.Dispose();
    }
}
