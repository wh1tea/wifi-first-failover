#Requires -Version 5.1
<#
.SYNOPSIS
  Enable, disable, or show automatic start at logon for the installed tasks.

.DESCRIPTION
  Only toggles the AtLogOn triggers of 'WifiFirstFailover - Worker' and
  'WifiFirstFailover - Guard'. It does not start or stop the tasks now.
  Manual Start-ScheduledTask still works while auto-start is disabled.

.EXAMPLE
  .\Set-AutoStart.ps1 Status
  .\Set-AutoStart.ps1 Enable
  .\Set-AutoStart.ps1 Disable
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Enable','Disable','Status')]
    [string]$Action = 'Status'
)

$ErrorActionPreference = 'Stop'
$taskPrefix = 'WifiFirstFailover'
$taskNames = @("$taskPrefix - Worker", "$taskPrefix - Guard")

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$tasks = @()
foreach ($name in $taskNames) {
    $task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -eq $task) {
        Write-Host "Scheduled task '$name' was not found. Run Install.ps1 first."
        exit 1
    }
    $tasks += $task
}

if ($Action -ne 'Status' -and -not (Test-IsAdministrator)) {
    Write-Host "$Action needs an elevated (administrator) PowerShell session."
    exit 1
}

$want = $true
if ($Action -eq 'Disable') { $want = $false }

foreach ($task in $tasks) {
    $logonTriggers = @($task.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
    if ($logonTriggers.Count -eq 0) {
        Write-Host ("{0}: has no logon trigger (state={1})." -f $task.TaskName, $task.State)
        continue
    }
    if ($Action -eq 'Status') {
        $enabled = @($logonTriggers | Where-Object { [bool]$_.Enabled }).Count -gt 0
        Write-Host ("{0}: state={1}; auto-start at logon={2}" -f $task.TaskName, $task.State, $(if ($enabled) { 'Enabled' } else { 'Disabled' }))
        continue
    }
    foreach ($trigger in $logonTriggers) {
        if ([bool]$trigger.Enabled -ne $want) {
            $trigger.Enabled = $want
            $null = Set-ScheduledTask -TaskName $task.TaskName -TaskPath '\' -Trigger $trigger
        }
    }
    $stateLabel = 'Enabled'
    if (-not $want) { $stateLabel = 'Disabled' }
    Write-Host ("{0}: auto-start at logon set to {1} (current task state={2})." -f $task.TaskName, $stateLabel, $task.State)
}

if ($Action -ne 'Status') {
    Write-Host 'Auto-start preference applies at next logon; running tasks were left unchanged.'
}
