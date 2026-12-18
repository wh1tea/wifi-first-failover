#Requires -Version 5.1
<#
.SYNOPSIS
  Wi-Fi-first network failover for Windows using interface metrics and Task Scheduler.

.DESCRIPTION
  Worker mode prefers a healthy Wi-Fi connection. When Wi-Fi signal is weak or real
  connectivity probes fail repeatedly, it prefers a healthy backup line (physical
  Ethernet first, then a phone USB tether). It returns to Wi-Fi only after signal,
  probes and timers all agree. No adapter names are hardcoded.

  Guard mode restores the original metrics if the worker disappears while metrics
  are still modified. Restore mode restores them once from the saved snapshot.

  While a per-user Windows system proxy points at a loopback endpoint, the worker
  keeps the original Windows metrics and pauses failover so the proxy client's
  egress path is not changed underneath it. Normal operation resumes when that
  proxy setting is disabled.

.PARAMETER Mode
  Worker (default), Guard, Restore, Check, or Status.

.PARAMETER ConfigPath
  Path to config.json. Defaults to config.json next to this script.

.PARAMETER StateDirectory
  Where runtime files (status, snapshot, logs, heartbeats) are written. Defaults to
  the script directory. Mainly useful for tests and dry runs.

.PARAMETER DryRun
  Probe and log decisions but never change interface metrics.

.PARAMETER Cycles
  Worker/Guard only: exit after this many cycles. 0 means run forever.
#>
[CmdletBinding()]
param(
    [ValidateSet('Worker','Guard','Restore','Check','Status')]
    [string]$Mode = 'Worker',
    [string]$ConfigPath = '',
    [string]$StateDirectory = '',
    [switch]$DryRun,
    [int]$Cycles = 0
)

$ErrorActionPreference = 'Continue'
$script:AppName = 'WifiFirstFailover'
$script:TaskPrefix = 'WifiFirstFailover'
$script:Root = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($StateDirectory)) { $StateDirectory = $PSScriptRoot }
if (-not (Test-Path -LiteralPath $StateDirectory -PathType Container)) {
    $null = New-Item -ItemType Directory -Path $StateDirectory -Force
}
$script:StateDir = (Resolve-Path -LiteralPath $StateDirectory).Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $script:Root 'config.json' }
$script:ConfigPath = $ConfigPath
$script:Paths = @{
    Config          = $ConfigPath
    Log             = Join-Path $script:StateDir 'failover.log'
    OldLog          = Join-Path $script:StateDir 'failover.log.old'
    Status          = Join-Path $script:StateDir 'status.json'
    DryRunStatus    = Join-Path $script:StateDir 'status.dryrun.json'
    Snapshot        = Join-Path $script:StateDir 'metrics-snapshot.json'
    WorkerHeartbeat = Join-Path $script:StateDir 'worker.heartbeat'
    GuardHeartbeat  = Join-Path $script:StateDir 'guard.heartbeat'
}
$script:EchoLog = [bool]$DryRun
$script:Config = $null

function Get-DefaultConfig {
    return @{
        Version                = 1
        CheckIntervalSeconds   = 3
        WifiWeakSignalPercent  = 50
        WifiGoodSignalPercent  = 65
        FailureThreshold       = 3
        RecoveryThreshold      = 3
        MinBackupDwellSeconds  = 15
        WifiPreferredMetric    = 5
        WifiDegradedMetric     = 100
        BackupPreferredMetric  = 20
        BackupStandbyMetric    = 80
        ProbeTimeoutMs         = 1200
        ProbeMinSuccess        = 2
        Targets                = @(
            @{ Address = '223.5.5.5'; Port = 443 },
            @{ Address = '223.6.6.6'; Port = 443 },
            @{ Address = '119.29.29.29'; Port = 53 }
        )
        BackupPriority         = @('Ethernet','Tether')
        TetherPattern          = 'Remote NDIS|RNDIS|Apple Mobile Device|iPhone|iPad|Android|CDC NCM|Tether'
        VirtualPattern         = 'Hyper-V|vEthernet|VMware|VirtualBox|Virtual|Loopback|Wintun|WireGuard|Tailscale|ZeroTier|TAP|TUN|Bluetooth|WSL|VPN|Kernel Debug|WAN Miniport|Pseudo|Wi-Fi Direct'
        FlushDnsOnSwitch       = $true
        LogMaxKB               = 1024
    }
}

function ConvertTo-RangeInt {
    param($Value, [string]$Name, [int]$Min, [int]$Max)
    $n = 0
    if (-not [int]::TryParse([string]$Value, [ref]$n)) { throw "Config '$Name' must be an integer." }
    if ($n -lt $Min -or $n -gt $Max) { throw "Config '$Name' must be between $Min and $Max (got $n)." }
    return $n
}

