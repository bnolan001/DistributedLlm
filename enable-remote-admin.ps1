#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Lets update-cluster.ps1 reach this worker over the admin share (\\<ip>\C$) and run remote taskkill.
.DESCRIPTION
    Sets LocalAccountTokenFilterPolicy=1, which disables UAC remote token filtering for local
    administrator accounts. This weakens security. Run with -Revert after updating to undo it.
#>
param([switch]$Revert)

$path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"

if ($Revert) {
    Remove-ItemProperty -Path $path -Name "LocalAccountTokenFilterPolicy" -ErrorAction SilentlyContinue
    Disable-NetFirewallRule -DisplayGroup "File and Printer Sharing"
    Write-Host "Remote admin access reverted." -ForegroundColor Green
} else {
    New-ItemProperty -Path $path -Name "LocalAccountTokenFilterPolicy" -Value 1 -PropertyType DWord -Force | Out-Null
    Enable-NetFirewallRule -DisplayGroup "File and Printer Sharing"
    # Limit the opened rules to the Private profile
    Get-NetFirewallRule -DisplayGroup "File and Printer Sharing" | Set-NetFirewallRule -Profile Private
    Write-Host "Remote admin access enabled (Private networks). Run with -Revert when finished." -ForegroundColor Yellow
}
