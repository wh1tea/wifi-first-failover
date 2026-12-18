# WifiFirstFailover

A **Wi-Fi-first automatic failover** tool for Windows, built with pure Windows PowerShell 5.1 and Task Scheduler: no third-party dependencies, no hard-coded adapter aliases, and no telemetry.

When Wi-Fi is healthy, it becomes the preferred route. If Wi-Fi becomes weak, disconnects, or fails real connectivity probes repeatedly, new traffic automatically moves to a healthy **physical Ethernet** or **phone USB tethering** adapter. Once Wi-Fi is stable again, the tool switches back. The goal is reliable, explainable, recoverable behavior, not millisecond-perfect seamless switching.

> Changing interface metrics only affects connections created afterward. Existing TCP connections may stay on the old adapter, and this tool does not bond links. Calls, games, or downloads that cannot tolerate interruption may still notice a switch.

## Features

- **Wi-Fi first, with two backup tiers**: physical Ethernet is preferred over phone USB tethering by default, and the order is configurable.
- **Signal quality plus real probes**: reads the Wi-Fi signal percentage reported by `netsh`, and tests TCP reachability from each adapter's own IPv4 address. A source-bound probe does not depend on the current default route. Strong signal alone is not enough if connectivity probes fail.
- **Hysteresis and debounce**: leaving Wi-Fi requires three consecutive unhealthy checks (signal below 50%, or probe failure). Returning requires three consecutive healthy checks, signal at or above 65%, and at least 15 seconds spent in backup mode. The 50%-64% range is a hysteresis band: Wi-Fi may stay active there, but it is not good enough to switch back to.
- **Sticky backup**: the active backup is not replaced casually. Another healthy backup is selected only after the active one fails three consecutive checks. If no healthy backup exists, the tool prefers to stay on, or return to, Wi-Fi as the last chance for connectivity.
- **Hardware and description based discovery**: works without fixed adapter aliases. If a phone is reconnected and `Ethernet 3` becomes another name, matching still works through descriptions such as RNDIS, Remote NDIS, Apple Mobile Device, and Android.
- **Careful changes and restoration**: only `ActiveStore` metrics are changed, after saving each adapter's original `AutomaticMetric` and `InterfaceMetric` values. Normal uninstall, manual restore, or the guard task after an abnormal worker exit restores those values.
- **Local proxy protection**: while the current user's Windows system proxy is enabled and points to a loopback endpoint (for example Clash on `127.0.0.1:7897`), the worker restores and preserves the original Windows metrics instead of promoting Wi-Fi. This keeps proxy egress on the baseline route and pauses automatic failover until the system proxy setting is disabled.
- **Optional logon auto-start**: installation starts the tasks immediately, but logon auto-start is off by default. Enable it with `Set-AutoStart.ps1` or `Install.ps1 -AutoStart`.
- **Verified uninstall**: before removing installed files, uninstall checks that scheduled tasks point to this tool and that the installed script's SHA256 still matches. If restoring metrics fails, the snapshot and disabled tasks are kept for a later retry.
- **Config hot reload**: after editing `config.json` in the install directory, the worker validates and loads it on a later cycle. An invalid edit is logged while the previous valid configuration stays active.

## Files

| File | Purpose |
| --- | --- |
| `WifiFirstFailover.ps1` | Main program: `Worker`, `Guard`, `Restore`, `Check`, and `Status` modes |
| `config.json` | Thresholds, probe targets, metrics, and adapter-name patterns |
| `Install.ps1` | Elevated install to `Program Files\WifiFirstFailover`, registers and starts both scheduled tasks |
| `Set-AutoStart.ps1` | Inspect, enable, or disable logon auto-start; toggles the logon trigger without starting or stopping running tasks |
| `Uninstall.ps1` | Stops guard and worker, restores original metrics, unregisters tasks, and cleans up installed files |
| `Test.ps1` | Offline logic tests; does not change metrics or scheduled tasks |
| `LICENSE`, `THIRD-PARTY-NOTICES.md` | MIT license and upstream acknowledgements |