function ConvertTo-ValidatedConfig {
    param($InputConfig)
    if ($null -eq $InputConfig) { throw 'Config is empty.' }
    $defaults = Get-DefaultConfig
    $c = @{}
    foreach ($k in $defaults.Keys) { $c[$k] = $defaults[$k] }
    if ($InputConfig -is [System.Collections.IDictionary]) {
        foreach ($k in @($InputConfig.Keys)) {
            if (-not $c.ContainsKey([string]$k)) { throw "Unknown config key: $k" }
            $c[[string]$k] = $InputConfig[$k]
        }
    } else {
        foreach ($p in $InputConfig.PSObject.Properties) {
            if (-not $c.ContainsKey($p.Name)) { throw "Unknown config key: $($p.Name)" }
            $c[$p.Name] = $p.Value
        }
    }
    $c.Version = 1
    $c.CheckIntervalSeconds  = ConvertTo-RangeInt $c.CheckIntervalSeconds 'CheckIntervalSeconds' 1 60
    $c.WifiWeakSignalPercent = ConvertTo-RangeInt $c.WifiWeakSignalPercent 'WifiWeakSignalPercent' 1 99
    $c.WifiGoodSignalPercent = ConvertTo-RangeInt $c.WifiGoodSignalPercent 'WifiGoodSignalPercent' 1 100
    if ($c.WifiGoodSignalPercent -le $c.WifiWeakSignalPercent) { throw "Config 'WifiGoodSignalPercent' must be greater than 'WifiWeakSignalPercent'." }
    $c.FailureThreshold      = ConvertTo-RangeInt $c.FailureThreshold 'FailureThreshold' 1 20
    $c.RecoveryThreshold     = ConvertTo-RangeInt $c.RecoveryThreshold 'RecoveryThreshold' 1 20
    $c.MinBackupDwellSeconds = ConvertTo-RangeInt $c.MinBackupDwellSeconds 'MinBackupDwellSeconds' 0 600
    $c.WifiPreferredMetric   = ConvertTo-RangeInt $c.WifiPreferredMetric 'WifiPreferredMetric' 1 9999
    $c.WifiDegradedMetric    = ConvertTo-RangeInt $c.WifiDegradedMetric 'WifiDegradedMetric' 1 9999
    $c.BackupPreferredMetric = ConvertTo-RangeInt $c.BackupPreferredMetric 'BackupPreferredMetric' 1 9999
    $c.BackupStandbyMetric   = ConvertTo-RangeInt $c.BackupStandbyMetric 'BackupStandbyMetric' 1 9999
    if ($c.WifiPreferredMetric -ge $c.BackupStandbyMetric) { throw "Config 'WifiPreferredMetric' must be lower than 'BackupStandbyMetric'." }
    if ($c.BackupPreferredMetric -ge $c.WifiDegradedMetric) { throw "Config 'BackupPreferredMetric' must be lower than 'WifiDegradedMetric'." }
    if ($c.BackupPreferredMetric -ge $c.BackupStandbyMetric) { throw "Config 'BackupPreferredMetric' must be lower than 'BackupStandbyMetric'." }
    $c.ProbeTimeoutMs = ConvertTo-RangeInt $c.ProbeTimeoutMs 'ProbeTimeoutMs' 200 10000
    $c.LogMaxKB = ConvertTo-RangeInt $c.LogMaxKB 'LogMaxKB' 64 102400

    $targets = @()
    foreach ($t in @($c.Targets)) {
        if ($null -eq $t) { continue }
        $address = [string]$t.Address
        $ip = $null
        try { $ip = [System.Net.IPAddress]::Parse($address) } catch { throw "Config target address is not a valid IPv4 address: $address" }
        if ($ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { throw "Config target must be IPv4: $address" }
        $port = ConvertTo-RangeInt $t.Port ("Targets[$address].Port") 1 65535
        $targets += @{ Address = $address; Port = $port }
    }
    if ($targets.Count -lt 1 -or $targets.Count -gt 16) { throw "Config 'Targets' must contain 1 to 16 endpoints." }
    $c.Targets = $targets
    $c.ProbeMinSuccess = ConvertTo-RangeInt $c.ProbeMinSuccess 'ProbeMinSuccess' 1 $targets.Count

    $prio = @()
    foreach ($x in @($c.BackupPriority)) {
        $v = [string]$x
        if ($v -notin @('Ethernet','Tether')) { throw "Config BackupPriority entries must be 'Ethernet' or 'Tether' (got '$v')." }
        if ($prio -notcontains $v) { $prio += $v }
    }
    if ($prio.Count -lt 1) { throw "Config 'BackupPriority' must not be empty." }
    $c.BackupPriority = $prio

    foreach ($name in @('TetherPattern','VirtualPattern')) {
        $pattern = [string]$c[$name]
        if ([string]::IsNullOrWhiteSpace($pattern)) { throw "Config '$name' must not be empty." }
        try { $null = New-Object System.Text.RegularExpressions.Regex($pattern) } catch { throw "Config '$name' is not a valid regular expression: $($_.Exception.Message)" }
        $c[$name] = $pattern
    }
    try { $c.FlushDnsOnSwitch = [System.Convert]::ToBoolean($c.FlushDnsOnSwitch) } catch { throw "Config 'FlushDnsOnSwitch' must be true or false." }
    return $c
}

function Read-ConfigFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Config file not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $obj = $raw | ConvertFrom-Json
    return ConvertTo-ValidatedConfig $obj
}

function Write-FileAtomic {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    $tmp = Join-Path $dir ('.tmp-' + [guid]::NewGuid().ToString('N'))
    $enc = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, $enc)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            $bak = $Path + '.bakreplace'
            if (Test-Path -LiteralPath $bak -PathType Leaf) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::Replace($tmp, $Path, $bak)
            if (Test-Path -LiteralPath $bak -PathType Leaf) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }
        } else { Move-Item -LiteralPath $tmp -Destination $Path }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Write-Log {
    param([string]$Level, [string]$Message)
    $line = '{0} [{1}] [{2}] {3}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $PID, $Level, $Message
    if ($script:EchoLog) { Write-Host $line }
    if ($null -eq $script:LogFileDisabled) {
        try {
            $maxBytes = 1048576
            if ($script:Config -and $script:Config.ContainsKey('LogMaxKB')) { $maxBytes = [int]$script:Config.LogMaxKB * 1024 }
            if ((Test-Path -LiteralPath $script:Paths.Log -PathType Leaf) -and ((Get-Item -LiteralPath $script:Paths.Log).Length -gt $maxBytes)) {
                if (Test-Path -LiteralPath $script:Paths.OldLog) { Remove-Item -LiteralPath $script:Paths.OldLog -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $script:Paths.Log -Destination $script:Paths.OldLog -Force
            }
            Add-Content -LiteralPath $script:Paths.Log -Value $line -Encoding UTF8
        } catch { }
    }
}

function Update-Heartbeat {
    param([string]$Path)
    try { [System.IO.File]::WriteAllText($Path, (Get-Date).ToUniversalTime().ToString('o')) } catch { }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Enter-ExclusiveMutex {
    param([string]$Name)
    $m = New-Object System.Threading.Mutex($false, $Name)
    $got = $false
    try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { $m.Dispose(); return $null }
    return $m
}

# ---------- Adapter discovery (no hardcoded aliases) ----------

function Get-AdapterKind {
    param($Adapter, [hashtable]$Config)
    $desc = [string]$Adapter.InterfaceDescription
    if ($desc -match $Config.VirtualPattern) { return $null }
    if ($Adapter.HardwareInterface -and ($Adapter.InterfaceType -eq 71 -or $Adapter.NdisPhysicalMedium -eq 9)) {
        return 'WiFi'
    }
    if ($desc -match $Config.TetherPattern) {
        return 'Tether'
    }
    if ($Adapter.HardwareInterface -and $Adapter.InterfaceType -eq 6 -and $Adapter.NdisPhysicalMedium -eq 14) {
        return 'Ethernet'
    }
    return $null
}

function Get-ManagedAdapters {
    param([hashtable]$Config)
    $result = @()
    $raw = @()
    try { $raw = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue) } catch { return $result }
    foreach ($a in $raw) {
        if ([string]$a.Status -eq 'Not Present') { continue }
        $kind = Get-AdapterKind -Adapter $a -Config $Config
        if (-not $kind) { continue }
        $key = ''
        try { $key = ([guid]$a.InterfaceGuid).ToString('D').ToLowerInvariant() } catch { continue }
        if ([string]::IsNullOrWhiteSpace($key)) { continue }
        $result += [pscustomobject]@{
            Key             = $key
            Kind            = $kind
            Name            = [string]$a.Name
            Description     = [string]$a.InterfaceDescription
            InterfaceIndex  = [int]$a.ifIndex
            Status          = [string]$a.Status
            LinkSpeed       = [string]$a.LinkSpeed
            Ipv4            = $null
            Signal          = $null
            Healthy         = $false
            ProbeSuccess    = 0
            ProbeAttempted  = 0
            ProbeAvgMs      = $null
        }
    }
    return $result
}

function Get-AdapterIPv4 {
    param([int]$InterfaceIndex)
    $addresses = @(Get-NetIPAddress -InterfaceIndex $InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -eq 'Preferred' -and $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '0.0.0.0' })
    if ($addresses.Count -gt 0) { return [string]$addresses[0].IPAddress }
    return $null
}

