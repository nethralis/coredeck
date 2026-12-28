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

# Stop existing CoreDeck.Agent gracefully, then force if still alive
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