## Requirements

- Windows 10 or 11. Developed and validated on Windows 11 Pro. Built-in Windows PowerShell 5.1 is sufficient; PowerShell 7 can run the scripts too.
- Administrator rights are required to install, uninstall, and enable or disable logon auto-start. Read-only checks and dry runs do not require elevation.
- The tool does not change adapter aliases, drivers, or registry settings. It changes interface metrics through `Set-NetIPInterface -PolicyStore ActiveStore`.
- Default probes open TCP connections to `223.5.5.5:443`, `223.6.6.6:443`, and `119.29.29.29:53`, without sending application data. Two of three successes count as healthy. If those destinations are blocked or you use a proxy environment, replace `Targets` in `config.json` with reachable addresses and ports.

## Quick start

Open PowerShell in the repository directory:

```powershell
# Offline logic tests: 13 test cases, 126 assertions; no system changes
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test.ps1

# Read-only check: adapters, signal, and probe results; changes no metrics
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WifiFirstFailover.ps1 -Mode Check

# Dry run: real probes, two cycles, logs decisions but changes no metrics
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WifiFirstFailover.ps1 -Mode Worker -DryRun -Cycles 2

# Install (administrator). Tasks start immediately, but logon auto-start is off by default
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1

# Install and enable logon auto-start in one step
.\Install.ps1 -AutoStart

# Toggle logon auto-start later (administrator; Status needs no elevation)
.\Set-AutoStart.ps1 Status
.\Set-AutoStart.ps1 Enable
.\Set-AutoStart.ps1 Disable

# Inspect the running installation (reads status.json from the install directory)
& "$env:ProgramFiles\WifiFirstFailover\WifiFirstFailover.ps1" -Mode Status

# Restore original metrics once and clear the snapshot (administrator)
& "$env:ProgramFiles\WifiFirstFailover\WifiFirstFailover.ps1" -Mode Restore

# Uninstall (administrator, run from the repository). Stops tasks and restores original metrics
.\Uninstall.ps1
```

Installed layout:

```text
C:\Program Files\WifiFirstFailover\
  WifiFirstFailover.ps1
  config.json
  Set-AutoStart.ps1
  README.md
  LICENSE
  THIRD-PARTY-NOTICES.md
  failover.log            Runtime log, rotated as one old/default-size pair
  status.json             Status written by the worker's latest cycle
  metrics-snapshot.json   Original metrics saved before changes; absent when no changes are applied
```

Running `WifiFirstFailover.ps1 -Mode Status` from the repository reads runtime files in the repository root. To inspect the installed instance, use the installed path shown above or pass `-StateDirectory "$env:ProgramFiles\WifiFirstFailover"`.

Scheduled tasks run as the current user with highest privileges, an interactive logon, hidden windows, and Windows PowerShell 5.1:

- `WifiFirstFailover - Worker` runs the monitoring loop.
- `WifiFirstFailover - Guard` checks every 3 seconds. It restores original metrics and removes the snapshot only when the worker mutex is unowned and a metric snapshot still exists. While the worker is alive, the guard does not interfere.

Both tasks start immediately after installation. Logon auto-start is independent of whether they are currently running; even with auto-start disabled, they can be started manually with `Start-ScheduledTask`.

## Decision logic

Adapter classification, in priority order:

1. **WiFi**: `HardwareInterface` is true, `InterfaceType` is `71` or `NdisPhysicalMedium` is `9`, and the driver description does not match `VirtualPattern`.
2. **Tether**: the driver description matches `TetherPattern` (by default Remote NDIS, RNDIS, Apple Mobile Device, iPhone, iPad, Android, CDC NCM, or Tether). WiFi is checked before Tether, so a description match does not misclassify real Wi-Fi.
3. **Ethernet**: a physical wired adapter with `HardwareInterface = true`, `InterfaceType = 6`, and `NdisPhysicalMedium = 14`, whose description does not match `VirtualPattern`.
4. Everything else is ignored, including Hyper-V/vEthernet, VirtualBox, VMware, Wintun, WireGuard, Tailscale, ZeroTier, TAP/TUN, Bluetooth PAN, WSL, VPNs, Wi-Fi Direct virtual adapters, and WAN Miniports.