# ---------- Wi-Fi signal ----------

function ConvertFrom-WlanInterfacesOutput {
    param([string[]]$Lines)
    $map = @{}
    $guid = $null
    $signal = $null
    $all = @($Lines) + @('')
    foreach ($line in $all) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($guid -and $null -ne $signal) {
                if (-not $map.ContainsKey($guid) -or $signal -gt $map[$guid]) { $map[$guid] = $signal }
            }
            $guid = $null
            $signal = $null
            continue
        }
        if ($line -match '^\s*GUID\s*:\s*\{?([0-9a-fA-F-]{36})\}?\s*$') {
            $guid = $Matches[1].ToLowerInvariant()
            continue
        }
        if ($guid -and $line -match '^\s*[^:]+:\s*(\d{1,3})\s*%\s*$') {
            $sig = [int]$Matches[1]
            if ($sig -ge 0 -and $sig -le 100) { $signal = $sig }
        }
    }
    return $map
}

function Get-WifiSignalMap {
    try { $lines = @(& netsh.exe wlan show interfaces 2>$null) } catch { return @{} }
    return ConvertFrom-WlanInterfacesOutput -Lines $lines
}

# ---------- Source-bound connectivity probes ----------

function Test-TcpProbe {
    param([string]$SourceIp, [string]$Address, [int]$Port, [int]$TimeoutMs)
    $socket = $null
    try {
        $src = [System.Net.IPAddress]::Parse($SourceIp)
        $dst = [System.Net.IPAddress]::Parse($Address)
        $socket = New-Object System.Net.Sockets.Socket(
            [System.Net.Sockets.AddressFamily]::InterNetwork,
            [System.Net.Sockets.SocketType]::Stream,
            [System.Net.Sockets.ProtocolType]::Tcp)
        $socket.Bind((New-Object System.Net.IPEndPoint($src, 0)))
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        # Use the BeginConnect(EndPoint, ...) APM overload: Windows PowerShell 5.1
        # (.NET Framework) exposes neither ConnectAsync(IPAddress, int) nor a
        # Task-returning ConnectAsync(EndPoint).
        $remote = New-Object System.Net.IPEndPoint($dst, $Port)
        $async = $socket.BeginConnect($remote, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return [pscustomobject]@{ Success = $false; LatencyMs = $null } }
        $socket.EndConnect($async)
        $sw.Stop()
        if ($socket.Connected) {
            return [pscustomobject]@{ Success = $true; LatencyMs = [int]$sw.ElapsedMilliseconds }
        }
        return [pscustomobject]@{ Success = $false; LatencyMs = $null }
    } catch {
        return [pscustomobject]@{ Success = $false; LatencyMs = $null }
    } finally {
        if ($socket) { try { $socket.Dispose() } catch { } }
    }
}

function Test-Connectivity {
    param([string]$SourceIp, [hashtable]$Config)
    $targets = @($Config.Targets)
    $min = [int]$Config.ProbeMinSuccess
    $total = $targets.Count
    $success = 0
    $attempted = 0
    $lat = @()
    for ($i = 0; $i -lt $total; $i++) {
        if ($success -ge $min) { break }
        if (($total - $i) -lt ($min - $success)) { break }
        $t = $targets[$i]
        $r = Test-TcpProbe -SourceIp $SourceIp -Address ([string]$t.Address) -Port ([int]$t.Port) -TimeoutMs ([int]$Config.ProbeTimeoutMs)
        $attempted++
        if ($r.Success) { $success++; $lat += [int]$r.LatencyMs }
        if (($attempted - $success) -gt ($total - $min)) { break }
    }
    $avg = $null
    if ($lat.Count -gt 0) { $avg = [math]::Round((($lat | Measure-Object -Average).Average), 1) }
    return [pscustomobject]@{ Healthy = ($success -ge $min); Success = $success; Attempted = $attempted; AvgMs = $avg }
}

function Get-Observation {
    param([hashtable]$Config)
    $signals = Get-WifiSignalMap
    $adapters = @(Get-ManagedAdapters -Config $Config)
    foreach ($a in $adapters) {
        if ($a.Status -eq 'Up') {
            $ip = Get-AdapterIPv4 -InterfaceIndex $a.InterfaceIndex
            $a.Ipv4 = $ip
            if ($a.Kind -eq 'WiFi' -and $signals.ContainsKey($a.Key)) { $a.Signal = [int]$signals[$a.Key] }
            if ($ip) {
                $probe = Test-Connectivity -SourceIp $ip -Config $Config
                $a.ProbeSuccess = $probe.Success
                $a.ProbeAttempted = $probe.Attempted
                $a.ProbeAvgMs = $probe.AvgMs
                $a.Healthy = [bool]$probe.Healthy
            }
        }
    }
    $wifi = @($adapters | Where-Object { $_.Kind -eq 'WiFi' })
    $backups = @($adapters | Where-Object { $_.Kind -ne 'WiFi' })
    return @{ Adapters = $adapters; Wifi = $wifi; Backups = $backups }
}

function Get-WifiSnapshot {
    param($Observation, [hashtable]$Config)
    $list = @($Observation.Wifi)
    if ($list.Count -eq 0) {
        return [pscustomobject]@{ Present = $false; Key = $null; Name = $null; Up = $false; Signal = $null; Usable = $false; Stays = $false; Good = $false }
    }
    $sorted = @($list | Sort-Object -Property @{ Expression = { if ($_.Healthy -and $_.Status -eq 'Up' -and $_.Ipv4) { 3 } elseif ($_.Status -eq 'Up' -and $_.Ipv4) { 2 } else { 1 } }; Descending = $true }, @{ Expression = { if ($null -ne $_.Signal) { [int]$_.Signal } else { -1 } }; Descending = $true })
    $w = $sorted[0]
    $up = ($w.Status -eq 'Up')
    $hasIp = [bool]($w.Ipv4)
    $signal = $w.Signal
    $usable = $up -and $hasIp -and [bool]$w.Healthy
    $weak = ($null -ne $signal) -and ([int]$signal -lt [int]$Config.WifiWeakSignalPercent)
    $stays = $usable -and (-not $weak)
    $good = $usable -and ($null -ne $signal) -and ([int]$signal -ge [int]$Config.WifiGoodSignalPercent)
    return [pscustomobject]@{ Present = $true; Key = $w.Key; Name = $w.Name; Up = $up; Signal = $signal; Usable = $usable; Stays = $stays; Good = $good }
}

function Select-Backup {
    param([object[]]$Backups, [hashtable]$Config, [string]$ExcludeKey = '')
    $rank = @{}
    for ($i = 0; $i -lt $Config.BackupPriority.Count; $i++) { $rank[[string]$Config.BackupPriority[$i]] = $i }
    $healthy = @()
    foreach ($b in @($Backups)) {
        if ($null -eq $b) { continue }
        if ($b.Healthy -and $b.Status -eq 'Up' -and $b.Ipv4 -and $b.Key -ne $ExcludeKey) { $healthy += $b }
    }
    if ($healthy.Count -eq 0) { return $null }
    $sorted = @($healthy | Sort-Object -Property @{ Expression = { if ($rank.ContainsKey([string]$_.Kind)) { [int]$rank[[string]$_.Kind] } else { 99 } } }, @{ Expression = { [int]$_.InterfaceIndex } })
    return $sorted[0]
}

