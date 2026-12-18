#Requires -Version 5.1
<#
  Offline decision-logic tests. Does not touch adapter metrics or scheduled tasks.
  Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'WifiFirstFailover.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ("Syntax errors in WifiFirstFailover.ps1: " + ($parseErrors | ForEach-Object { $_.Message } | Out-String)) }

$needed = @(
    'Get-DefaultConfig', 'ConvertTo-RangeInt', 'ConvertTo-ValidatedConfig',
    'Get-AdapterKind', 'ConvertFrom-WlanInterfacesOutput', 'Get-WifiSnapshot',
    'Select-Backup', 'Get-DesiredMetricPlan', 'ConvertFrom-WinInetProxySettings',
    'New-MonitorState', 'Step-MonitorState'
)
$defs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($needed -contains $n.Name) }, $true))
foreach ($name in $needed) {
    if (@($defs | Where-Object { $_.Name -eq $name }).Count -eq 0) { throw "Missing function needed by tests: $name" }
}
foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }

$script:Tests = 0
$script:Checks = 0
$script:Failed = 0

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    $script:Tests++
    try {
        & $Body
        Write-Host "ok   - $Name"
    } catch {
        $script:Failed++
        Write-Host "FAIL - $Name : $($_.Exception.Message)"
    }
}
function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    $script:Checks++
    if ($Actual -ne $Expected) { throw "$Message (expected '$Expected', got '$Actual')" }
}
function Assert-True {
    param($Condition, [string]$Message)
    $script:Checks++
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Block, [string]$Message)
    $script:Checks++
    $threw = $false
    try { $null = & $Block } catch { $threw = $true }
    if (-not $threw) { throw "Expected an error: $Message" }
}
function New-AdapterMock {
    param([string]$Description, [int]$Type, [int]$Medium, [bool]$Hardware)
    return [pscustomobject]@{ InterfaceDescription = $Description; InterfaceType = $Type; NdisPhysicalMedium = $Medium; HardwareInterface = $Hardware }
}
function New-BackupMock {
    param([string]$Key, [string]$Kind, [bool]$Healthy = $true, [int]$Index = 1, [string]$Name = '')
    if (-not $Name) { $Name = "$Kind $Key" }
    $status = 'Up'
    if (-not $Healthy) { $status = 'Up' }
    return [pscustomobject]@{ Key = $Key; Kind = $Kind; Name = $Name; InterfaceIndex = $Index; Healthy = $Healthy; Status = $status; Ipv4 = '192.0.2.10' }
}
function New-WifiMock {
    param([bool]$Stays, [bool]$Good, $Signal = 80)
    $up = [bool]($Stays -or $Good)
    return [pscustomobject]@{ Present = $true; Key = 'wifi'; Name = 'Wi-Fi'; Up = $up; Signal = $Signal; Usable = [bool]$Stays; Stays = [bool]$Stays; Good = [bool]$Good }
}
function Get-WifiPlan {
    param([string]$Mode, [string]$Active, [hashtable]$Config)
    $adapters = @(
        [pscustomobject]@{ Key = 'wifi'; Kind = 'WiFi' },
        [pscustomobject]@{ Key = 'eth'; Kind = 'Ethernet' },
        [pscustomobject]@{ Key = 'teth'; Kind = 'Tether' }
    )
    return Get-DesiredMetricPlan -Mode $Mode -ActiveKey $Active -Adapters $adapters -Config $Config
}
function Start-InBackup {
    param([hashtable]$Config, [datetime]$T0)
    $state = New-MonitorState
    $wifi = New-WifiMock -Stays $false -Good $false -Signal 0
    $backups = @((New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'), (New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'))
    $d = Step-MonitorState -State $state -Wifi $wifi -Backups $backups -Config $Config -NowUtc $T0
    if ($state.Mode -ne 'Backup') { throw 'test setup did not enter Backup mode' }
    return $state
}

