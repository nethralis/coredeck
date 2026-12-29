using System.Collections.Concurrent;
using System.Runtime.InteropServices;

namespace CoreDeck.Agent.Modules.Deck;

/// <summary>
/// Switches default Windows audio output device using COM IPolicyConfig on a dedicated [STAThread],
/// updating all three roles (Console, Multimedia, Communications) together.
/// </summary>
public sealed class AudioOutputSwitcher : IDisposable
{
    private readonly BlockingCollection<Action> _staQueue = new();
    private readonly Thread _staThread;
    private bool _disposed;

    public AudioOutputSwitcher()
    {
        _staThread = new Thread(RunStaLoop)
        {
            Name = "CoreDeck.AudioPolicy.STA",
            IsBackground = true
        };
        _staThread.SetApartmentState(ApartmentState.STA);
        _staThread.Start();
    }

    public Task<(bool Success, string Message)> SetDefaultOutputAsync(string deviceId)
        => SetDefaultEndpointAsync(deviceId, "output audio");

    public Task<(bool Success, string Message)> SetDefaultRecordingDeviceAsync(string deviceId)
        => SetDefaultEndpointAsync(deviceId, "mikrofon default");

    public bool TrySetDefaultEndpointSync(string deviceId, int timeoutMs = 1500)
    {
        try
        {
            var task = SetDefaultEndpointAsync(deviceId, "perangkat audio");
            return task.Wait(timeoutMs) && task.Result.Success;
        }
        catch
        {
            return false;
        }
    }

    public Task<(bool Success, string Message)> SetDefaultEndpointAsync(string deviceId, string label = "output audio")
    {
        if (string.IsNullOrWhiteSpace(deviceId))
        {
            return Task.FromResult((false, "Device ID kosong."));
        }

        var tcs = new TaskCompletionSource<(bool, string)>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (_disposed)
        {
            tcs.SetResult((false, "AudioOutputSwitcher sudah dihentikan."));
            return tcs.Task;
        }

        _staQueue.Add(() =>
        {
            try
            {
                var policyConfig = (IPolicyConfig)new PolicyConfigClient();
                try
                {
                    // Update all 3 roles so games, browsers, Antigravity, and Discord/Meet all follow immediately.
                    Marshal.ThrowExceptionForHR(policyConfig.SetDefaultEndpoint(deviceId, ERole.eConsole));
                    Marshal.ThrowExceptionForHR(policyConfig.SetDefaultEndpoint(deviceId, ERole.eMultimedia));
                    Marshal.ThrowExceptionForHR(policyConfig.SetDefaultEndpoint(deviceId, ERole.eCommunications));
                    tcs.SetResult((true, $"Perangkat {label} berhasil diganti (Console, Multimedia, Communications)."));
                }
                finally
                {
                    Marshal.ReleaseComObject(policyConfig);
                }
            }
            catch (Exception ex)
            {
                tcs.SetResult((false, $"Gagal mengganti {label}: {ex.Message}"));
            }
        });

        return tcs.Task;
    }

    private void RunStaLoop()
    {
        foreach (var work in _staQueue.GetConsumingEnumerable())
        {
            try
            {
                work();
            }
            catch
            {
                // Individual task exceptions are captured via TaskCompletionSource.
            }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _staQueue.CompleteAdding();
        _staThread.Join(1000);
        _staQueue.Dispose();
    }

    private enum ERole
    {
        eConsole = 0,
        eMultimedia = 1,
        eCommunications = 2
    }

    [ComImport]
    [Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
    private class PolicyConfigClient
    {
    }

    [Guid("F8679F50-850A-41CF-9C72-430F290290C8")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat(string pszDeviceName, IntPtr ppFormat);
        [PreserveSig] int GetDeviceFormat(string pszDeviceName, bool bDefault, IntPtr ppFormat);
        [PreserveSig] int ResetDeviceFormat(string pszDeviceName);
        [PreserveSig] int SetDeviceFormat(string pszDeviceName, IntPtr pEndpointFormat, IntPtr mixFormat);
        [PreserveSig] int GetProcessingPeriod(string pszDeviceName, bool bDefault, IntPtr pmftDefaultPeriod, IntPtr pmftMinimumPeriod);
        [PreserveSig] int SetProcessingPeriod(string pszDeviceName, IntPtr pmftPeriod);
        [PreserveSig] int GetShareMode(string pszDeviceName, IntPtr pMode);
        [PreserveSig] int SetShareMode(string pszDeviceName, IntPtr mode);
        [PreserveSig] int GetPropertyValue(string pszDeviceName, bool bFxStore, IntPtr key, IntPtr pv);
        [PreserveSig] int SetPropertyValue(string pszDeviceName, bool bFxStore, IntPtr key, IntPtr pv);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, ERole role);
        [PreserveSig] int SetEndpointVisibility(string pszDeviceName, bool bVisible);
    }
}
