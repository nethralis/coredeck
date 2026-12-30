param(
    [string]$SourceDir = "",
    [string]$InstallDir = "C:\Users\lenovo\Documents\Projects\coredeck\dist\CoreDeck-Windows-x64"
)

$ErrorActionPreference = "Stop"

# Auto-pick latest versioned dist folder if -SourceDir not provided
if ([string]::IsNullOrWhiteSpace($SourceDir)) {
    $distRoot = "C:\Users\lenovo\Documents\Projects\coredeck\dist"
    $latest = Get-ChildItem -Path $distRoot -Directory -Filter "CoreDeck-Windows-x64-v*" |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($latest) {
        $SourceDir = $latest.FullName
    } else {
        $SourceDir = $InstallDir
    }
}

# Check if running elevated; if not and an elevated CoreDeck.Agent exists, relaunch with RunAs (UAC)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

$running = Get-Process -Name "CoreDeck.Agent" -ErrorAction SilentlyContinue
if ($running -and -not $isAdmin) {
    $needElevation = $false
    foreach ($p in $running) {
        try {
            if ([string]::IsNullOrEmpty($p.Path)) { $needElevation = $true }
        } catch {
            $needElevation = $true
        }
    }
    if ($needElevation) {
        Write-Host "Meminta izin Administrator (UAC) untuk menutup CoreDeck.Agent lama dan update..."
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -SourceDir `"$SourceDir`" -InstallDir `"$InstallDir`""
        Start-Process -FilePath "powershell.exe" -ArgumentList $argList -Verb RunAs -Wait
        exit $LASTEXITCODE
    }
}

# Idempotently ensure Windows Firewall Inbound Allow rule for LAN UDP+FEC video port 51821 when running elevated
if ($isAdmin) {
    $prevFwEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $fwRuleName = "CoreDeck Agent (UDP 51821)"
        $null = & netsh.exe advfirewall firewall show rule name="$fwRuleName" 2>$null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Menambahkan Windows Firewall Inbound Allow rule '$fwRuleName' (UDP 51821)..."
            $null = & netsh.exe advfirewall firewall add rule name="$fwRuleName" dir=in action=allow protocol=UDP localport=51821 profile=any 2>$null
            if ($LASTEXITCODE -eq 0) {
                Write-Host "Firewall rule '$fwRuleName' berhasil dibuat."
            } else {
                Write-Host "Peringatan: netsh mengembalikan exit=$LASTEXITCODE saat membuat '$fwRuleName'."
            }
        } else {
            Write-Host "Firewall rule '$fwRuleName' sudah aktif."
        }
    } catch {
        Write-Host "Peringatan: gagal memeriksa/membuat firewall rule UDP 51821: $_"
    } finally {
        $ErrorActionPreference = $prevFwEap
    }
}

# Stop existing CoreDeck.Agent and coredeck-wa-bridge gracefully, then force if still alive
$waProcs = Get-Process -Name "coredeck-wa-bridge" -ErrorAction SilentlyContinue
if ($waProcs) {
    Write-Host "Menutup coredeck-wa-bridge lama ($($waProcs.Count) proses)..."
    $waProcs | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
}
$procs = Get-Process -Name "CoreDeck.Agent" -ErrorAction SilentlyContinue
if ($procs) {
    Write-Host "Menutup CoreDeck.Agent lama ($($procs.Count) proses)..."
    foreach ($p in $procs) {
        try { $null = $p.CloseMainWindow() } catch {}
    }
    Start-Sleep -Milliseconds 700
    $still = Get-Process -Name "CoreDeck.Agent" -ErrorAction SilentlyContinue
    if ($still) {
        $still | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 800
    }
}

# Copy/replace build files into InstallDir (skip if SourceDir == InstallDir)
if (-not (Test-Path $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}
$srcFull = [IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
$dstFull = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
if ($srcFull -ne $dstFull) {
    Write-Host "Menyalin file terbaru dari $srcFull ke $dstFull ..."
    Copy-Item -Path "$srcFull\*" -Destination $dstFull -Recurse -Force
}

$waSidecarSrc = "C:\Users\lenovo\Documents\Projects\coredeck\wa-bridge\coredeck-wa-bridge.exe"
$waSidecarDst = Join-Path $dstFull "coredeck-wa-bridge.exe"
if ((Test-Path $waSidecarSrc) -and (-not (Test-Path $waSidecarDst) -or (Get-Item $waSidecarSrc).LastWriteTimeUtc -gt (Get-Item $waSidecarDst).LastWriteTimeUtc)) {
    Write-Host "Menyalin coredeck-wa-bridge.exe ke $waSidecarDst ..."
    Copy-Item -Path $waSidecarSrc -Destination $waSidecarDst -Force
}

$exe = Join-Path $dstFull "CoreDeck.Agent.exe"
if (-not (Test-Path $exe)) {
    throw "CoreDeck.Agent.exe tidak ditemukan di $dstFull"
}

$hasTask = $false
$prevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $null = & schtasks.exe /Query /TN "CoreDeckAgent" 2>$null
    if ($LASTEXITCODE -eq 0) {
        $hasTask = $true
    }
} catch {
    $hasTask = $false
} finally {
    $ErrorActionPreference = $prevEap
}

if ($hasTask) {
    Write-Host "Menjalankan ulang CoreDeck.Agent lewat Task Scheduler (CoreDeckAgent, Elevated Administrator)..."
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & schtasks.exe /Run /TN "CoreDeckAgent" | Out-Null
    $taskExit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    if ($taskExit -ne 0) {
        Write-Host "Task Scheduler gagal dijalankan (exit=$taskExit), fallback ke explorer.exe..."
        Start-Process -FilePath "explorer.exe" -ArgumentList "`"$exe`""
    }
} else {
    Write-Host "Menjalankan ulang CoreDeck.Agent.exe di System Tray (detached via explorer.exe)..."
    Start-Process -FilePath "explorer.exe" -ArgumentList "`"$exe`""
}

$health = $null
for ($i = 0; $i -lt 8; $i++) {
    Start-Sleep -Milliseconds 1000
    try {
        $health = Invoke-RestMethod -Uri "http://127.0.0.1:51820/api/v1/health" -TimeoutSec 2
        if ($health -and $health.ok) { break }
    } catch {}
}

if ($health -and $health.ok) {
    $proc = Get-Process -Name "CoreDeck.Agent" -ErrorAction SilentlyContinue | Select-Object -First 1
    Write-Host "DEPLOY_OK version=$($health.version) host=$($health.host) pid=$($proc.Id)"
    exit 0
} else {
    Write-Host "DEPLOY_STARTED (health endpoint belum merespons dalam 8 detik)"
    exit 1
}
