#Requires -RunAsAdministrator
param(
    [string]$ExePath = "C:\Users\lenovo\Documents\Projects\coredeck\dist\CoreDeck-Windows-x64\CoreDeck.Agent.exe"
)

if (-not (Test-Path $ExePath)) {
    Write-Error "CoreDeck.Agent.exe tidak ditemukan di: $ExePath`nBuild dulu via dotnet publish sebelum daftar AutoStart."
    exit 1
}

$taskName = "CoreDeck Agent AutoStart"
$existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($existing) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}

$action = New-ScheduledTaskAction -Execute $ExePath -WorkingDirectory (Split-Path $ExePath)
$trigger = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Description "Jalankan CoreDeck Windows Agent otomatis saat login." | Out-Null

Write-Host "Task Scheduler '$taskName' berhasil didaftarkan (AtLogOn, RunLevel Highest)." -ForegroundColor Green
