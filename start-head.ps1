<#
.SYNOPSIS
    Starts the head node (llama-server + worker supervisor) in this window. No installation needed.
.DESCRIPTION
    Run from the folder that holds bin\ (llama.cpp Vulkan build) and models\. On first run it
    creates bin, models and logs and a default cluster-nodes.json. While running it keeps the PC
    awake (nothing persistent is changed). Press Ctrl+C to stop llama-server and exit.
    Ignores any worker that isn't running; start workers with start-worker.ps1 on each laptop.
#>
param(
    [string]$BaseDir = $PSScriptRoot,
    [switch]$TuneAdapters   # Optional, persistent: disable power saving on wired adapters
)

$ErrorActionPreference = "Stop"
$ConfigFile   = Join-Path $BaseDir "cluster-nodes.json"
$WatchdogFile = Join-Path $PSScriptRoot "watchdog.ps1"

if (-not (Test-Path $WatchdogFile)) { throw "watchdog.ps1 must sit next to start-head.ps1." }

foreach ($dir in @("bin", "models", "logs")) {
    New-Item -ItemType Directory -Path (Join-Path $BaseDir $dir) -Force | Out-Null
}

if (-not (Test-Path $ConfigFile)) {
    @'
{
  "head": {
    "bindHost": "127.0.0.1",
    "port": 8080,
    "apiKey": "local-dev",
    "memoryBudgetGB": 20,
    "contextSize": 32768,
    "kvCacheQuant": "q8_0"
  },
  "workers": [
    { "name": "ThinkPad-T590",    "ip": "192.168.1.51", "port": 50052, "memoryBudgetGB": 38, "enabled": true },
    { "name": "Dell-HP-Worker-1", "ip": "192.168.1.52", "port": 50052, "memoryBudgetGB": 9,  "enabled": true },
    { "name": "Dell-HP-Worker-2", "ip": "192.168.1.53", "port": 50052, "memoryBudgetGB": 9,  "enabled": true }
  ],
  "tiers": [
    { "name": "Tier1-Solo-T14-MoE",          "minTotalGB": 0,  "modelPath": "models\\Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf" },
    { "name": "Tier2-Partial-32B-Q6",        "minTotalGB": 28, "modelPath": "models\\Qwen3-32B-Q6_K.gguf" },
    { "name": "Tier3-Dual-70B-Dense",        "minTotalGB": 55, "modelPath": "models\\Llama-3.3-70B-Instruct-Q4_K_M.gguf" },
    { "name": "Tier4-FullCluster-80B-Agent", "minTotalGB": 66, "modelPath": "models\\Qwen3-Coder-Next-Q4_K_M.gguf" }
  ]
}
'@ | Set-Content -Path $ConfigFile -Encoding UTF8
    Write-Host "Created $ConfigFile - review worker IPs, budgets and model filenames." -ForegroundColor Yellow
}

# Keep the system awake only while this script runs
Add-Type -Namespace Win32 -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
[void][Win32.Power]::SetThreadExecutionState(0x80000001)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED

if ($TuneAdapters) {
    foreach ($nic in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.PhysicalMediaType -eq "802.3" })) {
        Disable-NetAdapterPowerManagement -Name $nic.Name -ErrorAction SilentlyContinue
        foreach ($prop in @("Energy Efficient Ethernet", "Green Ethernet")) {
            Set-NetAdapterAdvancedProperty -Name $nic.Name -DisplayName $prop -DisplayValue "Disabled" -ErrorAction SilentlyContinue
        }
    }
}

foreach ($nic in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.PhysicalMediaType -eq "802.3" -and $_.Status -eq "Up" })) {
    $color = if ($nic.LinkSpeed -match "Gbps") { "Green" } else { "Yellow" }
    Write-Host "Wired adapter '$($nic.Name)': $($nic.LinkSpeed)" -ForegroundColor $color
}

Write-Host "`nEndpoint: http://127.0.0.1:8080/v1 (model: local-cluster). Ctrl+C to stop.`n" -ForegroundColor Cyan
try {
    & $WatchdogFile -BaseDir $BaseDir
} finally {
    [void][Win32.Power]::SetThreadExecutionState(0x80000000)   # ES_CONTINUOUS (clear)
}
