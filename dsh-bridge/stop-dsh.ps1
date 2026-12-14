[CmdletBinding()]
param(
  [int]$Port = 0,
  [string]$TaskName = "WorkFollow-DSH-Bridge"
)

$ErrorActionPreference = "Stop"
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = if ($env:WF_DSH_BRIDGE_CONFIG) { $env:WF_DSH_BRIDGE_CONFIG } else { Join-Path $Dir "bridge.json" }
$dshHome = if ($env:WF_DSH_HOME) { $env:WF_DSH_HOME } else { Join-Path $Dir ".dsh-home" }

if ($Port -le 0) {
  $Port = 3089
  if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try {
      $cfg = Get-Content -Raw -Encoding UTF8 $configPath | ConvertFrom-Json
      if ($cfg.port -and [int]$cfg.port -gt 0) { $Port = [int]$cfg.port }
    } catch {}
  }
}

$stoppedAny = $false

# 1. Stop scheduled background task first so Task Scheduler will not auto-restart it.
try {
  $task = Get-ScheduledTask -TaskName $TaskName -TaskPath "\" -ErrorAction SilentlyContinue
  if ($task -and $task.State -eq "Running") {
    Stop-ScheduledTask -TaskName $TaskName -TaskPath "\" -ErrorAction SilentlyContinue
    Write-Host "[workfollow-dsh-bridge] 已停止后台计划任务: $TaskName"
    $stoppedAny = $true
  }
} catch {}

function Get-ListeningPids([int]$TargetPort) {
  $pids = New-Object System.Collections.Generic.HashSet[int]
  try {
    $conns = Get-NetTCPConnection -LocalPort $TargetPort -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $conns) {
      if ($c.OwningProcess -gt 0) { [void]$pids.Add([int]$c.OwningProcess) }
    }
  } catch {}
  if ($pids.Count -eq 0) {
    try {
      $lines = & netstat.exe -ano -p tcp 2>$null
      foreach ($line in $lines) {
        if ($line -match "^\s*TCP\s+\S+:(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$") {
          if ([int]$Matches[1] -eq $TargetPort -and [int]$Matches[2] -gt 0) {
            [void]$pids.Add([int]$Matches[2])
          }
        }
      }
    } catch {}
  }
  return @($pids)
}

$targetPids = New-Object System.Collections.Generic.HashSet[int]

# 2. Match processes launched from this dsh-bridge directory (start-dsh.ps1 / resolved patch).
$resolvedPatch = (Join-Path $dshHome "workfollow-dsh.resolved.patch.yml").ToLowerInvariant()
$resolvedPatchPosix = $resolvedPatch.Replace("\", "/")
$startScript = (Join-Path $Dir "start-dsh.ps1").ToLowerInvariant()
try {
  $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
  foreach ($p in $procs) {
    if ($p.ProcessId -eq $PID -or [string]::IsNullOrWhiteSpace($p.CommandLine)) { continue }
    $cmd = $p.CommandLine.ToLowerInvariant()
    if ($cmd.Contains($resolvedPatch) -or $cmd.Contains($resolvedPatchPosix) -or $cmd.Contains($startScript)) {
      [void]$targetPids.Add([int]$p.ProcessId)
    }
  }
} catch {}

# 3. Also include any node/dsh process still listening on the configured bridge port.
foreach ($listenPid in (Get-ListeningPids $Port)) {
  if ($listenPid -eq $PID) { continue }
  try {
    $proc = Get-Process -Id $listenPid -ErrorAction SilentlyContinue
    if ($proc -and $proc.ProcessName -match '^(node|dsh)$') {
      [void]$targetPids.Add($listenPid)
    }
  } catch {}
}

# 4. Terminate matched process trees cleanly.
foreach ($procId in $targetPids) {
  try {
    if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
      & taskkill.exe /PID $procId /T /F 2>$null | Out-Null
      Write-Host "[workfollow-dsh-bridge] 已结束进程树 PID=$procId"
      $stoppedAny = $true
    }
  } catch {}
}

# 5. Wait up to 5 seconds for port release.
$deadline = (Get-Date).AddSeconds(5)
while ((Get-Date) -lt $deadline) {
  if ((Get-ListeningPids $Port).Count -eq 0) { break }
  Start-Sleep -Milliseconds 250
}

$remaining = Get-ListeningPids $Port
if ($remaining.Count -gt 0) {
  Write-Error "端口 $Port 仍被进程占用（PID: $($remaining -join ', ')），请以管理员身份运行 stop-dsh.bat 或手动排查。"
  exit 1
}

if ($stoppedAny) {
  Write-Host "[workfollow-dsh-bridge] DSH Bridge 已完全停止（端口 $Port 已释放）。"
} else {
  Write-Host "[workfollow-dsh-bridge] 未发现运行中的 DSH Bridge（端口 $Port 空闲）。"
}
exit 0
