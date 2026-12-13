[CmdletBinding()]
param(
    [string]$TaskName = 'WorkFollow-DSH-Bridge',
    [int]$LogMaxMB = 20,
    [int]$LogKeep = 5,
    [switch]$RunLoggedOff,
    [switch]$StartNow,
    [switch]$Status,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$startScript = Join-Path $Dir 'start-dsh.ps1'
$bridgeConfig = Join-Path $Dir 'bridge.json'
$dshHome = if ($env:WF_DSH_HOME) { $env:WF_DSH_HOME } else { Join-Path $Dir '.dsh-home' }
$logFile = Join-Path $dshHome 'bridge-service.log'

if ($Status) {
    $task = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Host "计划任务 $TaskName 未安装。"
        return
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath '\'
    Write-Host "任务名称: $TaskName"
    Write-Host "当前状态: $($task.State)"
    Write-Host "上次运行: $($info.LastRunTime) (退出码: $($info.LastTaskResult))"
    Write-Host "日志文件: $logFile"
    return
}

if ($Uninstall) {
    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.State -eq 'Running') {
            Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
        }
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
        Write-Host "已卸载后台常驻任务: $TaskName"
    } else {
        Write-Host "未找到计划任务: $TaskName"
    }
    return
}

if (-not (Test-Path -LiteralPath $startScript -PathType Leaf)) {
    throw "未找到启动脚本: $startScript"
}
if (-not (Test-Path -LiteralPath $bridgeConfig -PathType Leaf)) {
    throw "未找到配置文件: $bridgeConfig，请先复制 bridge.example.json 为 bridge.json 并完成配置。"
}

New-Item -ItemType Directory -Force -Path $dshHome | Out-Null

$psExe = (Get-Command powershell.exe -CommandType Application).Source
$psArgs = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -LogFile "{1}" -LogMaxMB {2} -LogKeep {3}' -f $startScript, $logFile, $LogMaxMB, $LogKeep
$action = New-ScheduledTaskAction -Execute $psExe -Argument $psArgs -WorkingDirectory $Dir

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

$account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$registration = @{ Force = $true; TaskPath = '\' }

if ($RunLoggedOff) {
    $credential = Get-Credential -UserName $account -Message '输入用于开机无人值守运行 WorkFollow DSH Bridge 的 Windows 账号密码'
    if (-not $credential) { throw '已取消注册后台任务。' }
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $registration.User = $credential.UserName
    $registration.Password = $credential.GetNetworkCredential().Password
    $registration.RunLevel = 'Limited'
} else {
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $account
    $registration.Principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
}

try {
    Register-ScheduledTask @registration -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Description 'WorkFollow DSH Bridge background daemon' | Out-Null
} finally {
    $registration.Remove('Password')
}

Write-Host "已注册后台常驻任务: $TaskName"
Write-Host "触发方式: $(if ($RunLoggedOff) { '系统开机自动启动（无人值守）' } else { '当前用户登录自动启动' })"
Write-Host "日志路径: $logFile (单文件上限 ${LogMaxMB} MB，保留 ${LogKeep} 份轮转)"

if ($StartNow) {
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
    Write-Host "已触发立即启动，请查看日志确认出现 loaded v0.1.16 与 session isolation ready。"
}
