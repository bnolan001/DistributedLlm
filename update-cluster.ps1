#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Synchronizes llama.cpp release binaries across the ThinkPad T14 head node and all Windows 11 RPC workers.
.DESCRIPTION
    1. Resolves the newest bXXXX release (or a pinned -BuildTag) from ggml-org/llama.cpp that
       contains both win-vulkan-x64.zip and win-cpu-x64.zip (or uses -LocalZipDir).
    2. Downloads (verifying SHA-256 when GitHub provides it) and extracts into <BaseDir>\staging\.
    3. Stops the head's watchdog/llama-server, backs up <BaseDir>\bin, and updates the Vulkan binaries.
    4. For each enabled worker: stops its rpc server, mirrors the CPU binaries over \\<WorkerIP>\C$\<WorkerBinPath>.
    5. Starts nothing: restart workers (start-worker) and the head (start-head) yourself.
    Re-run after offline workers wake up; nodes already on the target build are skipped.
.EXAMPLE
    .\update-cluster.ps1 -BuildTag "b13170"
#>

param(
    [string]$BaseDir     = $PSScriptRoot,
    [string]$WorkerBinPath = "llama-cluster\bin",  # Path of the worker's bin folder relative to its C: drive
    [string]$BuildTag    = "",          # Blank = newest bXXXX build, or pin e.g. "b13170"
    [string]$LocalZipDir = "",          # Folder containing the two manually downloaded .zip files
    [switch]$Force,                     # Re-extract even if version.txt already matches
    [pscredential]$WorkerCredential     # Needed if workers use a different local admin than this PC
)

$ErrorActionPreference = "Stop"
$ConfigPath   = Join-Path $BaseDir "cluster-nodes.json"
$HeadBinDir   = Join-Path $BaseDir "bin"
$HeadBackup   = Join-Path $BaseDir "bin.bak"
$StagingDir   = Join-Path $BaseDir "staging"
$StageHeadDir = Join-Path $StagingDir "head-vulkan"
$StageWorkDir = Join-Path $StagingDir "worker-cpu"

if (-not (Test-Path $ConfigPath)) {
    throw "Missing $ConfigPath. Run start-head.ps1 once first."
}
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json

