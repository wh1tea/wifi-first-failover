#Requires -Version 5.1
<#
.SYNOPSIS
  Installs WifiFirstFailover to Program Files and registers its scheduled tasks.

.DESCRIPTION
  Requires an elevated (administrator) PowerShell session. Copies the scripts and
  config to "$env:ProgramFiles\WifiFirstFailover" and registers two elevated,
  hidden AtLogOn tasks for the current user:
    WifiFirstFailover - Worker   runs the failover loop
    WifiFirstFailover - Guard    restores original metrics if the worker dies
  Both tasks are started immediately. By default their logon triggers are disabled;
  pass -AutoStart to enable automatic start at logon. Change it later with
  Set-AutoStart.ps1 Enable / Disable / Status.

.EXAMPLE
  .\Install.ps1
  .\Install.ps1 -AutoStart
#>
[CmdletBinding()]
param(
    [switch]$AutoStart
)

$ErrorActionPreference = 'Stop'
$taskPrefix = 'WifiFirstFailover'
$workerName = "$taskPrefix - Worker"
$guardName = "$taskPrefix - Guard"
$installDir = Join-Path $env:ProgramFiles 'WifiFirstFailover'
$installedScript = Join-Path $installDir 'WifiFirstFailover.ps1'
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$sourceFiles = @('WifiFirstFailover.ps1', 'config.json', 'Set-AutoStart.ps1', 'README.md', 'LICENSE', 'THIRD-PARTY-NOTICES.md')

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-LogonTriggerEnabled {
    param([string]$TaskName, [bool]$Enabled)
    $task = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
    foreach ($trigger in @($task.Triggers)) {
        if ($trigger.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger') {
            $trigger.Enabled = $Enabled
            $null = Set-ScheduledTask -TaskName $TaskName -TaskPath '\' -Trigger $trigger
        }
    }
}

# ---------- Preflight: no changes are made in this section ----------
if (-not (Test-IsAdministrator)) {
    throw 'Install needs an elevated (administrator) PowerShell session.'
}
foreach ($file in $sourceFiles) {
    $src = Join-Path $PSScriptRoot $file
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "Required source file is missing: $src" }
}
$parseErrors = $null
$tokens = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'WifiFirstFailover.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw 'WifiFirstFailover.ps1 has syntax errors; refusing to install.' }
$null = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
foreach ($name in @($workerName, $guardName)) {
    $existing = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -ne $existing) { throw "Scheduled task '$name' already exists. Uninstall the existing installation first." }
}
if (Test-Path -LiteralPath $installDir) {
    if (@(Get-ChildItem -LiteralPath $installDir -Force -ErrorAction Stop).Count -gt 0) {
        throw "Install directory already exists and is not empty: $installDir. Run Uninstall.ps1 or clear that folder first."
    }
}