Classification depends only on hardware properties and driver description text, not on what you rename an adapter. If you have an unlisted virtual adapter or tethering driver, adjust `VirtualPattern` or `TetherPattern`. Both are case-insensitive regular expressions.

Wi-Fi health uses the best-state Wi-Fi candidate, typically the only physical Wi-Fi adapter:

- It must be `Up` and have a preferred IPv4 address other than `169.254.*`.
- Its source-bound TCP probes must pass.
- A signal at or above `WifiWeakSignalPercent` (default 50) is good enough to stay on Wi-Fi. A signal at or above `WifiGoodSignalPercent` (default 65) is required to switch back to Wi-Fi.
- If `netsh` temporarily reports no signal percentage but the adapter is `Up`, has IPv4 connectivity, and probes pass, the tool does not force Wi-Fi off solely for the missing reading. It will not switch back from Backup based on an unknown signal.
- Strong signal with failed connectivity probes is still unhealthy.

Modes and interface metrics, applied to both IPv4 and IPv6:

| Mode | Wi-Fi | Active backup | Other backups | Meaning |
| --- | --- | --- | --- | --- |
| `Wifi` | 5 | 80 | 80 | Wi-Fi preferred; backups on standby |
| `Backup` | 100 | 20 | 80 | One backup is preferred |
| `Auto` | unchanged | unchanged | unchanged | Initial startup decision; restores original values if a snapshot exists |

A physical Ethernet adapter that is unplugged often has a lower automatic metric than Wi-Fi. Setting it to 80 in `Wifi` mode prevents it from taking the default route as soon as a cable is plugged in while its probes are still unhealthy. Setting Wi-Fi to 100 in `Backup` mode hands new traffic to the active backup.

State machine:

1. **Auto (initial state)**: if Wi-Fi is healthy, enter `Wifi` immediately. Otherwise, if a healthy backup exists, enter `Backup` immediately using `BackupPriority` (Ethernet before Tether by default). If neither is healthy, stay in Auto and retry next cycle.
2. **Wifi to Backup**: after `FailureThreshold` consecutive unhealthy Wi-Fi checks (default 3), choose the highest-priority healthy backup and enter Backup. One healthy Wi-Fi check resets the failure streak. If no healthy backup exists, stay in Wifi even after the threshold and keep retrying every cycle.
3. **Backup-to-backup changes**: the active backup stays selected by default. Only `FailureThreshold` consecutive unhealthy checks of that backup move to another healthy backup, resetting the dwell timer and streaks. A healthy check resets the active backup's failure streak. If no other healthy backup exists, including when the active backup disappears entirely, return to Wifi mode even if Wi-Fi is weak: it is the last available path.
4. **Backup to Wifi**: Wi-Fi must be healthy with signal at or above `WifiGoodSignalPercent`, pass `RecoveryThreshold` consecutive checks (default 3), and the current Backup mode must have lasted at least `MinBackupDwellSeconds` (default 15 seconds, to avoid flapping near a weak-signal boundary). A check in the hysteresis band or any unhealthy check resets the recovery streak.

A cycle takes about 3 seconds of polling plus real probe time. Switching is therefore not instant: leaving Wi-Fi typically takes at least roughly 6-10 seconds of consecutive failed cycles, and recovery also requires the 15-second dwell. Shorter intervals react faster but flap more easily near the margin. Do not make thresholds too aggressive if stability matters more than speed.

## Local system proxy protection