function Test-TcpPort([string]$Ip, [int]$Port, [int]$TimeoutMs = 1500) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($Ip, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Save-Asset($Asset, [string]$Path, $Headers) {
    if (-not (Test-Path $Path)) {
        Write-Host "      Downloading $($Asset.name)..." -ForegroundColor DarkGray
        Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $Path -Headers $Headers
    }
    if ($Asset.digest -match "^sha256:(.+)$") {
        $actual = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
        if ($actual -ne $Matches[1].ToUpper()) {
            Remove-Item $Path -Force
            throw "SHA-256 mismatch for $($Asset.name); deleted the download. Re-run to retry."
        }
    }
}

# Extra arguments for remote taskkill when explicit credentials were supplied
$RemoteAuth = @()
if ($WorkerCredential) {
    $RemoteAuth = @("/U", $WorkerCredential.UserName, "/P", $WorkerCredential.GetNetworkCredential().Password)
}

Write-Host "`n=== llama.cpp Cluster Synchronized Updater ===" -ForegroundColor Cyan

# 1. Resolve target release assets
New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null
$VulkanZip = $null
$CpuZip    = $null

if ($LocalZipDir) {
    Write-Host "[1/5] Using local archives in $LocalZipDir..." -ForegroundColor Yellow
    $VulkanZip = (Get-ChildItem -Path $LocalZipDir -Filter "llama-*-bin-win-vulkan-x64.zip" | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
    $CpuZip    = (Get-ChildItem -Path $LocalZipDir -Filter "llama-*-bin-win-cpu-x64.zip"    | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
    if (-not $VulkanZip -or -not $CpuZip) {
        throw "Could not find both llama-*-bin-win-vulkan-x64.zip and llama-*-bin-win-cpu-x64.zip in $LocalZipDir."
    }
    if ($VulkanZip -match "llama-(b\d+)-bin") { $BuildTag = $Matches[1] } else { $BuildTag = "local-custom" }
} else {
    Write-Host "[1/5] Querying ggml-org/llama.cpp releases on GitHub..." -ForegroundColor Yellow
    $Headers = @{ "User-Agent" = "LlamaClusterUpdater/1.0" }
    $ApiUrl  = if ($BuildTag) {
        "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/$BuildTag"
    } else {
        "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=15"
    }

    $Response = Invoke-RestMethod -Uri $ApiUrl -Headers $Headers
    $Releases = if ($Response -is [System.Array]) { $Response } else { @($Response) }

    $TargetRelease = $null
    $VulkanAsset   = $null
    $CpuAsset      = $null

    foreach ($rel in $Releases) {
        if ($rel.tag_name -notmatch "^b\d+$") { continue }
        $vAsset = $rel.assets | Where-Object { $_.name -match "^llama-b\d+-bin-win-vulkan-x64\.zip$" } | Select-Object -First 1
        $cAsset = $rel.assets | Where-Object { $_.name -match "^llama-b\d+-bin-win-cpu-x64\.zip$" }    | Select-Object -First 1
        if ($vAsset -and $cAsset) {
            $TargetRelease = $rel
            $VulkanAsset   = $vAsset
            $CpuAsset      = $cAsset
            $BuildTag      = $rel.tag_name
            break
        }
    }

    if (-not $TargetRelease) {
        throw "No matching bXXXX release with both win-vulkan-x64.zip and win-cpu-x64.zip was found."
    }

    Write-Host "      Target Build: $BuildTag (Published: $($TargetRelease.published_at))" -ForegroundColor Green

    $VulkanZip = Join-Path $StagingDir $VulkanAsset.name
    $CpuZip    = Join-Path $StagingDir $CpuAsset.name
    Save-Asset -Asset $VulkanAsset -Path $VulkanZip -Headers $Headers
    Save-Asset -Asset $CpuAsset    -Path $CpuZip    -Headers $Headers
}

# 2. Extract both builds into clean staging folders
Write-Host "[2/5] Extracting $BuildTag archives into staging..." -ForegroundColor Yellow
foreach ($dir in @($StageHeadDir, $StageWorkDir)) {
    if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
}
Expand-Archive -Path $VulkanZip -DestinationPath $StageHeadDir -Force
Expand-Archive -Path $CpuZip    -DestinationPath $StageWorkDir -Force
$BuildTag | Set-Content -Path (Join-Path $StageHeadDir "version.txt") -Encoding UTF8
$BuildTag | Set-Content -Path (Join-Path $StageWorkDir "version.txt") -Encoding UTF8

# 3. Stop Head Node Watchdog & update ThinkPad T14
Write-Host "[3/5] Updating ThinkPad T14 Head Node to $BuildTag..." -ForegroundColor Yellow
Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
    Where-Object { $_.CommandLine -match "watchdog\.ps1|start-head\.ps1" -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-Process -Name "llama-server" -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2

$HeadVerFile    = Join-Path $HeadBinDir "version.txt"
$CurrentHeadVer = if (Test-Path $HeadVerFile) { (Get-Content $HeadVerFile -Raw).Trim() } else { "" }
if ($Force -or $CurrentHeadVer -ne $BuildTag) {
    if (Test-Path $HeadBinDir) {
        if (Test-Path $HeadBackup) { Remove-Item $HeadBackup -Recurse -Force }
        Copy-Item -Path $HeadBinDir -Destination $HeadBackup -Recurse -Force
    } else {
        New-Item -ItemType Directory -Path $HeadBinDir -Force | Out-Null
    }
    robocopy $StageHeadDir $HeadBinDir /MIR /NFL /NDL /NJH /NJS | Out-Null
    Write-Host "      T14 updated: '$CurrentHeadVer' -> '$BuildTag' (previous build kept in $HeadBackup)" -ForegroundColor Green
} else {
    Write-Host "      T14 already on $BuildTag (skipped; pass -Force to overwrite)." -ForegroundColor DarkGray
}

# 4. Update every enabled worker defined in cluster-nodes.json
Write-Host "[4/5] Synchronizing Worker Nodes..." -ForegroundColor Yellow
$EnabledWorkers = @($cfg.workers | Where-Object { $_.enabled })

foreach ($w in $EnabledWorkers) {
    $ip   = $w.ip
    $port = [int]$w.port
    $name = $w.name
    Write-Host "`n  -> Worker: $name ($ip)" -ForegroundColor Cyan

    if (-not (Test-Connection -ComputerName $ip -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
        Write-Warning "     [OFFLINE] $name ($ip) is unreachable. Re-run update-cluster.ps1 when it comes online."
        continue
    }

    $RemoteDrive = "\\$ip\C$"
    $RemoteBin   = "\\$ip\C$\$WorkerBinPath"
    $Mapped      = $false

    try {
        if ($WorkerCredential) {
            New-PSDrive -Name "WorkerAdmin" -PSProvider FileSystem -Root $RemoteDrive -Credential $WorkerCredential -ErrorAction Stop | Out-Null
            $Mapped = $true
        }

        if (-not (Test-Path $RemoteDrive)) {
            Write-Warning "     [ACCESS DENIED] Cannot reach $RemoteDrive. Run enable-remote-admin.ps1 on $name (or pass -WorkerCredential)."
            continue
        }

        $RemoteVerFile  = Join-Path $RemoteBin "version.txt"
        $CurrentWorkVer = if (Test-Path $RemoteVerFile) { (Get-Content $RemoteVerFile -Raw).Trim() } else { "" }

        if (-not $Force -and $CurrentWorkVer -eq $BuildTag) {
            Write-Host "     Already on $BuildTag." -ForegroundColor DarkGray
            continue
        }

        taskkill.exe /S $ip @RemoteAuth /IM rpc-server.exe /F 2>$null | Out-Null
        taskkill.exe /S $ip @RemoteAuth /IM ggml-rpc-server.exe /F 2>$null | Out-Null
        Start-Sleep -Seconds 2

        if (-not (Test-Path $RemoteBin)) {
            New-Item -ItemType Directory -Path $RemoteBin -Force | Out-Null
        }

        robocopy $StageWorkDir $RemoteBin /MIR /NFL /NDL /NJH /NJS | Out-Null
        if ($LASTEXITCODE -ge 8) {
            Write-Warning "     robocopy failed (exit $LASTEXITCODE) for $name; worker may be in a partial state. Re-run with -Force."
            continue
        }

        Write-Host "     Updated '$CurrentWorkVer' -> '$BuildTag'. Start start-worker on $name again." -ForegroundColor Green
    } finally {
        if ($Mapped) {
            Remove-PSDrive -Name "WorkerAdmin" -Force -ErrorAction SilentlyContinue
        }
    }
}

# 5. Nothing is auto-started: launch workers first, then the head
Write-Host "`n[5/5] Done. Nodes updated to $BuildTag." -ForegroundColor Green
Write-Host "Restart manually: start-worker on each worker, then start-head on the T14.`n" -ForegroundColor Yellow