# ---------- Install: rollback on any failure ----------
$modified = $false
try {
    $modified = $true
    if (-not (Test-Path -LiteralPath $installDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $installDir -Force
    }
    foreach ($file in $sourceFiles) {
        $dest = Join-Path $installDir $file
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $dest -Force
        Unblock-File -LiteralPath $dest -ErrorAction SilentlyContinue
    }
    $scriptHash = (Get-FileHash -LiteralPath $installedScript -Algorithm SHA256).Hash
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Highest
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 20 -RestartInterval (New-TimeSpan -Minutes 1) -Hidden
    $quotedScript = '"' + $installedScript + '"'
    $commonArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File $quotedScript"
    $workerAction = New-ScheduledTaskAction -Execute $psExe -Argument ($commonArgs + ' -Mode Worker') -WorkingDirectory $installDir
    $guardAction = New-ScheduledTaskAction -Execute $psExe -Argument ($commonArgs + ' -Mode Guard') -WorkingDirectory $installDir

    $null = Register-ScheduledTask -TaskName $workerName -TaskPath '\' -Action $workerAction -Trigger $trigger -Settings $settings -Principal $principal -Description ("WifiFirstFailover worker. InstalledScriptSha256=" + $scriptHash)
    $null = Register-ScheduledTask -TaskName $guardName -TaskPath '\' -Action $guardAction -Trigger $trigger -Settings $settings -Principal $principal -Description ("WifiFirstFailover guard. InstalledScriptSha256=" + $scriptHash)

    if (-not $AutoStart) {
        Set-LogonTriggerEnabled -TaskName $workerName -Enabled $false
        Set-LogonTriggerEnabled -TaskName $guardName -Enabled $false
    }

    Start-ScheduledTask -TaskName $workerName -TaskPath '\'
    Start-Sleep -Milliseconds 300
    Start-ScheduledTask -TaskName $guardName -TaskPath '\'

    $deadline = (Get-Date).AddSeconds(25)
    $ready = $false
    $lastProblem = 'worker has not written status yet'
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $wt = Get-ScheduledTask -TaskName $workerName -TaskPath '\' -ErrorAction SilentlyContinue
        $gt = Get-ScheduledTask -TaskName $guardName -TaskPath '\' -ErrorAction SilentlyContinue
        $statusPath = Join-Path $installDir 'status.json'
        if ($null -eq $wt -or $null -eq $gt) { $lastProblem = 'task disappeared'; continue }
        if ([string]$wt.State -ne 'Running' -or [string]$gt.State -ne 'Running') { $lastProblem = "task states worker=$($wt.State) guard=$($gt.State)"; continue }
        if (-not (Test-Path -LiteralPath $statusPath -PathType Leaf)) { $lastProblem = 'status.json is missing'; continue }
        try {
            $status = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $age = ((Get-Date) - [datetime]$status.UpdatedAt).TotalSeconds
            if ($age -gt 20) { $lastProblem = "status is stale ($([math]::Round($age, 1))s)"; continue }
            $ready = $true
            break
        } catch {
            $lastProblem = 'status.json is not readable yet'
        }
    }
    if (-not $ready) {
        $logPath = Join-Path $installDir 'failover.log'
        $tail = ''
        if (Test-Path -LiteralPath $logPath -PathType Leaf) { $tail = (Get-Content -LiteralPath $logPath -Tail 12 -ErrorAction SilentlyContinue | Out-String) }
        throw "Tasks did not become ready within 25s ($lastProblem). Log tail: $tail"
    }

    $autoLabel = 'Disabled (tasks still started now; run .\Set-AutoStart.ps1 Enable to auto-start at logon)'
    if ($AutoStart) { $autoLabel = 'Enabled at logon' }
    Write-Host 'WifiFirstFailover installed.'
    Write-Host "Install directory: $installDir"
    Write-Host "Tasks: '$workerName' and '$guardName' are running now."
    Write-Host "Auto-start: $autoLabel"
    Write-Host "Mode now: $($status.Mode); active backup: $(if ($status.ActiveName) { $status.ActiveName } else { 'none' })"
    Write-Host ('Check status:  & "' + $installedScript + '" -Mode Status')
    Write-Host 'Toggle startup: .\Set-AutoStart.ps1 Status | Enable | Disable'
    Write-Host 'Remove:         .\Uninstall.ps1'
    exit 0
} catch {
    $failure = $_.Exception.Message
    Write-Host "Install failed: $failure"
    if ($modified) {
        try { Stop-ScheduledTask -TaskName $guardName -TaskPath '\' -ErrorAction SilentlyContinue } catch { }
        try { Stop-ScheduledTask -TaskName $workerName -TaskPath '\' -ErrorAction SilentlyContinue } catch { }
        Start-Sleep -Milliseconds 600
        if (Test-Path -LiteralPath $installedScript -PathType Leaf) {
            try { & $psExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installedScript -Mode Restore | Out-Host } catch { }
        }
        foreach ($name in @($workerName, $guardName)) {
            try { Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue } catch { }
        }
        if (Test-Path -LiteralPath $installDir -PathType Container) {
            try { Remove-Item -LiteralPath $installDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    exit 1
}
