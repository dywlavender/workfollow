[CmdletBinding()]
param(
    [string]$ReviewTime = '22:15',
    [string]$NodePath,
    [switch]$RunLoggedOff,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$syncName = 'WorkFollow-DSH-HourlySync'
$reviewName = 'WorkFollow-DSH-NightlyReview'

if ($Uninstall) {
    foreach ($taskName in @($syncName, $reviewName)) {
        if (Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false
        }
    }
    return
}

if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'automation.json') -PathType Leaf)) {
    throw 'Copy automation.example.json to automation.json and configure the mirrors first.'
}
if (-not $NodePath) {
    $NodePath = (Get-Command node.exe -CommandType Application).Source
}
$node = (Resolve-Path -LiteralPath $NodePath).Path
$clock = [datetime]::ParseExact($ReviewTime, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)
$now = Get-Date
$nextHour = $now.Date.AddHours($now.Hour + 1)
$syncTrigger = New-ScheduledTaskTrigger -Once -At $nextHour -RepetitionInterval (New-TimeSpan -Hours 1)
$reviewTrigger = New-ScheduledTaskTrigger -Daily -At ($now.Date.Add($clock.TimeOfDay))
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable
$account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$registration = @{ Force = $true; TaskPath = '\' }
if ($RunLoggedOff) {
    $credential = Get-Credential -UserName $account -Message 'Enter the Windows account for unattended WorkFollow tasks.'
    if (-not $credential) { throw 'Task registration cancelled.' }
    $registration.User = $credential.UserName
    $registration.Password = $credential.GetNetworkCredential().Password
    $registration.RunLevel = 'Limited'
} else {
    $registration.Principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
}

function Register-AutomationTask($taskName, $scriptName, $trigger) {
    $entry = Join-Path $PSScriptRoot $scriptName
    $arguments = '/d /s /c ""{0}" --task "{1}""' -f $entry, $node
    $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument $arguments -WorkingDirectory $PSScriptRoot
    Register-ScheduledTask @registration -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings | Out-Null
}

try {
    Register-AutomationTask $syncName 'run-sync.bat' $syncTrigger
    Register-AutomationTask $reviewName 'run-nightly-review.bat' $reviewTrigger
} finally {
    $registration.Remove('Password')
}
Write-Host "Registered $syncName and $reviewName ($ReviewTime local time)."