function Get-DesiredMetricPlan {
    param([string]$Mode, [string]$ActiveKey, $Adapters, [hashtable]$Config)
    $plan = @{}
    if ($Mode -eq 'Auto') { return $plan }
    foreach ($a in @($Adapters)) {
        if ($Mode -eq 'Wifi') {
            if ($a.Kind -eq 'WiFi') { $m = [int]$Config.WifiPreferredMetric } else { $m = [int]$Config.BackupStandbyMetric }
        } else {
            if ($a.Kind -eq 'WiFi') { $m = [int]$Config.WifiDegradedMetric }
            elseif ($a.Key -eq $ActiveKey) { $m = [int]$Config.BackupPreferredMetric }
            else { $m = [int]$Config.BackupStandbyMetric }
        }
        $plan[[string]$a.Key] = $m
    }
    return $plan
}

# ---------- Local system proxy detection ----------

function ConvertFrom-WinInetProxySettings {
    param($ProxyEnable, [string]$ProxyServer = '')
    $enabled = $false
    $enableNumber = 0
    if ([int]::TryParse(([string]$ProxyEnable).Trim(), [ref]$enableNumber)) { $enabled = ($enableNumber -eq 1) }
    $serverText = ''
    if ($null -ne $ProxyServer) { $serverText = $ProxyServer.Trim() }
    $localEndpoints = @()
    if ($enabled -and $serverText) {
        foreach ($part in @($serverText -split ';')) {
            $piece = $part.Trim()
            if (-not $piece) { continue }
            $endpoint = $piece
            if ($piece.Contains('=')) {
                $eq = $piece.IndexOf('=')
                $protocol = $piece.Substring(0, $eq).Trim().ToLowerInvariant()
                if ($protocol -notin @('http','https','socks','ftp')) { continue }
                $endpoint = $piece.Substring($eq + 1).Trim()
            }
            if (-not $endpoint) { continue }
            $endpoint = [regex]::Replace($endpoint, '^[a-zA-Z][a-zA-Z0-9+.-]*://', '')
            $uri = $null
            if (-not [System.Uri]::TryCreate('http://' + $endpoint, [System.UriKind]::Absolute, [ref]$uri)) { continue }
            $hostName = ([string]$uri.Host).Trim('[',']')
            $isLoopback = $hostName.Equals('localhost', [System.StringComparison]::OrdinalIgnoreCase)
            $address = $null
            if (-not $isLoopback -and [System.Net.IPAddress]::TryParse($hostName, [ref]$address)) {
                $isLoopback = [System.Net.IPAddress]::IsLoopback($address)
            }
            if ($isLoopback -and ($localEndpoints -notcontains $endpoint)) { $localEndpoints += $endpoint }
        }
    }
    $reason = 'disabled or not configured'
    if ($enabled -and $localEndpoints.Count -gt 0) { $reason = 'enabled loopback proxy' }
    elseif ($enabled) { $reason = 'enabled without a loopback endpoint' }
    return [pscustomobject]@{
        Active      = ($enabled -and $localEndpoints.Count -gt 0)
        ProxyEnable = ([string]$ProxyEnable)
        ProxyServer = $serverText
        Endpoints   = @($localEndpoints)
        Reason      = $reason
    }
}

function Get-SystemProxyState {
    $proxyEnable = $null
    $proxyServer = ''
    try {
        $settings = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        $enableProp = $settings.PSObject.Properties['ProxyEnable']
        $serverProp = $settings.PSObject.Properties['ProxyServer']
        if ($null -ne $enableProp) { $proxyEnable = $enableProp.Value }
        if ($null -ne $serverProp -and $null -ne $serverProp.Value) { $proxyServer = [string]$serverProp.Value }
    } catch {
        return ConvertFrom-WinInetProxySettings -ProxyEnable $null -ProxyServer ''
    }
    return ConvertFrom-WinInetProxySettings -ProxyEnable $proxyEnable -ProxyServer $proxyServer
}

# ---------- State machine ----------

function New-MonitorState {
    return @{
        Mode              = 'Auto'
        ActiveKey         = $null
        ActiveName        = $null
        WifiFailStreak    = 0
        BackupFailStreak  = 0
        WifiGoodStreak    = 0
        DwellStartUtc     = (Get-Date).ToUniversalTime()
        LastChangeReason  = 'Starting'
    }
}

