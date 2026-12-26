#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Downloads and installs the signed MikeTheTech Virtual Display Driver (HVCI / Core Isolation compatible)
    with MANDATORY SHA-256 verification before extraction or driver registration.
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$ReleaseZipUrl,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedSha256
)

$ErrorActionPreference = "Stop"

if ($ExpectedSha256 -notmatch '^[a-fA-F0-9]{64}$') {
    Write-Error "ExpectedSha256 harus berupa 64 karakter hex SHA-256 yang valid."
    exit 1
}

$workDir = Join-Path $env:TEMP ("CoreDeck_VDD_" + [Guid]::NewGuid().ToString("N"))
$zipPath = Join-Path $workDir "vdd-release.zip"
$extractDir = Join-Path $workDir "extracted"
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

try {
    Write-Host "Mengunduh signed Virtual Display Driver dari: $ReleaseZipUrl"
    Invoke-WebRequest -Uri $ReleaseZipUrl -OutFile $zipPath -UseBasicParsing

    $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $expectedNorm = $ExpectedSha256.Trim().ToLowerInvariant()

    if ($actualHash -ne $expectedNorm) {
        Write-Error "SHA-256 TIDAK COCOK! Instalasi DIBATALKAN.`nExpected: $expectedNorm`nActual  : $actualHash"
        exit 2
    }

    Write-Host "Verifikasi SHA-256 COCOK ($actualHash)." -ForegroundColor Green

    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force
    $infFile = Get-ChildItem -Path $extractDir -Recurse -Filter "*.inf" | Select-Object -First 1
    if (-not $infFile) {
        Write-Error "File .inf driver tidak ditemukan dalam arsip."
        exit 3
    }

    Write-Host "Menginstall signed driver via pnputil: $($infFile.Name)"
    & pnputil.exe /add-driver $infFile.FullName /install
    if ($LASTEXITCODE -ne 0) {
        Write-Error "pnputil gagal dengan exit code $LASTEXITCODE."
        exit $LASTEXITCODE
    }

    Write-Host "Virtual Display Driver berhasil terpasang (HVCI-safe)." -ForegroundColor Green
}
finally {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $workDir
}