Proxy clients often open their upstream connections through the Windows default route. The probe targets are plain TCP endpoints reached from each adapter's own address; passing them proves local IP reachability, not that a proxy tunnel or its upstream service works on that adapter. Changing the default route underneath a working proxy can therefore break applications even while probes succeed.

To avoid that:

- On each cycle the worker reads `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` values `ProxyEnable` and `ProxyServer` for the current user. When the system proxy is enabled and any configured endpoint is loopback (`127.0.0.0/8`, `::1`, or `localhost`), it enters a proxy hold.
- In a hold the worker restores original metrics if a snapshot exists, removes the snapshot, changes no metrics, and keeps the scheduler's original Windows routing. It does not choose an adapter, bond links, or alter proxy settings. `status.json` shows `Mode: Auto`, `SystemProxy.Active: true`, the local endpoints, and a `LastChangeReason` explaining the hold.
- Entering and leaving the hold is logged once per transition. Laptop sleep/wake or task termination still leaves either the original metrics or an empty snapshot. The Guard fallback is unchanged.
- Disabling the system proxy setting lets the next cycle resume the normal Auto startup decision. Re-enabling it restores the baseline again on the next cycle. Expect up to one polling interval plus probe time for either transition.

This protection is intentionally conservative: while a local system proxy is enabled, Wi-Fi-first failover is paused and the proxy takes priority. It applies to the per-user WinINET system proxy; a remote-only proxy, a PAC-only configuration, per-application proxy settings, environment variables, or a TUN-mode client without a loopback system proxy do not trigger a hold. In those environments validate the tool with a dry run and real applications first.

## Configuration: `config.json`

| Key | Default | Description |
| --- | --- | --- |
| `CheckIntervalSeconds` | 3 | Wait after each cycle, 1-60 seconds |
| `WifiWeakSignalPercent` | 50 | Below this Wi-Fi signal percentage, signal is weak, 1-99 |
| `WifiGoodSignalPercent` | 65 | Must be greater than the weak threshold and at most 100; required to recover from Backup |
| `FailureThreshold` | 3 | Consecutive failed cycles before leaving Wi-Fi or an unhealthy active backup, 1-20 |
| `RecoveryThreshold` | 3 | Consecutive healthy cycles required to switch back to Wi-Fi, 1-20 |
| `MinBackupDwellSeconds` | 15 | Minimum time in Backup before switching back to Wi-Fi, 0-600 |
| `WifiPreferredMetric` | 5 | Wi-Fi metric in Wifi mode; must be lower than `BackupStandbyMetric` |
| `WifiDegradedMetric` | 100 | Wi-Fi metric in Backup mode; must be higher than `BackupPreferredMetric` |
| `BackupPreferredMetric` | 20 | Active backup metric in Backup mode; must be lower than `BackupStandbyMetric` |
| `BackupStandbyMetric` | 80 | Metric for backups on standby |
| `ProbeTimeoutMs` | 1200 | Per-target TCP connect timeout in milliseconds, 200-10000 |
| `ProbeMinSuccess` | 2 | Number of probe targets that must succeed, from 1 through the target count |
| `Targets` | `223.5.5.5:443`, `223.6.6.6:443`, `119.29.29.29:53` | IPv4 TCP probe targets, 1-16. Three or more distinct targets are recommended, with `ProbeMinSuccess` no greater than the ceiling of half the target count |
| `BackupPriority` | `["Ethernet","Tether"]` | Priority order for healthy backups; only `Ethernet` and `Tether` are allowed |
| `TetherPattern` | see file | Case-insensitive regex for phone USB tethering; tested after `VirtualPattern` |
| `VirtualPattern` | see file | Regex excluding virtual, Bluetooth, VPN, and similar adapters |
| `FlushDnsOnSwitch` | true | Flush the DNS client cache once after an actual mode change |
| `LogMaxKB` | 1024 | Rotate the log to `failover.log.old` above this size, 64-102400 |