function Step-MonitorState {
    param([hashtable]$State, $Wifi, [object[]]$Backups, [hashtable]$Config, [datetime]$NowUtc)
    $oldMode = $State.Mode
    $oldActive = $State.ActiveKey
    $reason = $null
    $wifiGood = [bool]$Wifi.Good
    $wifiStays = [bool]$Wifi.Stays

    if ($State.Mode -eq 'Auto') {
        if ($wifiGood) {
            $State.Mode = 'Wifi'
            $State.ActiveKey = $null
            $State.ActiveName = $null
            $State.WifiFailStreak = 0
            $State.BackupFailStreak = 0
            $State.WifiGoodStreak = 0
            $State.DwellStartUtc = $NowUtc
            $reason = "Wi-Fi is healthy (signal $($Wifi.Signal)%)"
        } else {
            $b = Select-Backup -Backups $Backups -Config $Config
            if ($b) {
                $State.Mode = 'Backup'
                $State.ActiveKey = $b.Key
                $State.ActiveName = $b.Name
                $State.WifiFailStreak = 0
                $State.BackupFailStreak = 0
                $State.WifiGoodStreak = 0
                $State.DwellStartUtc = $NowUtc
                $reason = "Wi-Fi is not ready; backup $($b.Name) ($($b.Kind)) is healthy"
            }
        }
    } elseif ($State.Mode -eq 'Wifi') {
        if ($wifiStays) {
            $State.WifiFailStreak = 0
        } else {
            $failedChecks = [int]$State.WifiFailStreak + 1
            $State.WifiFailStreak = $failedChecks
            if ($failedChecks -ge [int]$Config.FailureThreshold) {
                $b = Select-Backup -Backups $Backups -Config $Config
                if ($b) {
                    $State.Mode = 'Backup'
                    $State.ActiveKey = $b.Key
                    $State.ActiveName = $b.Name
                    $State.WifiFailStreak = 0
                    $State.BackupFailStreak = 0
                    $State.WifiGoodStreak = 0
                    $State.DwellStartUtc = $NowUtc
                    $cause = "signal $($Wifi.Signal)%"
                    if (-not $Wifi.Up) { $cause = 'adapter down' }
                    elseif (-not $Wifi.Present -or [string]::IsNullOrEmpty([string]$Wifi.Key)) { $cause = 'adapter missing' }
                    elseif (-not $Wifi.Usable) { $cause = 'connectivity probe failed' }
                    elseif ($null -ne $Wifi.Signal -and [int]$Wifi.Signal -lt [int]$Config.WifiWeakSignalPercent) { $cause = "weak signal $($Wifi.Signal)%" }
                    $reason = "Wi-Fi unhealthy for $failedChecks checks ($cause); switching to backup $($b.Name) ($($b.Kind))"
                } else {
                    $State.WifiFailStreak = [int]$Config.FailureThreshold
                    # No working backup: keep Wi-Fi preferred; it is the best chance of connectivity.
                }
            }
        }
    } elseif ($State.Mode -eq 'Backup') {
        if ($wifiGood) { $State.WifiGoodStreak = [int]$State.WifiGoodStreak + 1 } else { $State.WifiGoodStreak = 0 }
        $active = $null
        foreach ($b in @($Backups)) { if ($b.Key -eq $State.ActiveKey) { $active = $b; break } }
        if ($active -and $active.Healthy -and $active.Status -eq 'Up' -and $active.Ipv4) { $State.BackupFailStreak = 0 }
        else { $State.BackupFailStreak = [int]$State.BackupFailStreak + 1 }
        $dwell = ($NowUtc - [datetime]$State.DwellStartUtc).TotalSeconds
        if ($wifiGood -and $State.WifiGoodStreak -ge [int]$Config.RecoveryThreshold -and $dwell -ge [int]$Config.MinBackupDwellSeconds) {
            $State.Mode = 'Wifi'
            $State.ActiveKey = $null
            $State.ActiveName = $null
            $State.WifiFailStreak = 0
            $State.BackupFailStreak = 0
            $State.WifiGoodStreak = 0
            $State.DwellStartUtc = $NowUtc
            $reason = "Wi-Fi recovered (signal $($Wifi.Signal)%)"
        } elseif ($State.BackupFailStreak -ge [int]$Config.FailureThreshold) {
            $alt = Select-Backup -Backups $Backups -Config $Config -ExcludeKey ([string]$State.ActiveKey)
            if ($alt) {
                $prevName = $State.ActiveName
                $State.ActiveKey = $alt.Key
                $State.ActiveName = $alt.Name
                $State.BackupFailStreak = 0
                $State.WifiGoodStreak = 0
                $State.DwellStartUtc = $NowUtc
                $reason = "Backup $prevName failed; switching to backup $($alt.Name) ($($alt.Kind))"
            } else {
                $prevName = $State.ActiveName
                $State.Mode = 'Wifi'
                $State.ActiveKey = $null
                $State.ActiveName = $null
                $State.WifiFailStreak = 0
                $State.BackupFailStreak = 0
                $State.WifiGoodStreak = 0
                $State.DwellStartUtc = $NowUtc
                $reason = "Backup $prevName failed and no other backup is healthy; preferring Wi-Fi"
            }
        }
    }
    $switched = ($State.Mode -ne $oldMode) -or ($State.ActiveKey -ne $oldActive)
    if ($switched) { $State.LastChangeReason = $reason }
    return [pscustomobject]@{ State = $State; Switched = $switched; ModeBefore = $oldMode; ActiveBefore = $oldActive; Reason = $reason }
}

# ---------- Metrics snapshot / apply / restore ----------

function Get-MetricState {
    param([int]$InterfaceIndex, [string]$Family)
    $row = Get-NetIPInterface -InterfaceIndex $InterfaceIndex -AddressFamily $Family -PolicyStore ActiveStore -ErrorAction Stop
    return @{ AutomaticMetric = [string]$row.AutomaticMetric; InterfaceMetric = [int]$row.InterfaceMetric }
}

function Read-Snapshot {
    $snap = @{}
    if (-not (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf)) { return $snap }
    $raw = Get-Content -LiteralPath $script:Paths.Snapshot -Raw -Encoding UTF8
    $obj = $raw | ConvertFrom-Json
    foreach ($e in @($obj.Entries)) {
        if ($null -eq $e) { continue }
        $h = @{ Key = [string]$e.Key; Kind = [string]$e.Kind; Description = [string]$e.Description; LastIndex = [int]$e.LastIndex; IPv4 = $null; IPv6 = $null }
        foreach ($fam in @('IPv4','IPv6')) {
            $sub = $e.$fam
            if ($null -ne $sub) { $h[$fam] = @{ AutomaticMetric = [string]$sub.AutomaticMetric; InterfaceMetric = [int]$sub.InterfaceMetric } }
        }
        $snap[$h.Key] = $h
    }
    return $snap
}

function Save-Snapshot {
    param([hashtable]$Snapshot)
    $entries = @()
    foreach ($k in @($Snapshot.Keys)) {
        $e = $Snapshot[$k]
        $entries += [ordered]@{
            Key         = $e.Key
            Kind        = $e.Kind
            Description = $e.Description
            LastIndex   = [int]$e.LastIndex
            IPv4        = $e.IPv4
            IPv6        = $e.IPv6
        }
    }
    $obj = [ordered]@{ Version = 1; SavedAtUtc = (Get-Date).ToUniversalTime().ToString('o'); Entries = $entries }
    Write-FileAtomic -Path $script:Paths.Snapshot -Text ($obj | ConvertTo-Json -Depth 8)
}

