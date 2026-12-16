<#
.SYNOPSIS
    Foreground cluster supervisor for the head node. Run via start-head.ps1 (Ctrl+C to stop).
.DESCRIPTION
    Probes workers, picks the best tier whose .gguf exists, and (re)starts llama-server when the
    set of online workers changes. Stops llama-server when this script exits.
#>
param([string]$BaseDir = $PSScriptRoot)

$ErrorActionPreference = "Continue"
$ConfigPath = Join-Path $BaseDir "cluster-nodes.json"
$ServerExe  = Join-Path $BaseDir "bin\llama-server.exe"
$LogsDir    = Join-Path $BaseDir "logs"
$LogFile    = Join-Path $LogsDir "watchdog.log"
$ServerOut  = Join-Path $LogsDir "llama-server.out.log"
$ServerErr  = Join-Path $LogsDir "llama-server.err.log"
$MaxLogBytes = 5MB

New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null

$MissCounts = @{}
$HitCounts  = @{}
$OnlineSet  = @{}
$ServerProc = $null
$CurrentSig = ""

function Write-Log([string]$Message) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

function Invoke-LogRotation {
    $item = Get-Item $LogFile -ErrorAction SilentlyContinue
    if ($item -and $item.Length -gt $MaxLogBytes) {
        Move-Item $LogFile "$LogFile.1" -Force
    }
}

function Test-TcpPort([string]$Ip, [int]$Port, [int]$TimeoutMs = 800) {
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

# True when no slot is generating. Returns $true if /slots is unreachable (server down or loading).
function Test-ServerIdle($Head) {
    $headers = @{}
    if ($Head.apiKey) { $headers["Authorization"] = "Bearer $($Head.apiKey)" }
    try {
        $slots = Invoke-RestMethod -Uri "http://127.0.0.1:$($Head.port)/slots" -Headers $headers -TimeoutSec 3
        return -not (@($slots) | Where-Object { $_.is_processing })
    } catch {
        return $true
    }
}

function Wait-UntilServerIdle($Head, [int]$MaxWaitSec = 60) {
    $deadline = (Get-Date).AddSeconds($MaxWaitSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-ServerIdle $Head) { return }
        Start-Sleep -Seconds 2
    }
    Write-Log "Drain timed out after ${MaxWaitSec}s; stopping server with requests still in flight."
}

function Stop-ClusterServer($Head, [switch]$NoDrain) {
    if ($null -ne $ServerProc -and -not $ServerProc.HasExited) {
        if (-not $NoDrain) { Wait-UntilServerIdle -Head $Head -MaxWaitSec 60 }
        Stop-Process -Id $ServerProc.Id -Force -ErrorAction SilentlyContinue
    }
    # Clean up an orphaned llama-server still bound to the API port (never kill other processes)
    Get-NetTCPConnection -LocalPort $Head.port -State Listen -ErrorAction SilentlyContinue |
        ForEach-Object {
            $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -eq "llama-server") { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        }
    Start-Sleep -Seconds 2
}

# Optional splitWeight overrides the memory-based ratio (e.g. favor faster nodes)
function Get-SplitWeight($Node) {
    if ($null -ne $Node.splitWeight) { $Node.splitWeight } else { $Node.memoryBudgetGB }
}

function Resolve-ModelPath([string]$Path) {
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return Join-Path $BaseDir $Path
}

Write-Log "Watchdog started. Base: $BaseDir | Config: $ConfigPath (Ctrl+C to stop)"
$lastHead = $null

