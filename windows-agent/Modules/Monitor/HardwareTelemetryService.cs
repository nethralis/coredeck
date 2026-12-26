using System.Runtime.InteropServices;
using LibreHardwareMonitor.Hardware;

namespace CoreDeck.Agent.Modules.Monitor;

public sealed record TelemetrySnapshot(
    DateTimeOffset TimestampUtc,
    double CpuLoadPercent,
    double? CpuTempC,
    bool GpuPolled,
    string? GpuName,
    double? GpuLoadPercent,
    double? GpuTempC,
    double? VramUsedMb,
    double? VramTotalMb,
    double RamUsedGb,
    double RamTotalGb,
    double RamUsedPercent,
    int BatteryPercent,
    bool IsAcPlugged,
    bool IsCharging);

/// <summary>
/// Lazy, dGPU-safe hardware telemetry reader.
/// Never opens LibreHardwareMonitor on startup, never touches dGPU unless explicitly requested,
/// and closes/releases all hardware handles immediately when Monitor pauses so GTX 1650 Ti stays in D3cold.
/// </summary>
public sealed class HardwareTelemetryService : IDisposable
{
    private readonly object _gate = new();
    private Computer? _computer;
    private bool _openedWithGpu;

    // Fallback CPU load tracking via GetSystemTimes (zero driver / zero GPU wake)
    private ulong _prevIdle;
    private ulong _prevKernel;
    private ulong _prevUser;
    private bool _hasPrevCpuTimes;

    public bool IsSensorHandleOpen
    {
        get
        {
            lock (_gate) return _computer is not null;
        }
    }

    public TelemetrySnapshot Capture(bool includeGpu)
    {
        double? cpuTemp = null;
        double? cpuLoadFromLhm = null;
        string? gpuName = null;
        double? gpuLoad = null;
        double? gpuTemp = null;
        double? vramUsed = null;
        double? vramTotal = null;

        lock (_gate)
        {
            EnsureOpenedLocked(includeGpu);
            if (_computer is not null)
            {
                try
                {
                    foreach (var hw in _computer.Hardware)
                    {
                        hw.Update();
                        if (hw.HardwareType == HardwareType.Cpu)
                        {
                            foreach (var sensor in hw.Sensors)
                            {
                                if (sensor.SensorType == SensorType.Temperature &&
                                    sensor.Value.HasValue &&
                                    (sensor.Name.Contains("Package", StringComparison.OrdinalIgnoreCase) ||
                                     sensor.Name.Contains("Core Average", StringComparison.OrdinalIgnoreCase) ||
                                     cpuTemp is null))
                                {
                                    cpuTemp = Math.Round(sensor.Value.Value, 1);
                                }
                                else if (sensor.SensorType == SensorType.Load &&
                                         sensor.Value.HasValue &&
                                         sensor.Name.Equals("CPU Total", StringComparison.OrdinalIgnoreCase))
                                {
                                    cpuLoadFromLhm = Math.Round(sensor.Value.Value, 1);
                                }
                            }
                        }
                        else if (includeGpu &&
                                 (hw.HardwareType is HardwareType.GpuNvidia or HardwareType.GpuAmd or HardwareType.GpuIntel))
                        {
                            // Prefer discrete NVIDIA/AMD GPU over integrated when both are present
                            var isDiscrete = hw.HardwareType is HardwareType.GpuNvidia or HardwareType.GpuAmd;
                            if (gpuName is not null && !isDiscrete) continue;

                            gpuName = hw.Name;
                            foreach (var sensor in hw.Sensors)
                            {
                                if (!sensor.Value.HasValue) continue;
                                if (sensor.SensorType == SensorType.Temperature &&
                                    (sensor.Name.Contains("Core", StringComparison.OrdinalIgnoreCase) || gpuTemp is null))
                                {
                                    gpuTemp = Math.Round(sensor.Value.Value, 1);
                                }
                                else if (sensor.SensorType == SensorType.Load &&
                                         sensor.Name.Contains("Core", StringComparison.OrdinalIgnoreCase))
                                {
                                    gpuLoad = Math.Round(sensor.Value.Value, 1);
                                }
                                else if (sensor.SensorType == SensorType.SmallData)
                                {
                                    if (sensor.Name.Contains("Memory Used", StringComparison.OrdinalIgnoreCase))
                                    {
                                        vramUsed = Math.Round(sensor.Value.Value, 0);
                                    }
                                    else if (sensor.Name.Contains("Memory Total", StringComparison.OrdinalIgnoreCase))
                                    {
                                        vramTotal = Math.Round(sensor.Value.Value, 0);
                                    }
                                }
                            }
                        }
                    }
                }
                catch
                {
                    // Fall back gracefully to OS counters if sensor driver is unavailable.
                }
            }
        }

        var cpuLoad = cpuLoadFromLhm ?? ReadOsCpuLoadPercent();
        var (ramUsedGb, ramTotalGb, ramPct) = ReadMemoryStatus();
        var (battPct, acPlugged, charging) = ReadBatteryStatus();

        return new TelemetrySnapshot(
            DateTimeOffset.UtcNow,
            Math.Clamp(cpuLoad, 0, 100),
            cpuTemp,
            includeGpu,
            gpuName,
            gpuLoad,
            gpuTemp,
            vramUsed,
            vramTotal,
            ramUsedGb,
            ramTotalGb,
            ramPct,
            battPct,
            acPlugged,
            charging);
    }