try {
    Test-Case 'default config and config.json are valid and consistent' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        Assert-Equal $cfg.WifiWeakSignalPercent 50 'weak threshold'
        Assert-Equal $cfg.WifiGoodSignalPercent 65 'good threshold'
        Assert-Equal @($cfg.Targets).Count 3 'target count'
        Assert-Equal $cfg.ProbeMinSuccess 2 'probe min success'
        $json = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $cfg2 = ConvertTo-ValidatedConfig -InputConfig $json
        Assert-Equal $cfg2.FailureThreshold 3 'failure threshold from config.json'
        Assert-Equal $cfg2.WifiPreferredMetric 5 'wifi preferred metric'
        Assert-Equal $cfg2.WifiDegradedMetric 100 'wifi degraded metric'
        Assert-Equal $cfg2.BackupPreferredMetric 20 'backup preferred metric'
        Assert-Equal $cfg2.BackupStandbyMetric 80 'backup standby metric'
        Assert-Equal (@($cfg2.BackupPriority) -join ',') 'Ethernet,Tether' 'backup priority'
    }

    Test-Case 'invalid config is rejected' {
        $base = Get-DefaultConfig
        $a = $base.Clone(); $a.WifiWeakSignalPercent = 70; $a.WifiGoodSignalPercent = 65
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $a } 'weak >= good'
        $b = $base.Clone(); $b.ProbeMinSuccess = 4
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $b } 'min success exceeds target count'
        $c = $base.Clone(); $c.Targets = @(@{ Address = 'not-an-ip'; Port = 443 })
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $c } 'bad IP'
        $d = $base.Clone(); $d.WifiPreferredMetric = 90
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $d } 'wifi preferred not below backup standby'
        $e = $base.Clone(); $e.BackupPriority = @('WiFi')
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $e } 'bad backup priority'
        $f = $base.Clone(); $f.VirtualPattern = '[unclosed'
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig $f } 'bad virtual regex'
        Assert-Throws { ConvertTo-ValidatedConfig -InputConfig ([pscustomobject]@{ Nope = 1 }) } 'unknown key'
    }

    Test-Case 'loopback system proxy detection is conservative and protocol-aware' {
        $off = ConvertFrom-WinInetProxySettings -ProxyEnable 0 -ProxyServer '127.0.0.1:7897'
        Assert-Equal $off.Active $false 'disabled proxy is not active'
        Assert-Equal @($off.Endpoints).Count 0 'disabled proxy has no endpoints'
        $plain = ConvertFrom-WinInetProxySettings -ProxyEnable 1 -ProxyServer '127.0.0.1:7897'
        Assert-Equal $plain.Active $true 'enabled IPv4 loopback proxy holds failover'
        Assert-Equal @($plain.Endpoints)[0] '127.0.0.1:7897' 'IPv4 endpoint preserved'
        $perProtocol = ConvertFrom-WinInetProxySettings -ProxyEnable '1' -ProxyServer 'ftp=proxy.example:21;http=127.0.0.1:7897;https=localhost:7897;socks=[::1]:7898'
        Assert-Equal $perProtocol.Active $true 'per-protocol settings with loopback endpoints hold failover'
        Assert-Equal @($perProtocol.Endpoints).Count 3 'only loopback endpoints are listed'
        Assert-Equal @($perProtocol.Endpoints)[2] '[::1]:7898' 'IPv6 loopback endpoint preserved'
        $octet = ConvertFrom-WinInetProxySettings -ProxyEnable 1 -ProxyServer 'http=http://127.12.34.56:8080'
        Assert-Equal $octet.Active $true '127/8 address and scheme are accepted'
        $remote = ConvertFrom-WinInetProxySettings -ProxyEnable 1 -ProxyServer 'http=10.0.0.2:7897;https=proxy.example:7897'
        Assert-Equal $remote.Active $false 'remote proxy does not pause failover'
        Assert-Equal @($remote.Endpoints).Count 0 'remote proxy is not listed as local'
        $blank = ConvertFrom-WinInetProxySettings -ProxyEnable 1 -ProxyServer ' '
        Assert-Equal $blank.Active $false 'enabled proxy with no server is not active'
        $invalid = ConvertFrom-WinInetProxySettings -ProxyEnable 'yes' -ProxyServer '127.0.0.1:7897'
        Assert-Equal $invalid.Active $false 'non-numeric enable flag is treated as disabled'
    }

    Test-Case 'adapter classification is by hardware/description, not alias' {
        $cfg = Get-DefaultConfig
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Intel(R) Wi-Fi 6E AX210 160MHz' 71 9 $true) -Config $cfg) 'WiFi' 'Intel Wi-Fi'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Intel(R) Wi-Fi 6E AX210 160MHz' 71 9 $true) -Config $cfg) 'WiFi' 'Wi-Fi alias irrelevant'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Remote NDIS Compatible Device' 6 14 $true) -Config $cfg) 'Tether' 'Android RNDIS'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Remote NDIS based Internet Sharing Device' 6 14 $true) -Config $cfg) 'Tether' 'Android Internet Sharing'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Apple Mobile Device Ethernet' 6 14 $true) -Config $cfg) 'Tether' 'iPhone tether'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Realtek Gaming 2.5GbE Family Controller' 6 14 $true) -Config $cfg) 'Ethernet' 'physical Ethernet'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Hyper-V Virtual Ethernet Adapter' 6 14 $true) -Config $cfg) $null 'Hyper-V excluded'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Microsoft Wi-Fi Direct Virtual Adapter' 71 9 $false) -Config $cfg) $null 'Wi-Fi Direct excluded'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'VeryKuai TAP Adapter' 6 14 $false) -Config $cfg) $null 'TAP excluded'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Bluetooth Network Connection' 6 14 $false) -Config $cfg) $null 'Bluetooth excluded'
        Assert-Equal (Get-AdapterKind -Adapter (New-AdapterMock 'Unknown virtual port' 71 9 $false) -Config $cfg) $null 'non-hardware excluded'
    }

    Test-Case 'netsh wlan output parses in English and Chinese layouts' {
        $en = @(
            '',
            'There is 1 interface on the system:',
            '',
            '    Name                   : Wi-Fi',
            '    Description            : Intel(R) Wi-Fi 6E AX210 160MHz',
            '    GUID                   : d65cb7e5-593a-4190-b08f-9734e2332391',
            '    State                  : connected',
            '    Signal                 : 82%',
            '    Receive rate (Mbps)    : 1201'
        )
        $m = ConvertFrom-WlanInterfacesOutput -Lines $en
        Assert-Equal $m['d65cb7e5-593a-4190-b08f-9734e2332391'] 82 'English signal'
        $zh = @(
            '系统上有 1 个接口',
            '',
            '    名称                   : WLAN',
            '    描述                   : Intel(R) Wi-Fi 6E AX210 160MHz',
            '    GUID                   :  {D65CB7E5-593A-4190-B08F-9734E2332391}  ',
            '    状态                   : 已连接',
            '    信号                   : 47%',
            '    接收速率(Mbps)         : 866'
        )
        $m2 = ConvertFrom-WlanInterfacesOutput -Lines $zh
        Assert-Equal $m2['d65cb7e5-593a-4190-b08f-9734e2332391'] 47 'Chinese signal'
        $disc = @('    Name : Wi-Fi', '    Description : Intel(R) Wi-Fi 6E AX210 160MHz', '    GUID : d65cb7e5-593a-4190-b08f-9734e2332391', '    State : disconnected')
        $m3 = ConvertFrom-WlanInterfacesOutput -Lines $disc
        Assert-Equal $m3.Count 0 'disconnected has no RSSI entry'
    }

    Test-Case 'Wi-Fi snapshot selects best adapter and applies hysteresis thresholds' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $empty = Get-WifiSnapshot -Observation @{ Wifi = @() } -Config $cfg
        Assert-Equal $empty.Present $false 'no Wi-Fi present'
        $down = [pscustomobject]@{ Key = 'w0'; Name = 'WLAN down'; Status = 'Disconnected'; Ipv4 = $null; Signal = $null; Healthy = $false }
        $connected = [pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 70; Healthy = $true }
        $s = Get-WifiSnapshot -Observation @{ Wifi = @($down, $connected) } -Config $cfg
        Assert-Equal $s.Key 'w1' 'connected adapter chosen over disconnected'
        Assert-Equal $s.Stays $true '70% stays'
        Assert-Equal $s.Good $true '70% good'
        $s2 = Get-WifiSnapshot -Observation @{ Wifi = @([pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 60; Healthy = $true }) } -Config $cfg
        Assert-Equal $s2.Stays $true '60% stays (hysteresis band)'
        Assert-Equal $s2.Good $false '60% is not enough to recover'
        $s3 = Get-WifiSnapshot -Observation @{ Wifi = @([pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 49; Healthy = $true }) } -Config $cfg
        Assert-Equal $s3.Stays $false '49% counts as weak'
        $s4 = Get-WifiSnapshot -Observation @{ Wifi = @([pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 80; Healthy = $false }) } -Config $cfg
        Assert-Equal $s4.Stays $false 'high signal but failed probes is unusable'
        Assert-Equal $s4.Good $false 'high signal but failed probes is not good'
        $s5 = Get-WifiSnapshot -Observation @{ Wifi = @([pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 50; Healthy = $true }) } -Config $cfg
        Assert-Equal $s5.Stays $true '50% is not below weak threshold'
        $s6 = Get-WifiSnapshot -Observation @{ Wifi = @([pscustomobject]@{ Key = 'w1'; Name = 'WLAN'; Status = 'Up'; Ipv4 = '192.168.1.5'; Signal = 65; Healthy = $true }) } -Config $cfg
        Assert-Equal $s6.Good $true '65% is good'
    }

    Test-Case 'startup picks healthy Wi-Fi first, otherwise preferred healthy backup' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $eth = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $teth = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $state = New-MonitorState
        $d = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 80) -Backups @($teth, $eth) -Config $cfg -NowUtc $t0
        Assert-Equal $state.Mode 'Wifi' 'Wi-Fi selected at startup'
        Assert-Equal $d.Switched $true 'startup switch recorded'
        $plan = Get-WifiPlan -Mode $state.Mode -Active ([string]$state.ActiveKey) -Config $cfg
        Assert-Equal $plan['wifi'] 5 'Wi-Fi preferred metric'
        Assert-Equal $plan['eth'] 80 'Ethernet standby metric in Wi-Fi mode'
        Assert-Equal $plan['teth'] 80 'Tether standby metric in Wi-Fi mode'

        $state2 = New-MonitorState
        $d2 = Step-MonitorState -State $state2 -Wifi (New-WifiMock $false $false 0) -Backups @($teth, $eth) -Config $cfg -NowUtc $t0
        Assert-Equal $state2.Mode 'Backup' 'Backup mode when Wi-Fi is down'
        Assert-Equal $state2.ActiveKey 'eth' 'Ethernet beats Tether by priority even if listed later'
        $plan2 = Get-WifiPlan -Mode $state2.Mode -Active ([string]$state2.ActiveKey) -Config $cfg
        Assert-Equal $plan2['eth'] 20 'active backup preferred metric'
        Assert-Equal $plan2['teth'] 80 'other backup standby metric'
        Assert-Equal $plan2['wifi'] 100 'Wi-Fi degraded metric in Backup mode'

        $state3 = New-MonitorState
        $d3 = Step-MonitorState -State $state3 -Wifi (New-WifiMock $false $false 0) -Backups @((New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3')) -Config $cfg -NowUtc $t0
        Assert-Equal $state3.ActiveKey 'teth' 'Tether chosen when it is the only healthy backup'
        $state4 = New-MonitorState
        $d4 = Step-MonitorState -State $state4 -Wifi (New-WifiMock $false $false 0) -Backups @((New-BackupMock 'eth' 'Ethernet' $false 11 'Ethernet')) -Config $cfg -NowUtc $t0
        Assert-Equal $state4.Mode 'Auto' 'stay Auto when nothing is healthy'
        return
    }

    Test-Case 'Wi-Fi failover needs consecutive failures and hysteresis is sticky' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $eth = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $teth = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $state = New-MonitorState
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 80) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0
        Assert-Equal $state.Mode 'Wifi' 'start in Wifi'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $false 60) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(3)
        Assert-Equal $state.Mode 'Wifi' 'still Wifi in hysteresis band'
        Assert-Equal $state.WifiFailStreak 0 'hysteresis band resets failure streak'
        $d1 = Step-MonitorState -State $state -Wifi (New-WifiMock $false $false 40) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(6)
        Assert-Equal $state.Mode 'Wifi' 'first weak reading holds'
        Assert-Equal $state.WifiFailStreak 1 'first weak reading counted'
        Assert-Equal $d1.Switched $false 'no switch on first weak reading'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $false 62) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(9)
        Assert-Equal $state.WifiFailStreak 0 'one good-enough reading resets failure streak'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $false $false 40) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(12)
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $false $false 40) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(15)
        Assert-Equal $state.Mode 'Wifi' 'two failures still hold'
        $d = Step-MonitorState -State $state -Wifi (New-WifiMock $false $false 40) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(18)
        Assert-Equal $state.Mode 'Backup' 'third consecutive failure switches'
        Assert-Equal $state.ActiveKey 'eth' 'failover to healthy backup'
        Assert-Equal $d.Switched $true 'switch flagged'
        Assert-True (-not [string]::IsNullOrWhiteSpace($d.Reason)) 'switch has a reason'
        Assert-Equal $state.DwellStartUtc $t0.AddSeconds(18) 'backup dwell timer starts on switch'
        return
    }

    Test-Case 'Wi-Fi stays preferred when there is no healthy backup' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $state = New-MonitorState
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 80) -Backups @() -Config $cfg -NowUtc $t0
        $unhealthy = @((New-BackupMock 'eth' 'Ethernet' $false 11 'Ethernet'), (New-BackupMock 'teth' 'Tether' $false 21 'Ethernet 3'))
        for ($i = 1; $i -le 6; $i++) {
            $d = Step-MonitorState -State $state -Wifi (New-WifiMock $false $false 20) -Backups $unhealthy -Config $cfg -NowUtc $t0.AddSeconds(3 * $i)
            Assert-Equal $state.Mode 'Wifi' 'remain Wifi without a healthy backup'
            Assert-Equal $d.Switched $false 'no switch without healthy backup'
        }
        Assert-Equal $state.WifiFailStreak 3 'failure streak capped at threshold'
        $plan = Get-WifiPlan -Mode $state.Mode -Active ([string]$state.ActiveKey) -Config $cfg
        Assert-Equal $plan['wifi'] 5 'Wi-Fi remains preferred in plan'
        return
    }

    Test-Case 'backup recovers to Wi-Fi only after signal, consecutive good checks and dwell' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $state = Start-InBackup -Config $cfg -T0 $t0
        $eth = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $teth = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $d = Step-MonitorState -State $state -Wifi (New-WifiMock $true $false 60) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(4)
        Assert-Equal $state.Mode 'Backup' '60% signal does not recover'
        Assert-Equal $state.WifiGoodStreak 0 '60% good streak remains zero'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(7)
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(10)
        Assert-Equal $state.Mode 'Backup' 'two good checks not enough'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(13)
        Assert-Equal $state.Mode 'Backup' 'dwell shorter than 15s blocks recovery'
        Assert-Equal $state.WifiGoodStreak 3 'three consecutive good checks reached'
        $d2 = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(16)
        Assert-Equal $state.Mode 'Wifi' 'recovers after good checks and dwell'
        Assert-Equal $d2.Switched $true 'recovery flagged'
        Assert-Equal $state.WifiGoodStreak 0 'streak reset after recovery'
        return
    }

    Test-Case 'interrupted Wi-Fi recovery resets the good streak' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $state = Start-InBackup -Config $cfg -T0 $t0
        $eth = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $teth = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(3)
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(6)
        Assert-Equal $state.WifiGoodStreak 2 'two good checks'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $false 60) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(9)
        Assert-Equal $state.WifiGoodStreak 0 'hysteresis-band reading resets good streak'
        Assert-Equal $state.Mode 'Backup' 'stays Backup after interrupted recovery'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(12)
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(15)
        Assert-Equal $state.Mode 'Backup' 'still Backup after only two fresh good checks'
        $null = Step-MonitorState -State $state -Wifi (New-WifiMock $true $true 70) -Backups @($eth, $teth) -Config $cfg -NowUtc $t0.AddSeconds(18)
        Assert-Equal $state.Mode 'Wifi' 'recovers after a fresh streak of three'
        return
    }

    Test-Case 'active backup failure switches to alternate healthy backup, then to Wi-Fi if none' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $state = Start-InBackup -Config $cfg -T0 $t0
        $ethUp = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $ethDown = New-BackupMock 'eth' 'Ethernet' $false 11 'Ethernet'
        $tethUp = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $tethDown = New-BackupMock 'teth' 'Tether' $false 21 'Ethernet 3'
        $wifiWeak = New-WifiMock $false $false 30
        for ($i = 1; $i -le 2; $i++) {
            $d = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(3 * $i)
            Assert-Equal $state.ActiveKey 'eth' 'active backup held until threshold'
            Assert-Equal $d.Switched $false 'no premature backup switch'
        }
        Assert-Equal $state.BackupFailStreak 2 'two backup failures counted'
        $d3 = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(9)
        Assert-Equal $state.Mode 'Backup' 'still Backup mode with alternate available'
        Assert-Equal $state.ActiveKey 'teth' 'switched to healthy Tether'
        Assert-Equal $d3.Switched $true 'backup switch flagged'
        Assert-Equal $state.BackupFailStreak 0 'backup failure streak reset after switch'
        $plan = Get-WifiPlan -Mode $state.Mode -Active ([string]$state.ActiveKey) -Config $cfg
        Assert-Equal $plan['teth'] 20 'new active Tether preferred'
        Assert-Equal $plan['eth'] 80 'failed Ethernet now standby'

        for ($i = 1; $i -le 2; $i++) {
            $null = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethDown) -Config $cfg -NowUtc $t0.AddSeconds(10 + $i)
            Assert-Equal $state.ActiveKey 'teth' 'still holding Tether before threshold'
        }
        $d4 = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethDown) -Config $cfg -NowUtc $t0.AddSeconds(14)
        Assert-Equal $state.Mode 'Wifi' 'falls back to Wi-Fi when all backups fail'
        Assert-Equal $d4.Switched $true 'fallback to Wi-Fi flagged'
        Assert-True (-not [string]::IsNullOrWhiteSpace($d4.Reason)) 'fallback has a reason'
        Assert-Equal $state.WifiFailStreak 0 'fail streak reset after failing back'
        return
    }

    Test-Case 'backup failure streak resets when active backup recovers' {
        $cfg = ConvertTo-ValidatedConfig -InputConfig (Get-DefaultConfig)
        $t0 = [datetime]::UtcNow
        $state = Start-InBackup -Config $cfg -T0 $t0
        $ethDown = New-BackupMock 'eth' 'Ethernet' $false 11 'Ethernet'
        $ethUp = New-BackupMock 'eth' 'Ethernet' $true 11 'Ethernet'
        $tethUp = New-BackupMock 'teth' 'Tether' $true 21 'Ethernet 3'
        $wifiWeak = New-WifiMock $false $false 30
        $null = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(3)
        $null = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(6)
        Assert-Equal $state.BackupFailStreak 2 'two failures recorded'
        $null = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethUp, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(9)
        Assert-Equal $state.BackupFailStreak 0 'healthy reading resets failure streak'
        $null = Step-MonitorState -State $state -Wifi $wifiWeak -Backups @($ethDown, $tethUp) -Config $cfg -NowUtc $t0.AddSeconds(12)
        Assert-Equal $state.ActiveKey 'eth' 'single fresh failure does not switch'
        return
    }
} catch {
    Write-Host ("Test harness error: " + $_.Exception.Message)
    exit 2
}

if ($script:Failed -gt 0) {
    Write-Host ("FAILED: {0} of {1} tests, {2} checks" -f $script:Failed, $script:Tests, $script:Checks)
    exit 1
}
Write-Host ("PASS: {0} tests, {1} assertions" -f $script:Tests, $script:Checks)
exit 0
