#Requires -RunAsAdministrator
param(
    [int]$Port = 51820
)

$ruleName = "CoreDeck Agent (TCP $Port)"
$existing = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
if ($existing) {
    Remove-NetFirewallRule -DisplayName $ruleName
}

New-NetFirewallRule `
    -DisplayName $ruleName `
    -Direction Inbound `
    -Action Allow `
    -Protocol TCP `
    -LocalPort $Port `
    -Profile Private,Domain `
    -Description "Allow CoreDeck Android companion on Private/Domain LAN." | Out-Null

Write-Host "Firewall rule '$ruleName' configured for Private & Domain profiles (TCP $Port)." -ForegroundColor Green
