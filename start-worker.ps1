<#
.SYNOPSIS
    Runs the llama.cpp RPC worker in this window. No installation needed; Ctrl+C stops it.
.DESCRIPTION
    Looks for ggml-rpc-server.exe (or rpc-server.exe) in <BaseDir>\bin, then next to this script.
    While running it:
      * keeps the PC awake (nothing persistent is changed),
      * adds a temporary firewall rule allowing TCP <RpcPort> only from the head node, Private
        profile, wired interfaces (needs Administrator; removed on exit).
    The RPC protocol is unauthenticated and unencrypted: use only on a trusted LAN.
#>
param(
    [string]$HeadNodeIp = "192.168.1.50",
    [int]$RpcPort       = 50052,
    [string]$BaseDir    = $PSScriptRoot,
    [string]$BindHost   = "0.0.0.0",
    [int]$Threads       = 0,            # -t; 0 = llama.cpp default
    [ValidateSet("Wired","Any")]
    [string]$InterfaceType = "Wired",
    [switch]$NoFirewall,                # Skip the temporary firewall rule
    [switch]$SetEthernetPrivate         # Persistent: switch connected Public Ethernet profiles to Private
)

$ErrorActionPreference = "Stop"
$RuleName = "llama.cpp RPC Worker (temporary, Head Node Only)"

$ServerExe = @(
    (Join-Path $BaseDir "bin\ggml-rpc-server.exe"),
    (Join-Path $BaseDir "bin\rpc-server.exe"),
    (Join-Path $PSScriptRoot "ggml-rpc-server.exe"),
    (Join-Path $PSScriptRoot "rpc-server.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $ServerExe) {
    throw "ggml-rpc-server.exe not found. Extract llama-bXXXX-bin-win-cpu-x64.zip into $BaseDir\bin (all files, not just the exe)."
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$ruleAdded = $false

# Keep the system awake only while this script runs
Add-Type -Namespace Win32 -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
[void][Win32.Power]::SetThreadExecutionState(0x80000001)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED

try {
    if (-not $NoFirewall) {
        if ($isAdmin) {
            Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
            New-NetFirewallRule -DisplayName $RuleName -Direction Inbound -Protocol TCP -LocalPort $RpcPort `
                -RemoteAddress $HeadNodeIp -InterfaceType $InterfaceType -Action Allow -Profile Private | Out-Null
            $ruleAdded = $true
            Write-Host "Temporary firewall rule added: TCP $RpcPort from $HeadNodeIp ($InterfaceType, Private)." -ForegroundColor DarkGray
        } else {
            Write-Warning "Not running as Administrator: no firewall rule added. Windows may prompt to allow the app, or run this as Administrator."
        }
    }

    if ($SetEthernetPrivate -and $isAdmin) {
        Get-NetConnectionProfile | Where-Object { $_.InterfaceAlias -match "Ethernet" -and $_.NetworkCategory -eq "Public" } |
            ForEach-Object { Set-NetConnectionProfile -InterfaceIndex $_.InterfaceIndex -NetworkCategory Private }
    }

    $publicProfiles = Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq "Public" }
    if ($publicProfiles) {
        Write-Warning "Network '$($publicProfiles.Name -join ', ')' is Public; the firewall rule only applies to Private networks."
    }

    foreach ($nic in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.PhysicalMediaType -eq "802.3" -and $_.Status -eq "Up" })) {
        if ($nic.LinkSpeed -notmatch "Gbps") { Write-Warning "Adapter '$($nic.Name)' is linked at $($nic.LinkSpeed), not 1 Gbps." }
    }

    $rpcArgs = @("-H", $BindHost, "-p", $RpcPort, "-c")
    if ($Threads -gt 0) { $rpcArgs += @("-t", $Threads) }

    $ips = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" }).IPAddress
    Write-Host "`nWorker IPv4: $($ips -join ', ') | Allowed head: $HeadNodeIp | Port: $RpcPort" -ForegroundColor Cyan
    Write-Host "Starting: $ServerExe $($rpcArgs -join ' ')  (Ctrl+C to stop)`n" -ForegroundColor Cyan

    & $ServerExe @rpcArgs
} finally {
    [void][Win32.Power]::SetThreadExecutionState(0x80000000)   # ES_CONTINUOUS (clear)
    if ($ruleAdded) {
        Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        Write-Host "Temporary firewall rule removed." -ForegroundColor DarkGray
    }
}