function Sync-Metrics {
    param([hashtable]$Config, $Observation, [string]$Mode, [string]$ActiveKey, [bool]$DryRun)
    $snap = Read-Snapshot
    if ($Mode -eq 'Auto') {
        if ($snap.Count -gt 0) {
            if ($DryRun) { Write-Log 'INFO' 'DryRun: would restore original metrics' }
            else { $null = Restore-Metrics -Reason 'Auto mode' }
        }
        return
    }
    $plan = Get-DesiredMetricPlan -Mode $Mode -ActiveKey $ActiveKey -Adapters $Observation.Adapters -Config $Config
    $present = @{}
    foreach ($a in @($Observation.Adapters)) { $present[$a.Key] = $a }
    $snapshotDirty = $false
    foreach ($key in @($present.Keys)) {
        $a = $present[$key]
        # A disabled adapter can briefly disappear from the IP interface CIM provider.
        # Its metrics cannot be read or applied until it is enabled again; skip quietly.
        if ($a.Status -eq 'Disabled') { continue }
        if (-not $snap.ContainsKey($key)) {
            $entry = @{ Key = $key; Kind = $a.Kind; Description = $a.Description; LastIndex = $a.InterfaceIndex; IPv4 = $null; IPv6 = $null }
            foreach ($fam in @('IPv4','IPv6')) {
                try { $entry[$fam] = Get-MetricState -InterfaceIndex $a.InterfaceIndex -Family $fam }
                catch { Write-Log 'WARN' ("Could not read original {0} metric for {1}: {2}" -f $fam, $a.Name, $_.Exception.Message) }
            }
            if ($null -eq $entry.IPv4 -and $null -eq $entry.IPv6) {
                Write-Log 'WARN' ("Skipping metrics for {0}: cannot read current state" -f $a.Description)
                continue
            }
            $snap[$key] = $entry
            $snapshotDirty = $true
        } else {
            if ([int]$snap[$key].LastIndex -ne [int]$a.InterfaceIndex -or $snap[$key].Kind -ne $a.Kind) {
                $snap[$key].LastIndex = [int]$a.InterfaceIndex
                $snap[$key].Kind = $a.Kind
                $snapshotDirty = $true
            }
        }
    }
    $toApply = @()
    foreach ($key in @($present.Keys)) {
        if (-not $snap.ContainsKey($key) -or -not $plan.ContainsKey($key)) { continue }
        $a = $present[$key]
        if ($a.Status -eq 'Disabled') { continue }
        $entry = $snap[$key]
        $desired = [int]$plan[$key]
        foreach ($fam in @('IPv4','IPv6')) {
            if ($null -eq $entry[$fam]) { continue }
            try { $cur = Get-MetricState -InterfaceIndex $a.InterfaceIndex -Family $fam }
            catch { Write-Log 'WARN' ("Could not read {0} {1} metric: {2}" -f $a.Name, $fam, $_.Exception.Message); continue }
            if ($cur.AutomaticMetric -ne 'Disabled' -or [int]$cur.InterfaceMetric -ne $desired) {
                $toApply += [pscustomobject]@{ Key = $key; Name = $a.Name; Kind = $a.Kind; InterfaceIndex = $a.InterfaceIndex; Family = $fam; CurrentAuto = $cur.AutomaticMetric; CurrentMetric = $cur.InterfaceMetric; Desired = $desired }
            }
        }
    }
    if ($toApply.Count -eq 0) {
        if ($snapshotDirty -and $snap.Count -gt 0 -and (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf)) { Save-Snapshot -Snapshot $snap }
        return
    }
    $desc = (@($toApply | ForEach-Object { '{0} {1} {2}->{3}' -f $_.Name, $_.Family, $_.CurrentMetric, $_.Desired }) -join '; ')
    if ($DryRun) {
        Write-Log 'INFO' "DryRun: would set metrics: $desc"
        return
    }
    if ($snapshotDirty -or -not (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf)) { Save-Snapshot -Snapshot $snap }
    foreach ($item in $toApply) {
        try {
            Set-NetIPInterface -InterfaceIndex $item.InterfaceIndex -AddressFamily $item.Family -InterfaceMetric $item.Desired -PolicyStore ActiveStore -ErrorAction Stop
            Write-Log 'INFO' ("Set metric: {0} ({1}) {2} = {3}" -f $item.Name, $item.Kind, $item.Family, $item.Desired)
        } catch {
            Write-Log 'ERROR' ("Failed to set {0} {1} metric to {2}: {3}" -f $item.Name, $item.Family, $item.Desired, $_.Exception.Message)
        }
    }
}

function Restore-Metrics {
    param([string]$Reason = 'restore', [bool]$DryRun = $false)
    if (-not (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf)) {
        return $true
    }
    $snap = Read-Snapshot
    if ($snap.Count -eq 0) {
        if (-not $DryRun) { Remove-Item -LiteralPath $script:Paths.Snapshot -Force -ErrorAction SilentlyContinue }
        return $true
    }
    $raw = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue)
    $byKey = @{}
    foreach ($a in $raw) {
        try { $k = ([guid]$a.InterfaceGuid).ToString('D').ToLowerInvariant(); $byKey[$k] = $a } catch { }
    }
    $failed = $false
    foreach ($key in @($snap.Keys)) {
        $e = $snap[$key]
        $ad = $byKey[$key]
        if (-not $ad) {
            Write-Log 'WARN' ("Restore: adapter not present, skipping: {0}" -f $e.Description)
            continue
        }
        $idx = [int]$ad.ifIndex
        foreach ($fam in @('IPv4','IPv6')) {
            $orig = $e[$fam]
            if ($null -eq $orig) { continue }
            if ($orig.AutomaticMetric -eq 'Enabled') {
                if ($DryRun) { Write-Log 'INFO' ("DryRun: would restore {0} {1} = automatic" -f $ad.Name, $fam); continue }
                try {
                    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily $fam -AutomaticMetric Enabled -PolicyStore ActiveStore -ErrorAction Stop
                    Write-Log 'INFO' ("Restored metric: {0} {1} = automatic" -f $ad.Name, $fam)
                } catch {
                    $failed = $true
                    Write-Log 'ERROR' ("Failed to restore {0} {1}: {2}" -f $ad.Name, $fam, $_.Exception.Message)
                }
            } else {
                if ($DryRun) { Write-Log 'INFO' ("DryRun: would restore {0} {1} = {2}" -f $ad.Name, $fam, $orig.InterfaceMetric); continue }
                try {
                    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily $fam -InterfaceMetric ([int]$orig.InterfaceMetric) -PolicyStore ActiveStore -ErrorAction Stop
                    Write-Log 'INFO' ("Restored metric: {0} {1} = {2}" -f $ad.Name, $fam, $orig.InterfaceMetric)
                } catch {
                    $failed = $true
                    Write-Log 'ERROR' ("Failed to restore {0} {1}: {2}" -f $ad.Name, $fam, $_.Exception.Message)
                }
            }
        }
    }
    if ($failed) {
        Write-Log 'ERROR' "One or more original metrics could not be restored; snapshot kept at $($script:Paths.Snapshot)"
        return $false
    }
    if (-not $DryRun) {
        Remove-Item -LiteralPath $script:Paths.Snapshot -Force -ErrorAction Stop
        Write-Log 'INFO' "Original metrics restored and snapshot cleared ($Reason)."
    }
    return $true
}

# ---------- Status ----------

function Write-StatusFile {
    param([hashtable]$State, $Observation, $WifiSnapshot, [bool]$DryRun, $SystemProxy = $null)
    $list = @()
    foreach ($a in @($Observation.Adapters)) {
        $m4 = $null
        $m6 = $null
        try { $r = Get-NetIPInterface -InterfaceIndex $a.InterfaceIndex -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop; $m4 = [ordered]@{ Metric = [int]$r.InterfaceMetric; Auto = [string]$r.AutomaticMetric } } catch { }
        try { $r = Get-NetIPInterface -InterfaceIndex $a.InterfaceIndex -AddressFamily IPv6 -PolicyStore ActiveStore -ErrorAction Stop; $m6 = [ordered]@{ Metric = [int]$r.InterfaceMetric; Auto = [string]$r.AutomaticMetric } } catch { }
        $list += [ordered]@{
            Key = $a.Key; Kind = $a.Kind; Name = $a.Name; Description = $a.Description; InterfaceIndex = $a.InterfaceIndex; Status = $a.Status; Ipv4 = $a.Ipv4; Signal = $a.Signal; Healthy = [bool]$a.Healthy; ProbeSuccess = $a.ProbeSuccess; ProbeAttempted = $a.ProbeAttempted; ProbeAvgMs = $a.ProbeAvgMs; IPv4Metric = $m4; IPv6Metric = $m6
        }
    }
    $proxyOut = [ordered]@{ Active = $false; Endpoints = @(); Reason = 'not sampled' }
    if ($null -ne $SystemProxy) {
        $proxyOut = [ordered]@{ Active = [bool]$SystemProxy.Active; Endpoints = @($SystemProxy.Endpoints); Reason = [string]$SystemProxy.Reason }
    }
    $now = Get-Date
    $s = [ordered]@{
        UpdatedAt = $now.ToString('o'); WorkerPid = $PID; Mode = $State.Mode; ActiveKey = $State.ActiveKey; ActiveName = $State.ActiveName; LastChangeReason = $State.LastChangeReason; WifiFailStreak = $State.WifiFailStreak; BackupFailStreak = $State.BackupFailStreak; WifiGoodStreak = $State.WifiGoodStreak; DwellSeconds = [math]::Round((($now.ToUniversalTime() - [datetime]$State.DwellStartUtc).TotalSeconds), 1); Wifi = $WifiSnapshot; Adapters = $list; SnapshotPresent = (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf); SystemProxy = $proxyOut; DryRun = $DryRun
    }
    $path = $script:Paths.Status
    if ($DryRun) { $path = $script:Paths.DryRunStatus }
    Write-FileAtomic -Path $path -Text ($s | ConvertTo-Json -Depth 8)
}