    /// <summary>
    /// Releases LibreHardwareMonitor immediately when Monitor pauses so idle CPU = 0% and dGPU stays D3cold.
    /// </summary>
    public void EnsureClosed()
    {
        lock (_gate)
        {
            if (_computer is null) return;
            try
            {
                _computer.Close();
            }
            catch
            {
                // Ignore close errors.
            }
            _computer = null;
            _openedWithGpu = false;
        }
    }

    private void EnsureOpenedLocked(bool includeGpu)
    {
        if (_computer is not null && _openedWithGpu == includeGpu)
        {
            return;
        }

        if (_computer is not null)
        {
            try { _computer.Close(); } catch { }
            _computer = null;
        }

        try
        {
            var comp = new Computer
            {
                IsCpuEnabled = true,
                IsGpuEnabled = includeGpu,
                IsMemoryEnabled = false,
                IsMotherboardEnabled = false,
                IsControllerEnabled = false,
                IsNetworkEnabled = false,
                IsStorageEnabled = false,
                IsBatteryEnabled = false
            };
            comp.Open();
            _computer = comp;
            _openedWithGpu = includeGpu;
        }
        catch
        {
            _computer = null;
            _openedWithGpu = false;
        }
    }

    private double ReadOsCpuLoadPercent()
    {
        if (!GetSystemTimes(out var idleFt, out var kernelFt, out var userFt))
        {
            return 0;
        }

        var idle = ToUInt64(idleFt);
        var kernel = ToUInt64(kernelFt);
        var user = ToUInt64(userFt);

        if (!_hasPrevCpuTimes)
        {
            _prevIdle = idle;
            _prevKernel = kernel;
            _prevUser = user;
            _hasPrevCpuTimes = true;
            return 0;
        }

        var dIdle = idle - _prevIdle;
        var dKernel = kernel - _prevKernel;
        var dUser = user - _prevUser;

        _prevIdle = idle;
        _prevKernel = kernel;
        _prevUser = user;

        var total = dKernel + dUser;
        if (total == 0) return 0;
        var busy = total > dIdle ? total - dIdle : 0;
        return Math.Round((double)busy * 100.0 / total, 1);
    }

    private static (double UsedGb, double TotalGb, double Percent) ReadMemoryStatus()
    {
        var mem = new MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<MEMORYSTATUSEX>() };
        if (!GlobalMemoryStatusEx(ref mem) || mem.ullTotalPhys == 0)
        {
            return (0, 0, 0);
        }

        const double gb = 1024.0 * 1024.0 * 1024.0;
        var total = Math.Round(mem.ullTotalPhys / gb, 2);
        var used = Math.Round((mem.ullTotalPhys - mem.ullAvailPhys) / gb, 2);
        var pct = Math.Round((double)(mem.ullTotalPhys - mem.ullAvailPhys) * 100.0 / mem.ullTotalPhys, 1);
        return (used, total, pct);
    }

    private static (int Percent, bool AcPlugged, bool Charging) ReadBatteryStatus()
    {
        if (!GetSystemPowerStatus(out var status))
        {
            return (0, false, false);
        }

        var pct = status.BatteryLifePercent <= 100 ? status.BatteryLifePercent : 0;
        var ac = status.ACLineStatus == 1;
        var charging = (status.BatteryFlag & 8) != 0;
        return (pct, ac, charging);
    }

    private static ulong ToUInt64(FILETIME ft) => ((ulong)ft.dwHighDateTime << 32) | ft.dwLowDateTime;

    public void Dispose()
    {
        EnsureClosed();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FILETIME
    {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MEMORYSTATUSEX
    {
        public uint dwLength;
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_POWER_STATUS
    {
        public byte ACLineStatus;
        public byte BatteryFlag;
        public byte BatteryLifePercent;
        public byte SystemStatusFlag;
        public uint BatteryLifeTime;
        public uint BatteryFullLifeTime;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemTimes(out FILETIME lpIdleTime, out FILETIME lpKernelTime, out FILETIME lpUserTime);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS lpSystemPowerStatus);
}
