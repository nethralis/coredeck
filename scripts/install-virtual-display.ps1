#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Verifies SHA-256 + Authenticode signature of MikeTheTech's signed Virtual Display Driver (UMDF IddCx, HVCI-safe),
    writes Intel-pinned vdd_settings.xml (1 monitor 1920x1080@60), registers Root\MttVDD via official Win32 SetupAPI/NewDev,
    and switches Windows to Extend mode.
#>
param(
    [string]$ZipPath = "C:\Users\lenovo\Documents\Projects\coredeck\dist\vdd-26.12.3\VirtualDisplayDriver-x64.Driver.Only.zip",
    [string]$ReleaseZipUrl = "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/26.12.3/VirtualDisplayDriver-x64.Driver.Only.zip",
    [string]$ExpectedSha256 = "9238068c6288e05445381e7bfb111d71e1a554d44f5f9293d5156d181c83c066",
    [string]$CustomSettingsXml = "C:\Users\lenovo\Documents\Projects\coredeck\dist\vdd-26.12.3\extracted\vdd_settings.xml",
    [string]$LogPath = "C:\Users\lenovo\Documents\Projects\coredeck\dist\vdd-26.12.3\install.log"
)

$ErrorActionPreference = "Stop"

function Write-Log([string]$Msg) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Msg"
    Write-Host $line
    if ($LogPath) {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    }
}

if ($LogPath -and (Test-Path $LogPath)) { Remove-Item -Force $LogPath }