function Invoke-CheckMode {
    $cfg = Read-ConfigFile -Path $script:ConfigPath
    $script:Config = $cfg
    $script:LogFileDisabled = $true
    $obs = Get-Observation -Config $cfg
    $ws = Get-WifiSnapshot -Observation $obs -Config $cfg
    Write-Host 'WifiFirstFailover check - read-only, no metrics are changed.'
    Write-Host ("Wi-Fi rule: weak below {0}%, good at/above {1}%; failure threshold {2}, recovery threshold {3}, min backup dwell {4}s." -f $cfg.WifiWeakSignalPercent, $cfg.WifiGoodSignalPercent, $cfg.FailureThreshold, $cfg.RecoveryThreshold, $cfg.MinBackupDwellSeconds)
    if (@($obs.Adapters).Count -eq 0) {
        Write-Host 'No managed Wi-Fi, physical Ethernet, or recognized USB tether adapter was found.'
    } else {
        $rows = @($obs.Adapters | ForEach-Object {
            [pscustomobject]@{
                Kind = $_.Kind; Name = $_.Name; Status = $_.Status; IPv4 = $_.Ipv4; Signal = $(if ($null -ne $_.Signal) { "$($_.Signal)%" } else { '-' }); Healthy = $_.Healthy; Probes = ("{0}/{1}" -f $_.ProbeSuccess, $_.ProbeAttempted); AvgMs = $_.ProbeAvgMs; Description = $_.Description
            }
        })
        $rows | Format-Table -AutoSize | Out-String -Width 240 | Write-Host
    }
    if ($ws.Present) {
        Write-Host ("Primary Wi-Fi candidate: {0}; up={1}; signal={2}; usable={3}; staysInWifiMode={4}; goodEnoughToRecover={5}" -f $ws.Name, $ws.Up, $(if ($null -ne $ws.Signal) { "$($ws.Signal)%" } else { '-' }), $ws.Usable, $ws.Stays, $ws.Good)
    } else {
        Write-Host 'No Wi-Fi adapter was detected.'
    }
    $preferred = Select-Backup -Backups $obs.Backups -Config $cfg
    if ($preferred) { Write-Host ("Healthy backup candidate: {0} ({1}, index {2})" -f $preferred.Name, $preferred.Kind, $preferred.InterfaceIndex) }
    else { Write-Host 'No healthy backup candidate is currently reachable.' }
}

function Show-StatusInfo {
    $script:LogFileDisabled = $true
    if (-not (Test-Path -LiteralPath $script:Paths.Status -PathType Leaf)) {
        Write-Host "No worker status found at $($script:Paths.Status). Install and start the worker first, or run -Mode Check."
        return
    }
    try { $s = Get-Content -LiteralPath $script:Paths.Status -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Write-Host "Cannot read status file: $($_.Exception.Message)"; return }
    Write-Host ("UpdatedAt: {0}    WorkerPid: {1}    Mode: {2}    Active: {3}" -f $s.UpdatedAt, $s.WorkerPid, $s.Mode, $s.ActiveName)
    Write-Host ("Reason: {0}" -f $s.LastChangeReason)
    Write-Host ("Streaks: wifiFail={0} backupFail={1} wifiGood={2} dwell={3}s    SnapshotPresent={4}" -f $s.WifiFailStreak, $s.BackupFailStreak, $s.WifiGoodStreak, $s.DwellSeconds, $s.SnapshotPresent)
    if ($s.PSObject.Properties['SystemProxy'] -and $null -ne $s.SystemProxy) {
        if ($s.SystemProxy.Active) { Write-Host ("SystemProxy: ACTIVE on {0} - original Windows metrics kept; failover paused" -f (@($s.SystemProxy.Endpoints) -join ', ')) }
        else { Write-Host 'SystemProxy: not holding failover' }
    }
    if ($s.Wifi) { Write-Host ("Wi-Fi candidate: {0}; signal={1}; usable={2}; stays={3}; good={4}" -f $s.Wifi.Name, $s.Wifi.Signal, $s.Wifi.Usable, $s.Wifi.Stays, $s.Wifi.Good) }
    $rows = @($s.Adapters | ForEach-Object {
        [pscustomobject]@{ Kind = $_.Kind; Name = $_.Name; Status = $_.Status; IPv4 = $_.Ipv4; Signal = $_.Signal; Healthy = $_.Healthy; Probes = ("{0}/{1}" -f $_.ProbeSuccess, $_.ProbeAttempted); AvgMs = $_.ProbeAvgMs; MetricV4 = ("{0}/{1}" -f $_.IPv4Metric.Metric, $_.IPv4Metric.Auto); MetricV6 = ("{0}/{1}" -f $_.IPv6Metric.Metric, $_.IPv6Metric.Auto) }
    })
    if ($rows.Count -gt 0) { $rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Host }
}

# ---------- Worker / Guard loops ----------