Configuration is validated at startup and on every reload cycle. Unknown keys, out-of-range numbers, invalid IP addresses or ports, and malformed regexes are rejected. After installation, edit `config.json` in the install directory with administrator rights; the worker hot-reloads it on a later cycle.

## Probe details

- For each managed adapter that is `Up`, take its preferred IPv4 address, create a .NET socket, and `Bind` it to that source address and port 0. Start `BeginConnect` to the target IP and port, wait on the returned async handle with `WaitOne(ProbeTimeoutMs)`, then call `EndConnect`. Close the socket immediately after a successful connection. No TLS handshake, HTTP request, or application payload is sent. This API works in both Windows PowerShell 5.1 and PowerShell 7; newer `ConnectAsync` overloads are not available in 5.1.
- Targets are tried in order with short-circuiting. Once successes reach `ProbeMinSuccess`, remaining targets are skipped. If even all remaining targets succeeding could not reach the minimum, probing stops early. This avoids unnecessary external connections.
- Wi-Fi, wired Ethernet, and phone tethering are probed from their own IPv4 source addresses, so a backup can be tested for real reachability even while the current default route points at Wi-Fi.
- A passing probe means TCP reachability from that adapter to a target; it does not prove every service or the whole internet is working. That is sufficient for ordinary web and download failover and is more reliable than inspecting gateway or link state alone.

## Safety and recovery design

- **ActiveStore only**: `Set-NetIPInterface -PolicyStore ActiveStore` does not modify persistent settings in the registry. Before changing anything, the tool saves IPv4 and IPv6 `AutomaticMetric` and `InterfaceMetric` for each managed adapter in `metrics-snapshot.json`, written through a temporary file and atomic replacement.
- **Guard fallback**: the worker holds the named mutex `GlobalWifiFirstFailoverWorker`. The guard restores values only when it acquires the same mutex (proving the worker is absent) and a snapshot exists, preventing interference or races while the worker is healthy.
- **Exact restoration**: values originally saved with `AutomaticMetric=Enabled` are restored as enabled. Explicitly fixed original values are restored to their original `InterfaceMetric` while automatic metric remains disabled.
- **Uninstall order**: stop Guard, then Worker, disable logon triggers, and only then restore metrics. If restoration fails, tasks are not unregistered, the snapshot is kept, and uninstall returns a failure so it can be retried.
- **No gateway or DNS dependency for probes**: wired Ethernet and Wi-Fi do not need to share a gateway, and two backup tiers (physical Ethernet and phone tethering) are supported.
- **Local logs only**: the tool writes only local `failover.log` and `status.json`. They contain discovered adapter names, IPv4 addresses, signals, and decisions. There is no upload or telemetry code.
- **Failed hot reload keeps the last valid config**, so one typo does not crash the worker.
- **Proxy hold is fail-safe**: it uses the existing restore path and never writes a snapshot in Auto mode. If another application enabled the system proxy, the original Windows metric values and routing preferences stay in effect.

## Known limitations and troubleshooting

