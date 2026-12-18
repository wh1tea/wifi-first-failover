#Requires -Version 5.1
<#
.SYNOPSIS
  Stops and removes WifiFirstFailover, restoring the original interface metrics.

.DESCRIPTION
  Requires an elevated (administrator) PowerShell session. Verifies that the tasks
  point to this product's installed script and hash before stopping them. Stops the
  guard first, then the worker, restores the saved original metrics, unregisters both
  tasks, and removes known installed files. If restoring fails, the tasks are left
  stopped and disabled and the snapshot is kept so the uninstall can be retried.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$taskPrefix = 'WifiFirstFailover'
$workerName = "$taskPrefix - Worker"
$guardName = "$taskPrefix - Guard"
$installDir = Join-Path $env:ProgramFiles 'WifiFirstFailover'
$installedScript = Join-Path $installDir 'WifiFirstFailover.ps1'
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-IsOurTask {
    param($Task, [string]$ModeName)
    if ($null -eq $Task) { return $false }
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $act = $actions[0]
    if (-not [string]::Equals([string]$act.Execute, $psExe, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $arg = [string]$act.Arguments
    $quoted = '"' + $installedScript + '"'
    if ($arg.IndexOf($quoted, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
    if (-not $arg.TrimEnd().EndsWith('-Mode ' + $ModeName, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $desc = [string]$Task.Description
    $prefix = 'WifiFirstFailover ' + $ModeName.ToLowerInvariant() + '. InstalledScriptSha256='
    if (-not $desc.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $false }
    $expectedHash = $desc.Substring($prefix.Length)
    if ($expectedHash -notmatch '^[0-9A-Fa-f]{64}$') { return $false }
    if (Test-Path -LiteralPath $installedScript -PathType Leaf) {
        $actualHash = (Get-FileHash -LiteralPath $installedScript -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($actualHash -ne $expectedHash) { return $false }
    }
    return $true
}

function Wait-TaskStopped {
    param([string]$TaskName)
    for ($i = 0; $i -lt 40; $i++) {
        $t = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
        if ($null -eq $t -or [string]$t.State -ne 'Running') { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

if (-not (Test-IsAdministrator)) {
    Write-Host 'Uninstall needs an elevated (administrator) PowerShell session.'
    exit 1
}

$workerTask = Get-ScheduledTask -TaskName $workerName -TaskPath '\' -ErrorAction SilentlyContinue
$guardTask = Get-ScheduledTask -TaskName $guardName -TaskPath '\' -ErrorAction SilentlyContinue
if ($null -eq $workerTask -and $null -eq $guardTask) {
    if (Test-Path -LiteralPath $installDir) {
        Write-Host "No WifiFirstFailover scheduled tasks were found. Existing directory was left untouched: $installDir"
        exit 1
    }
    Write-Host 'WifiFirstFailover is not installed.'
    exit 0
}
if ($null -ne $workerTask -and -not (Test-IsOurTask -Task $workerTask -ModeName 'Worker')) {
    Write-Host "Refusing to uninstall: scheduled task '$workerName' does not match the expected installed script and hash."
    exit 1
}
if ($null -ne $guardTask -and -not (Test-IsOurTask -Task $guardTask -ModeName 'Guard')) {
    Write-Host "Refusing to uninstall: scheduled task '$guardName' does not match the expected installed script and hash."
    exit 1
}
if (Test-Path -LiteralPath $installDir) {
    $dirItem = Get-Item -LiteralPath $installDir -Force
    if (($dirItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        Write-Host "Refusing to uninstall: $installDir is a reparse point."
        exit 1
    }
}

# Stop the guard first so it cannot race the restore, then stop the worker.
foreach ($name in @($guardName, $workerName)) {
    $task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -eq $task) { continue }
    try { Stop-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction Stop } catch { }
    if (-not (Wait-TaskStopped -TaskName $name)) {
        Write-Host "Could not stop scheduled task '$name'; aborting uninstall."
        exit 1
    }
}

# Prevent a logon during restore from restarting them.
foreach ($name in @($workerName, $guardName)) {
    $task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -eq $task) { continue }
    foreach ($trigger in @($task.Triggers)) {
        if ($trigger.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' -and [bool]$trigger.Enabled) {
            $trigger.Enabled = $false
            $null = Set-ScheduledTask -TaskName $name -TaskPath '\' -Trigger $trigger
        }
    }
}

$snapshotPath = Join-Path $installDir 'metrics-snapshot.json'
if (Test-Path -LiteralPath $snapshotPath -PathType Leaf) {
    $restoreScript = Join-Path $PSScriptRoot 'WifiFirstFailover.ps1'
    if (-not (Test-Path -LiteralPath $restoreScript -PathType Leaf)) {
        Write-Host "Cannot restore metrics: $restoreScript is missing. Tasks remain installed but stopped/disabled."
        exit 1
    }
    & $psExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $restoreScript -Mode Restore -StateDirectory $installDir
    $restoreExit = $LASTEXITCODE
    if ($restoreExit -ne 0) {
        Write-Host "Metric restore failed (exit $restoreExit). Tasks remain installed but stopped/disabled; the snapshot was kept in $installDir. Fix the cause and run Uninstall.ps1 again."
        exit 1
    }
    Write-Host 'Original interface metrics restored.'
} else {
    Write-Host 'No metric snapshot was present; nothing to restore.'
}

foreach ($name in @($workerName, $guardName)) {
    $task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction Stop
    }
}

if (Test-Path -LiteralPath $installDir -PathType Container) {
    $knownFiles = @(
        'WifiFirstFailover.ps1', 'config.json', 'Set-AutoStart.ps1', 'README.md', 'LICENSE', 'THIRD-PARTY-NOTICES.md',
        'failover.log', 'failover.log.old', 'status.json', 'status.dryrun.json', 'metrics-snapshot.json',
        'worker.heartbeat', 'guard.heartbeat'
    )
    foreach ($file in $knownFiles) {
        $p = Join-Path $installDir $file
        if (Test-Path -LiteralPath $p -PathType Leaf) { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
    }
    $extraTemp = @(Get-ChildItem -LiteralPath $installDir -Force -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.tmp-*' -or $_.Name -like '*.bakreplace' })
    foreach ($tmp in $extraTemp) { Remove-Item -LiteralPath $tmp.FullName -Force -ErrorAction SilentlyContinue }
    $remaining = @(Get-ChildItem -LiteralPath $installDir -Force -ErrorAction SilentlyContinue)
    if ($remaining.Count -eq 0) {
        Remove-Item -LiteralPath $installDir -Force -ErrorAction Stop
        Write-Host "Removed $installDir"
    } else {
        Write-Host "Removed known installed files. Unknown files remain in $installDir and were left in place:"
        foreach ($item in $remaining) { Write-Host ("  " + $item.Name) }
    }
}

foreach ($name in @($workerName, $guardName)) {
    if ($null -ne (Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue)) {
        Write-Host "Warning: scheduled task '$name' still exists."
        exit 1
    }
}
Write-Host 'WifiFirstFailover uninstalled.'
exit 0
