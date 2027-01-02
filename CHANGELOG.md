# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

<!--
Please ADD ALL Changes to the UNRELEASED SECTION and not a specific release
-->

## [Unreleased]
### Security
- VictoriaMetrics admin endpoints (delete, force merge, snapshot, reload) need a key - #127
- Firewall: the reverse proxies' Servers VLAN addresses are no longer allowed; only their DMZ ones are
- Firewall: the reverse proxies' DMZ VLAN addresses are allowed too, so each can move to the DMZ
- Host ingress and egress firewall (`firewall/configure`), in observation mode until enforce is set
- MCP servers need a bearer token (401 without it); mcp-victorialogs v1.10.0 does not enforce it yet
### Added
- Ingress: optional direct metrics writes on 8428 from MONITORING_METRICS_WRITERS_V4 hosts - #91
- NasDiskStatusAbnormal fires only on 4/5: hot spares and unused disks report 3 (not initialised)
- VictoriaLogs no longer drops journald uploads in bursts (more parallel inserts, longer wait)
- Grafana dashboard "OPNsense Network": WAN and per-VLAN traffic, latency, loss and pf states
- `telegraf-snmp` polls the MikroTik switches and Synology NAS over SNMPv3, with dashboard and alerts
- VictoriaMetrics lists the homeassistant and telegraf databases, for HA's InfluxDB integration
- Alertmanager also sends every alert to a second receiver, the Familiar agent webhook
- Firewall auto-sync timer on the monitoring host, and a daily workflow refreshing egress range files
- VictoriaLogs records each syslog sender's address as `remote_ip`, to tell same-named senders apart
- mcp-victorialogs (v1.10.0) MCP server on LAN port 8083, so AI assistants can search the central logs
- VictoriaLogs (v1.54.0) as the central log store: syslog on 514, HTTP API on 9428, Grafana datasource
- mcp-victoriametrics and mcp-grafana MCP servers on LAN ports 8081 and 8082 for AI assistants (#45)
- Restricted Funfair MCP server `mcp-victoriametrics-funfair` (port 8084, proxies only) via vmauth
- Telegraf collects SMART disk health and wear data (`inputs.smart`); installs `smartmontools`
- Telegraf SMART collection runs every 5 minutes; `install.sh` also installs `nvme-cli`
- Telegraf sudoers rule allows only the read-only `smartctl` queries it runs
- vmalert alerts `SmartDeviceUnhealthy` and `SmartDeviceWearHigh` for failing or worn disks
- vmalert `SmartDeviceNotReporting` warns when a disk stops sending SMART data
- vmalert `SmartDataUnavailable` warns when a disk's SMART data cannot be read
- vmalert `SmartHealthStale` warns when a listed disk returns no SMART health for 7 days
- CI: PR workflow validates vmalert alert rules with `vmalert -dryRun`
- Zyxel AP `init_user_aware` debug lines are dropped before VictoriaLogs stores them (syslog-drop)
- Zyxel AP metrics recorded from their syslog stats lines (vmalert-logs), with alerts and dashboard
- Telegraf internal input and vmalert warning when an input fails to gather (#68)
### Fixed
- Firewall sync and ./update share the update lock, so their git pulls never race - #141
- Telegraf client: drop container-engine overlay bind mounts and /run from disk metrics (#136)
- Telegraf SMART sudoers rule no longer keeps the classic-only Defaults line on sudo-rs hosts
- Telegraf hardening drop-in no longer sets NoNewPrivileges, which stopped SMART's sudo gaining root
- Telegraf `install.sh` now also validates and deploys telegraf.conf; `configure.sh` is removed
- ZyxelApRebooted no longer fires when a scheduled AP reboot resets the uptime twice - #93
- `./update` recreates vmauth-funfair, so a changed `vmauth/funfair.yml` applies after a pull
- The egress script takes a lock and uses a unique temp file, so concurrent runs no longer fail
- `firewall/configure` takes a lock, so the sync timer and `./update` cannot run it at the same time
- DiskWillFillWithin24Hours misfired after reboots; it now ignores `mode` and needs 6h of history
- `./update` reloads vmalert (SIGHUP) after updating, so changed alert rules take effect straight away
- `./update` re-runs itself after `git pull`, so changes to the update script apply on the same run
- `./update` recreates alertmanager, as its single-file bind mount kept the old config after a pull
- Alertmanager never delivered a notification: it now uses discord_configs instead of slack_configs
- HostNotReporting could never fire: host:metrics_stale_seconds now uses tlast_over_time
- mcp-grafana rejected every request (host not allowed); it now reads MCP_GRAFANA_ALLOWED_HOSTS
- Funfair MCP host filter matched nothing: vmauth decoded the + in its regex as a space
- Firewall sync logs each changed file path on its own line, including paths with spaces
- Client and server scripts print colour codes only to a terminal, not into piped output
- Arch install runs `pacman -Syu --needed`, so a stale database no longer causes 404s
- HostNotReporting keeps alerting for up to 7 days instead of clearing itself after 24h - #69
- vmalert: ContainerRestartLooping sums resets across container_status series so it can fire - #67
- Client install.sh adds the Arch fleet telegraf HTTP/1.1, hardening and write watchdog (#98)
- vmalert - DiskNotReporting alert when a filesystem stops reporting while host is up
- Disk alerts ignore pseudo-filesystems (snap, efivarfs, overlay), matching client ignore_fs - #110
- Alerts: host matching survives per-VLAN zone renames (#95)
- Client install.sh restarts Telegraf when telegraf.conf or a drop-in is newer than it - #115
- HostNotReporting ignores container-ID host labels (12 hex chars) from test containers - #119
- Telegraf client test runs write to TELEGRAF_OUTPUT_URL, never production; install.sh checks it
- Set persist-credentials: false on checkout steps in own workflows (#123)
- Zyxel SsidDown counts SSIDs up per radio; Rebooted ignores 02:00-04:30 restarts - #133
### Changed
- SNMP: the MikroTik switches are polled by their VLAN 27 "-main" DNS names, not LAN IPs - #129
- SNMP: the bedroom switch (192.168.10.5) is now host mikrotik-markbedroom (#105)
- SustainedHighCpuUsage no longer fires for the build machines (development, dev-upgrader-*)
- All containers use `restart: always` instead of `unless-stopped`, so they come back after a reboot
- The MCP servers use `:latest` images, and Watchtower (`WATCHTOWER_SCHEDULE`) keeps them up to date
- The host egress firewall is one nftables table (`inet mon_egress`) instead of firewalld policies
- Disk fill alerts: 7-day warning from a 48h trend, plus a critical DiskFillingFast (#101)
- Telegraf docker input moved to per-host drop-in telegraf.d/docker.conf (#109)
- Use the shared commit action instead of git-auto-commit-action in update-egress-ranges workflow
- Replaced Watchtower with monitoring-update.timer, which runs the root ./update hourly (#139)
### Deprecated
### Removed
- Unused .NET template scaffolding removed: src/global.json and the Credfeto.Template solution files
### Deployment Changes
- The firewall starts in observation mode: check the unmatched logs, then enable enforcing in `.env`
- Before updating, add the three MCP auth tokens to `.env`, then the Bearer header to every MCP client
- On each monitored host run `git pull` then `client/Telegraf/install.sh` (it now also configures)

<!--
Releases that have at least been deployed to staging, BUT NOT necessarily released to live.  Changes should be moved from [Unreleased] into here as they are merged into the appropriate release branch
-->

## [0.0.7] - 2026-11-04
### Changed
- SDK - Updated DotNet SDK to 11.0.100-rc.3.26522.148

## [0.0.6] - 2026-10-26
### Changed
- SDK - Updated DotNet SDK to 10.0.403

## [0.0.5] - 2026-10-15
### Added
- configure.sh and a CI workflow check telegraf.conf with telegraf config check before deploying it
### Fixed
- Telegraf 1.38+ failed to start: inputs.docker now uses perdevice_include and total_include
- Fixed vmalert failing to start due to an invalid --remoteWrite.tmpDataPath flag
- systemd warned about an unset TELEGRAF_OPTS; configure.sh now defines it in /etc/default/telegraf
- configure.sh now stops with an error when reading or writing the config or defaults file fails
- Fixed alertmanager crash-looping reading its config; install/update grant its uid/gid read access
### Changed
- The Docker input tags only the compose project and service labels, so recreates no longer add series
- skip_processors_after_aggregators is set explicitly in [agent] to silence Telegraf's warning
- Telegraf disk input also ignores the nsfs and efivarfs pseudo-filesystems
- SDK - Updated DotNet SDK to 10.0.402
### Removed
- Unused src/FunFair.props
### Deployment Changes
- Run client/Telegraf/configure.sh on each host to apply the Telegraf config and defaults-file changes

## [0.0.4] - 2026-09-17
### Fixed
- Telegraf used metrics.markridgwell.com, which has no DNS record; now monitoring.markridgwell.com
### Changed
- SDK - Updated DotNet SDK to 10.0.401

## [0.0.3] - 2026-08-20
### Added
- Add Grafana to the VictoriaMetrics stack, with a datasource and dashboards provisioned from the repo
- Add vmalert and Alertmanager to the VictoriaMetrics stack, alerting via a chat webhook
### Fixed
- Fixed README.md formatting to pass the markdownlint pre-commit baseline check.
- VictoriaMetrics was bound to 127.0.0.1 only; it now publishes its port on all interfaces
- Telegraf install on Ubuntu/Debian failed on an expired InfluxData key; it now fetches a verified one
### Changed
- Rewrote README.md to describe the actual repo contents instead of the cs-template placeholder text
- SDK - Updated DotNet SDK to 10.0.400

## [0.0.2] - 2026-07-16
### Changed
- SDK - Updated DotNet SDK to 10.0.302

## [0.0.1] - 2026-06-11
### Fixed
- on_new_pr.yml: inline the composite action logic to fix local action path resolution failure
### Changed
- SDK - Updated DotNet SDK to 10.0.301

## [0.0.0] - Project created