function Invoke-WorkerMode {
    $script:Config = Read-ConfigFile -Path $script:ConfigPath
    if (-not $DryRun -and -not (Test-IsAdministrator)) { throw 'Worker mode needs an elevated (administrator) PowerShell session. Use -DryRun or -Mode Check to inspect without admin rights.' }
    $mutex = Enter-ExclusiveMutex -Name 'GlobalWifiFirstFailoverWorker'
    if ($null -eq $mutex) { Write-Log 'WARN' 'Another worker instance is already running; this instance exits.'; return }
    try {
        $state = New-MonitorState
        $configStamp = (Get-Item -LiteralPath $script:ConfigPath).LastWriteTimeUtc
        $cycle = 0
        $proxyHold = $false
        Write-Log 'INFO' ("Worker started (PID {0}, dryRun={1}); config={2}; state={3}" -f $PID, [bool]$DryRun, $script:ConfigPath, $script:StateDir)
        while ($true) {
            Update-Heartbeat -Path $script:Paths.WorkerHeartbeat
            $cycle++
            try {
                $stamp = (Get-Item -LiteralPath $script:ConfigPath).LastWriteTimeUtc
                if ($stamp -ne $configStamp) {
                    try {
                        $newCfg = Read-ConfigFile -Path $script:ConfigPath
                        $script:Config = $newCfg
                        Write-Log 'INFO' 'Configuration reloaded.'
                    } catch {
                        Write-Log 'ERROR' ("Configuration reload failed; keeping previous config: {0}" -f $_.Exception.Message)
                    }
                    $configStamp = $stamp
                }
                $cfg = $script:Config
                $proxyState = Get-SystemProxyState
                $obs = Get-Observation -Config $cfg
                $ws = Get-WifiSnapshot -Observation $obs -Config $cfg
                if ($proxyState.Active) {
                    $endpointLabel = (@($proxyState.Endpoints) -join ', ')
                    if (-not $proxyHold) {
                        Write-Log 'INFO' ("Local system proxy detected ({0}); pausing failover and keeping original Windows metrics." -f $endpointLabel)
                    }
                    $state = New-MonitorState
                    $state.LastChangeReason = ("Local system proxy {0} is enabled; keeping original Windows metrics and pausing failover" -f $endpointLabel)
                    $proxyHold = $true
                    Sync-Metrics -Config $cfg -Observation $obs -Mode 'Auto' -ActiveKey '' -DryRun ([bool]$DryRun)
                } else {
                    if ($proxyHold) { Write-Log 'INFO' 'Local system proxy no longer active; resuming automatic failover.'; $proxyHold = $false }
                    $prevMode = $state.Mode
                    $decision = Step-MonitorState -State $state -Wifi $ws -Backups $obs.Backups -Config $cfg -NowUtc ((Get-Date).ToUniversalTime())
                    if ($decision.Switched) {
                        $activeLabel = 'none'
                        if ($state.ActiveName) { $activeLabel = [string]$state.ActiveName }
                        Write-Log 'INFO' ("Mode {0} -> {1}; active={2}; reason={3}" -f $prevMode, $state.Mode, $activeLabel, $decision.Reason)
                    }
                    Sync-Metrics -Config $cfg -Observation $obs -Mode $state.Mode -ActiveKey ([string]$state.ActiveKey) -DryRun ([bool]$DryRun)
                    if ($decision.Switched -and -not $DryRun -and [bool]$cfg.FlushDnsOnSwitch) {
                        try { Clear-DnsClientCache -ErrorAction Stop; Write-Log 'INFO' 'DNS client cache flushed.' }
                        catch { Write-Log 'WARN' ("DNS flush failed: {0}" -f $_.Exception.Message) }
                    }
                }
                Write-StatusFile -State $state -Observation $obs -WifiSnapshot $ws -DryRun ([bool]$DryRun) -SystemProxy $proxyState
            } catch {
                Write-Log 'ERROR' ("Cycle error: {0}" -f $_.Exception.Message)
            }
            Update-Heartbeat -Path $script:Paths.WorkerHeartbeat
            if ($Cycles -gt 0 -and $cycle -ge $Cycles) { break }
            $sleepSeconds = [int]$script:Config.CheckIntervalSeconds
            if ($sleepSeconds -lt 1) { $sleepSeconds = 1 }
            Start-Sleep -Seconds $sleepSeconds
        }
    } finally {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
}

function Invoke-GuardMode {
    $script:Config = Read-ConfigFile -Path $script:ConfigPath
    if (-not $DryRun -and -not (Test-IsAdministrator)) { throw 'Guard mode needs an elevated (administrator) PowerShell session.' }
    $guardMutex = Enter-ExclusiveMutex -Name 'GlobalWifiFirstFailoverGuard'
    if ($null -eq $guardMutex) { Write-Log 'WARN' 'Another guard instance is already running; this instance exits.'; return }
    $workerProbe = New-Object System.Threading.Mutex($false, 'GlobalWifiFirstFailoverWorker')
    try {
        Write-Log 'INFO' ("Guard started (PID {0}, dryRun={1})" -f $PID, [bool]$DryRun)
        $cycle = 0
        while ($true) {
            Update-Heartbeat -Path $script:Paths.GuardHeartbeat
            $cycle++
            try {
                if (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf) {
                    $ownsWorkerLock = $false
                    try { $ownsWorkerLock = $workerProbe.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $ownsWorkerLock = $true }
                    if ($ownsWorkerLock) {
                        try {
                            if (Test-Path -LiteralPath $script:Paths.Snapshot -PathType Leaf) {
                                Write-Log 'WARN' 'Worker is not running while metrics are modified; guard is restoring original metrics.'
                                $ok = Restore-Metrics -Reason 'guard' -DryRun ([bool]$DryRun)
                                if ($ok) { Write-Log 'WARN' 'Guard restored original metrics.' }
                                else { Write-Log 'ERROR' 'Guard restore incomplete; will retry next cycle.' }
                            }
                        } finally {
                            try { $workerProbe.ReleaseMutex() } catch { }
                        }
                    }
                }
            } catch {
                Write-Log 'ERROR' ("Guard cycle error: {0}" -f $_.Exception.Message)
            }
            if ($Cycles -gt 0 -and $cycle -ge $Cycles) { break }
            $sleepSeconds = [int]$script:Config.CheckIntervalSeconds
            if ($sleepSeconds -lt 1) { $sleepSeconds = 1 }
            Start-Sleep -Seconds $sleepSeconds
        }
    } finally {
        try { $workerProbe.Dispose() } catch { }
        try { $guardMutex.ReleaseMutex() } catch { }
        try { $guardMutex.Dispose() } catch { }
    }
}

# ---------- Entry point ----------

switch ($Mode) {
    'Check' {
        Invoke-CheckMode
        exit 0
    }
    'Status' {
        Show-StatusInfo
        exit 0
    }
    'Restore' {
        $script:Config = Get-DefaultConfig
        try {
            if (Test-Path -LiteralPath $script:ConfigPath -PathType Leaf) { $script:Config = Read-ConfigFile -Path $script:ConfigPath }
        } catch { }
        if (-not (Test-IsAdministrator)) { Write-Host 'Restore mode needs an elevated (administrator) PowerShell session.'; exit 1 }
        try {
            $ok = Restore-Metrics -Reason 'manual restore' -DryRun ([bool]$DryRun)
            if ($ok) { if (-not $DryRun) { Write-Host 'Original metrics restored (or nothing to restore).' }; exit 0 }
            else { Write-Host 'Restore incomplete; snapshot kept. See failover.log.'; exit 1 }
        } catch {
            Write-Host ("Restore failed: {0}" -f $_.Exception.Message)
            exit 1
        }
    }
    'Worker' {
        try { Invoke-WorkerMode; exit 0 } catch { Write-Host ("Worker failed: {0}" -f $_.Exception.Message); exit 1 }
    }
    'Guard' {
        try { Invoke-GuardMode; exit 0 } catch { Write-Host ("Guard failed: {0}" -f $_.Exception.Message); exit 1 }
    }
}