try {
    while ($true) {
        try {
            Invoke-LogRotation

            if (-not (Test-Path $ServerExe)) {
                Write-Log "Waiting for $ServerExe (extract the llama.cpp win-vulkan-x64 zip into $BaseDir\bin)..."
                Start-Sleep -Seconds 15
                continue
            }

            if (-not (Test-Path $ConfigPath)) {
                Write-Log "Missing $ConfigPath; retrying in 15s..."
                Start-Sleep -Seconds 15
                continue
            }

            $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
            $lastHead = $cfg.head
            $changed = $false

            foreach ($w in ($cfg.workers | Where-Object { $_.enabled })) {
                $key = "$($w.ip):$($w.port)"
                if (-not $MissCounts.ContainsKey($key)) {
                    $MissCounts[$key] = 0
                    $HitCounts[$key]  = 0
                    $OnlineSet[$key]  = $false
                }

                if (Test-TcpPort -Ip $w.ip -Port $w.port) {
                    $MissCounts[$key] = 0
                    $HitCounts[$key]++
                    if (-not $OnlineSet[$key] -and $HitCounts[$key] -ge 2) {
                        $OnlineSet[$key] = $true
                        $changed = $true
                        Write-Log "Worker ONLINE: $($w.name) ($key)"
                    }
                } else {
                    $HitCounts[$key] = 0
                    $MissCounts[$key]++
                    if ($OnlineSet[$key] -and $MissCounts[$key] -ge 3) {
                        $OnlineSet[$key] = $false
                        $changed = $true
                        Write-Log "Worker OFFLINE: $($w.name) ($key)"
                    }
                }
            }

            $activeWorkers = @($cfg.workers | Where-Object { $_.enabled -and $OnlineSet["$($_.ip):$($_.port)"] })
            $workerSum = ($activeWorkers | Measure-Object -Property memoryBudgetGB -Sum).Sum
            if ($null -eq $workerSum) { $workerSum = 0 }
            $totalGB = [int]$cfg.head.memoryBudgetGB + [int]$workerSum

            # Only consider tiers whose GGUF exists so missing optional tiers never crash-loop.
            # modelPath may be absolute or relative to the base folder.
            $availableTiers = @()
            foreach ($t in $cfg.tiers) {
                $resolved = Resolve-ModelPath $t.modelPath
                if (Test-Path $resolved) {
                    $t | Add-Member -NotePropertyName resolvedPath -NotePropertyValue $resolved -Force
                    $availableTiers += $t
                }
            }
            if ($availableTiers.Count -eq 0) {
                Write-Log "No GGUF models found on disk. Place a .gguf file in $BaseDir\models and check modelPath in cluster-nodes.json."
                Start-Sleep -Seconds 15
                continue
            }

            $tier = $availableTiers | Where-Object { $totalGB -ge $_.minTotalGB } | Sort-Object minTotalGB -Descending | Select-Object -First 1
            if ($null -eq $tier) {
                $tier = $availableTiers | Sort-Object minTotalGB | Select-Object -First 1
            }

            $rpcEndpoints = ($activeWorkers | ForEach-Object { "$($_.ip):$($_.port)" }) -join ","
            $splits = (@(Get-SplitWeight $cfg.head) + ($activeWorkers | ForEach-Object { Get-SplitWeight $_ })) -join ","
            $newSig = "$($tier.name)|$($tier.resolvedPath)|$rpcEndpoints|$splits"

            if ($changed -or $newSig -ne $CurrentSig -or ($null -eq $ServerProc) -or $ServerProc.HasExited) {
                Stop-ClusterServer -Head $cfg.head

                $llamaArgs = @(
                    "-m", "`"$($tier.resolvedPath)`"",
                    "--alias", "local-cluster",
                    "--host", $cfg.head.bindHost,
                    "--port", $cfg.head.port,
                    "-c", $cfg.head.contextSize,
                    "-ngl", "99",
                    "-fa", "on",
                    "--jinja",
                    "--no-mmap"
                )

                if ($cfg.head.apiKey) {
                    $llamaArgs += @("--api-key", $cfg.head.apiKey)
                }

                if ($cfg.head.threads)    { $llamaArgs += @("-t", $cfg.head.threads) }
                if ($cfg.head.batchSize)  { $llamaArgs += @("-b", $cfg.head.batchSize) }
                if ($cfg.head.ubatchSize) { $llamaArgs += @("-ub", $cfg.head.ubatchSize) }

                if ($cfg.head.kvCacheQuant) {
                    $llamaArgs += @("-ctk", $cfg.head.kvCacheQuant, "-ctv", $cfg.head.kvCacheQuant)
                }

                if ($activeWorkers.Count -gt 0) {
                    $llamaArgs += @("--rpc", $rpcEndpoints, "--tensor-split", $splits)
                }

                Write-Log "Launching $($tier.name) (${totalGB}GB pool) | Model: $(Split-Path $tier.resolvedPath -Leaf) | RPC: [$rpcEndpoints] | Split: [$splits]"
                $ServerProc = Start-Process `
                    -FilePath $ServerExe `
                    -ArgumentList $llamaArgs `
                    -RedirectStandardOutput $ServerOut `
                    -RedirectStandardError $ServerErr `
                    -PassThru `
                    -WindowStyle Hidden

                $CurrentSig = $newSig
            }
        } catch {
            Write-Log "Watchdog error: $($_.Exception.Message)"
        }

        Start-Sleep -Seconds 15
    }
} finally {
    Write-Log "Watchdog stopping; shutting down llama-server."
    if ($null -ne $lastHead) { Stop-ClusterServer -Head $lastHead -NoDrain }
}