- Only the Wi-Fi candidate in the best state is primary. With multiple physical Wi-Fi adapters, the others also receive metric 5 in Wifi mode and 100 in Backup mode. Most systems have one.
- Only IPv4 targets are probed. Both IPv4 and IPv6 interface metrics are changed because both affect routing decisions. There is no IPv6 target probe.
- Phone USB tethering can change adapter aliases after replugging; this tool does not depend on those names. If a particular Android ROM or vendor USB driver uses a description outside the default `TetherPattern`, add a matching fragment to the regex. `-Mode Check` shows the Description column.
- TAP/TUN VPNs and accelerators, Hyper-V, Bluetooth, and similar adapters are ignored by default. If a particular USB adapter should be a backup, make sure it is physically reachable and not matched by an exclusion pattern.
- `-Mode Check` and the worker's probes open TCP connections to the configured public or internal targets. On an isolated intranet, replace `Targets` with stable internal services and adjust `ProbeMinSuccess`.
- Existing connections do not migrate when interface metrics change. Applications that reuse a connection established on the old adapter must reconnect before using the new preferred path. DNS cache flushing affects new resolutions only.
- This tool changes interface metrics only. It does not actively disconnect, disable, or reconnect Wi-Fi adapters. Ordinary signal degradation is handled without dropping the link. If Wi-Fi is manually disabled and then re-enabled, or disabled by another tool, Windows may not reassociate automatically; reconnect manually or let the system restore Wi-Fi. The worker switches back once signal and probes meet the configured thresholds again.
- If the log shows `Cycle error` or `Failed to set ... metric`, check `-Mode Status` and `failover.log` and confirm you are running as administrator. If a snapshot remains, run the installed script with `-Mode Restore` or stop the tasks and inspect the guard log before retrying. Do not manually delete `metrics-snapshot.json` while the worker is running.
- If proxied sites fail while Wi-Fi itself appears healthy, run `-Mode Status`. `SystemProxy: ACTIVE` means failover is deliberately paused on the original route; test the proxy client over that route first. Raw TCP probe success does not validate TLS handshakes, proxy authentication, or upstream nodes.

## Testing and validation

- `Test.ps1` uses offline AST extraction of pure functions and changes no adapters or tasks. It covers config validation, loopback proxy detection, adapter classification, English and Chinese `netsh` layouts, hysteresis, startup selection, failure and recovery streaks, staying on Wi-Fi without a backup, recovery after three consecutive healthy checks plus dwell, backup failure selection, and fallback. Result: 13 tests and 126 assertions pass on both Windows PowerShell 5.1 and PowerShell 7.
- A real-machine regression on Windows 11 Pro covered the proxy hold: with a loopback proxy on `127.0.0.1:7897` and raw probes passing from both adapters, the previous behavior promoted Wi-Fi and proxied HTTPS handshakes failed. With the updated worker installed, `-Mode Status` reported `SystemProxy: ACTIVE`, the Worker and Guard tasks ran with logon triggers enabled, original IPv4 and IPv6 metrics were preserved, no snapshot existed, and HTTP requests to Google and GitHub through the proxy returned 204 and 200.
- Real-machine integration testing on Windows 11 Pro covered live `Check`, dry runs, elevated installation, scheduled task execution, toggling logon auto-start, controlled failover, and uninstall with original metric restoration. With Wi-Fi initially disconnected, the tool moved from Auto to Backup on phone USB tethering, changed both IPv4 and IPv6 metrics, and later restored them.
- With real Wi-Fi connected, an isolated state directory and temporary thresholds were used to validate live signal handling without installing tasks in that run. Healthy Wi-Fi entered Wifi mode and set Wi-Fi to 5 and phone tethering to 80 for both IPv4 and IPv6; new routes selected Wi-Fi. Raising the temporary weak threshold above the measured 85% produced `weak signal 85%` and switched to phone tethering after the required checks. Lowering temporary thresholds let the worker hot-reload and return to Wi-Fi after three healthy checks and the 15-second dwell. Separately, disabling the Wi-Fi adapter from an elevated shell caused automatic failover to reachable phone tethering; after explicit `netsh wlan connect`, the worker detected recovery and switched back automatically.
- Those signal tests moved temporary thresholds around the observed signal to exercise the real signal-evaluation path. They did not generate physical weak signals or RF interference. The temporary thresholds existed only in an isolated directory; repository defaults were unchanged. The archive contains no local SSID, credentials, or other private configuration.
- Before production use, run `-Mode Check` and `-Mode Worker -DryRun -Cycles 3` on your machine, confirm the Targets are reachable and adapter classification is right, then install.

## License

MIT. See [LICENSE](LICENSE). The installation, scheduled task, and guard structure was adapted from and acknowledges [Ehco/windows-wifi-failover](https://github.com/Ehco/windows-wifi-failover) (MIT). See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for details.
