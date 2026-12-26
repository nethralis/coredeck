param(
    [int]$Port = 51820
)

$adb = Get-Command adb -ErrorAction SilentlyContinue
if (-not $adb) {
    Write-Error "ADB tidak ditemukan di PATH."
    exit 1
}

$devices = & adb devices | Select-String -Pattern "\tdevice$"
if (-not $devices) {
    Write-Warning "Tidak ada device Android yang terhubung via USB Debugging."
    exit 1
}

& adb reverse "tcp:$Port" "tcp:$Port"
if ($LASTEXITCODE -eq 0) {
    Write-Host "USB bridge aktif: HP 127.0.0.1:$Port -> PC 127.0.0.1:$Port" -ForegroundColor Green
} else {
    Write-Error "Gagal setup adb reverse."
    exit 1
}