try {
    if ($ExpectedSha256 -notmatch '^[a-fA-F0-9]{64}$') {
        throw "ExpectedSha256 harus berupa 64 karakter hex SHA-256 yang valid."
    }

    if (-not (Test-Path $ZipPath)) {
        Write-Log "Mengunduh Virtual Display Driver dari: $ReleaseZipUrl"
        $zipDir = Split-Path -Parent $ZipPath
        if ($zipDir -and -not (Test-Path $zipDir)) { New-Item -ItemType Directory -Force -Path $zipDir | Out-Null }
        Invoke-WebRequest -Uri $ReleaseZipUrl -OutFile $ZipPath -UseBasicParsing
    }

    $actualHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $expectedNorm = $ExpectedSha256.Trim().ToLowerInvariant()
    if ($actualHash -ne $expectedNorm) {
        throw "SHA-256 TIDAK COCOK! Expected=$expectedNorm Actual=$actualHash"
    }
    Write-Log "SHA-256 verified OK: $actualHash"

    $installDir = "C:\VirtualDisplayDriver"
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null

    $tempExtract = Join-Path $env:TEMP ("CoreDeck_VDD_" + [Guid]::NewGuid().ToString("N"))
    Expand-Archive -Path $ZipPath -DestinationPath $tempExtract -Force

    # Verify Authenticode signature on all binaries & catalog BEFORE installing anything
    $signedTargets = Get-ChildItem -Path $tempExtract -Recurse -Include *.cat,*.dll,*.sys
    foreach ($f in $signedTargets) {
        if ($f.Extension -eq ".sys") {
            throw "Ditemukan file kernel .sys tidak terduga ($($f.Name)); dibatalkan demi keamanan HVCI."
        }
        $sig = Get-AuthenticodeSignature -FilePath $f.FullName
        if ($sig.Status -ne 'Valid') {
            throw "Signature tidak valid untuk $($f.Name): $($sig.Status)"
        }
        Write-Log "Signature Valid: $($f.Name) ($($sig.SignerCertificate.Subject))"
    }

    Copy-Item -Path (Join-Path $tempExtract "*") -Destination $installDir -Recurse -Force
    if ($CustomSettingsXml -and (Test-Path $CustomSettingsXml)) {
        Copy-Item -Path $CustomSettingsXml -Destination (Join-Path $installDir "vdd_settings.xml") -Force
        Write-Log "Custom Intel-pinned vdd_settings.xml applied to $installDir\vdd_settings.xml"
    }

    $infFile = Get-ChildItem -Path $installDir -Filter "MttVDD.inf" | Select-Object -First 1
    if (-not $infFile) { throw "MttVDD.inf tidak ditemukan di $installDir." }

    Write-Log "Staging driver package via pnputil..."
    $pnpOut = & pnputil.exe /add-driver $infFile.FullName /install 2>&1
    Write-Log ("pnputil exit=$LASTEXITCODE | " + ($pnpOut -join " "))

    # Check if Root\MttVDD device already exists
    $existingDev = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like "ROOT\DISPLAY\*" -and $_.FriendlyName -like "*Virtual Display*" }
    if ($existingDev) {
        Write-Log "Device Virtual Display sudah terdaftar: $($existingDev.InstanceId) (Status=$($existingDev.Status))"
        if ($existingDev.Status -ne "OK") {
            Enable-PnpDevice -InstanceId $existingDev.InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        }
    } else {
        Write-Log "Mendaftarkan root device Root\MttVDD via Win32 SetupAPI + NewDev..."
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class VddInstallerNative
{
    private const uint SPDRP_HARDWAREID = 0x00000001;
    private const uint DIF_REGISTERDEVICE = 0x00000019;
    private const uint DICD_GENERATE_ID = 0x00000001;
    private const uint INSTALLFLAG_FORCE = 0x00000001;

    [StructLayout(LayoutKind.Sequential)]
    private struct SP_DEVINFO_DATA
    {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiGetINFClassW(string InfName, out Guid ClassGuid, StringBuilder ClassName, uint ClassNameSize, out uint RequiredSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid ClassGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiCreateDeviceInfoW(IntPtr DeviceInfoSet, string DeviceName, ref Guid ClassGuid, string DeviceDescription, IntPtr hwndParent, uint CreationFlags, ref SP_DEVINFO_DATA DeviceInfoData);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, uint Property, byte[] PropertyBuffer, uint PropertyBufferSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiCallClassInstaller(uint InstallFunction, IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr DeviceInfoSet);

    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwndParent, string HardwareId, string FullInfPath, uint InstallFlags, out bool bRebootRequired);

    public static string InstallRootDevice(string infPath, string hardwareId)
    {
        StringBuilder className = new StringBuilder(64);
        Guid classGuid;
        uint reqSize;
        if (!SetupDiGetINFClassW(infPath, out classGuid, className, (uint)className.Capacity, out reqSize))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetupDiGetINFClassW failed");

        IntPtr devInfoSet = SetupDiCreateDeviceInfoList(ref classGuid, IntPtr.Zero);
        if (devInfoSet == new IntPtr(-1))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCreateDeviceInfoList failed");

        try
        {
            SP_DEVINFO_DATA devInfoData = new SP_DEVINFO_DATA();
            devInfoData.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiCreateDeviceInfoW(devInfoSet, className.ToString(), ref classGuid, null, IntPtr.Zero, DICD_GENERATE_ID, ref devInfoData))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCreateDeviceInfoW failed");

            // REG_MULTI_SZ requires double null terminator
            byte[] hwIdBytes = Encoding.Unicode.GetBytes(hardwareId + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(devInfoSet, ref devInfoData, SPDRP_HARDWAREID, hwIdBytes, (uint)hwIdBytes.Length))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetupDiSetDeviceRegistryPropertyW failed");

            if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, devInfoSet, ref devInfoData))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCallClassInstaller failed");

            bool reboot;
            if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, hardwareId, infPath, INSTALLFLAG_FORCE, out reboot))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "UpdateDriverForPlugAndPlayDevicesW failed");

            return reboot ? "INSTALLED_REBOOT_REQUIRED" : "INSTALLED_OK";
        }
        finally
        {
            SetupDiDestroyDeviceInfoList(devInfoSet);
        }
    }
}
"@
        $res = [VddInstallerNative]::InstallRootDevice($infFile.FullName, "Root\MttVDD")
        Write-Log "InstallRootDevice result: $res"
    }

    Start-Sleep -Seconds 2
    Write-Log "Mengaktifkan mode Extend display..."
    Start-Process -FilePath "displayswitch.exe" -ArgumentList "/extend" -WindowStyle Hidden
    Start-Sleep -Seconds 2

    Add-Type -AssemblyName System.Windows.Forms
    $screens = [System.Windows.Forms.Screen]::AllScreens
    Write-Log "Total layar aktif sekarang: $($screens.Count)"
    foreach ($s in $screens) {
        Write-Log "  - $($s.DeviceName) | Primary=$($s.Primary) | $($s.Bounds.Width)x$($s.Bounds.Height) @ ($($s.Bounds.X),$($s.Bounds.Y))"
    }

    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tempExtract
    Write-Log "SUCCESS"
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}
