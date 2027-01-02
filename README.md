# credfeto-monitoring

Deployment scripts and configuration for a self-hosted [VictoriaMetrics][victoriametrics] metrics server and the [Telegraf][telegraf] agents that feed it.

## Build Status

| Branch  | Status                                                |
|---------|-------------------------------------------------------|
| main    | [![Build: Pre-Release][pre-release-img]][pre-release] |
| release | [![Build: Release][release-img]][release]             |

[![Licence][licence-img]][licence]

## Overview

This repo hosts the infrastructure for a small self-hosted monitoring stack: a VictoriaMetrics server that stores time-series metrics, and Telegraf client agents that collect system and Docker metrics from each host and ship them to it.

## Usage

### Server: VictoriaMetrics

`server/victoriaMetrics/` contains the Docker Compose stack and helper scripts for the metrics server, including a [Grafana][grafana] instance provisioned to visualise the collected metrics, and [vmalert][vmalert] plus [Alertmanager][alertmanager] to alert on them.

```sh
cd server/victoriaMetrics
cp .env.example .env # first-time setup: set GF_SECURITY_ADMIN_PASSWORD and SNMP_V3_*
echo "<webhook url>" > alertmanager/webhook_url # first-time setup: chat webhook for alert notifications
./install # creates the data volumes and starts the stack
cd ../.. && ./update # pulls the repo and images, applies the config, installs the hourly timer
```

#### Scheduled updates

`./update` at the repository root keeps the host up to date. It installs and enables `monitoring-update.timer`, which runs it as root through `monitoring-update.service` (via the `/usr/local/sbin/monitoring-update` symlink) once an hour, at a fixed minute with no random delay. Nothing else updates the containers. `server/victoriaMetrics/update` still works: it runs the root `./update`.

Each run:

1. Refreshes the egress table, pulls the checkout (`git pull --ff-only`) and, when that brought new commits, re-runs the new `update` once.
2. For each compose project under `server/` (not `client/`): runs its `pre-compose` hook (alertmanager config permissions, `ensure-vm-auth-keys`), then `docker compose pull` and `docker compose up -d --remove-orphans`, which recreates only the containers whose image or config changed. That is how the `:latest` images (the MCP servers) get new releases; images pinned to a version only change through a PR that bumps them.
3. When run by hand, or when the checkout has commits the last successful run did not apply (from this pull or the firewall sync's), also runs the config steps: the project's `post-compose` hook (recreates alertmanager, vmauth-funfair and telegraf-snmp, whose single-file bind mounts keep the old file after a pull, and reloads vmalert) and `firewall/configure`. A scheduled run with nothing new skips them, so it recreates no container and does not reload the firewall.
4. Removes dangling images (`docker image prune -f`).
5. Exits non-zero on any failure, so a failed run shows in `systemctl --failed`.

A manual `./update`, the timer and `monitoring-firewall-sync` all hold `/run/monitoring-update.lock`, so no two of them pull the checkout at once: a manual run while another holds the lock stops with an error, a timer run waits up to 2 minutes for it and is then skipped (exit 75, counted as success), and a firewall sync that finds it held skips that run. A run is stopped after 30 minutes. As root, `update` runs git as the checkout's owner, so the scheduled pull leaves no root-owned files in the checkout.

`UPDATE_MINUTE` in `server/victoriaMetrics/.env` sets the minute past each hour (`0`-`59`, default `12`). When it is unset, the minute field of an old `WATCHTOWER_SCHEDULE` still in `.env` is used (`0 17 * * * *` or `17 * * * *` gives `17`). A value that is not a single minute (such as `*/5`), or a `WATCHTOWER_SCHEDULE` that is not a 5 or 6 field cron, makes `./update` fail. After changing `UPDATE_MINUTE`, run `./update` to apply it. To update by hand and check the timer:

```sh
./update
./update --print-minute # the minute the timer runs at, without updating
systemctl list-timers monitoring-update.timer
journalctl -u monitoring-update.service --since -1d
```

VictoriaMetrics' admin endpoints (`/api/v1/admin/tsdb/delete_series`, force merge, snapshots and `/-/reload`) need a key: `VM_DELETE_AUTH_KEY`, `VM_FORCE_MERGE_AUTH_KEY`, `VM_SNAPSHOT_AUTH_KEY` and `VM_RELOAD_AUTH_KEY` in `.env`. `./install` and `./update` generate any that is empty or `changeme` (`ensure-vm-auth-keys`, `openssl rand -hex 32`) and never change one that is set. Nothing in the stack calls these endpoints, so no client needs a key; to call one by hand, add `authKey=<key>` to the request. Without the key it returns `401`. Ingest and queries are not affected.

### Logs (VictoriaLogs)

[VictoriaLogs][victorialogs] stores logs for the whole network. It accepts syslog (RFC 3164 and RFC 5424) on port `514` TCP and UDP, so OPNsense, the MikroTik switches, the Zyxel APs, the Technitium Log Exporter app and journald forwarders can all send to it, and its HTTP API (including the native and Loki/Elasticsearch-compatible ingestion endpoints) is on port `9428`. Data lives in the `victoria-logs-data` volume (`/data/victoria-logs`); retention is `VICTORIALOGS_RETENTION` in `.env` (default `30d`). Grafana gets a provisioned `VictoriaLogs` datasource (plugin `victoriametrics-logs-datasource`). VictoriaLogs has no authentication (VictoriaMetrics only protects its admin endpoints), so keep ports `514` and `9428` LAN-only. After upgrading an existing install, run `./install` once (it is idempotent) to create the new data volume.

Grafana is available on port `3000` once the stack is running. Its VictoriaMetrics datasource and dashboards (host overview, Docker containers, switches and NAS) are provisioned automatically from `server/victoriaMetrics/grafana/provisioning/`; no manual configuration is required.

#### Dropping syslog noise

Some senders log debug lines nobody needs, and the device offers no setting to stop them: the Zyxel APs (Nebula firmware) send `init_user_aware: entered: (null), ...` several times a second each: about 1,300 of the 1,500 lines a minute the four APs send, or 1.9 M lines a day. These are dropped before VictoriaLogs sees them, so they are never stored. VictoriaLogs (v1.54.0) can only drop fields at ingestion, not whole lines, and a relay in front of it would make every message arrive from the relay's address, losing each sender's `remote_ip`. So `firewall/configure` installs `monitoring-syslog-drop.service`, which runs `firewall/syslog-drop`: each rule in `firewall/syslog-drop-rules` becomes an iptables string match in the `MON_SYSLOG_DROP` chain of the raw table, applied to the UDP datagrams sent to port `514` before Docker translates the port. Senders keep using port `514`, and everything else arrives unchanged.

The current rules:

| Hostname prefix | Message text                | Why                                      |
|-----------------|-----------------------------|------------------------------------------|
| `Zyxel-`        | `init_user_aware: entered:` | Zyxel AP firmware debug line (issue #85) |

To drop another line, add a line `<hostname prefix>|<text in the message>` to `firewall/syslog-drop-rules`, for example `MikroTik-|some noisy text`. A datagram is dropped when the syslog header's hostname starts with the prefix (a space followed by the prefix appears in its first 160 bytes) and the message contains the text anywhere. Both are literal, case-sensitive strings: no wildcards or regular expressions, and no `|`. Keep the text specific, because any datagram that matches both is lost. Once the change is on main, `monitoring-firewall-sync.timer` applies it within 15 minutes (or run `sudo ./firewall/configure` in `server/victoriaMetrics` on the host to apply it at once). Only UDP is filtered: dropping part of a TCP stream would corrupt the messages around it, so lines sent over TCP are always stored.

To check the rules and how many datagrams each has dropped, and that the lines no longer arrive (the LogsQL query should return nothing):

```sh
sudo iptables -t raw -nvL MON_SYSLOG_DROP
```

```logsql
_time:5m hostname:~"Zyxel" "init_user_aware"
```

### SNMP: switches and NAS

The switches and the NAS boxes cannot run a Telegraf agent, so `telegraf-snmp` (Telegraf in the stack, configured by `server/victoriaMetrics/telegraf-snmp/snmp.conf`) polls them over SNMPv3 every 60 seconds and writes straight to VictoriaMetrics. Each device's metrics carry its name in the `host` tag:

| `host`                 | Device                          | Address                        |
|------------------------|---------------------------------|--------------------------------|
| `mikrotik-markbedroom` | MikroTik switch, Mark's bedroom | `markbedroom-main.network.lan` |
| `mikrotik-office`      | MikroTik switch, office         | `office-main.network.lan`      |
| `mikrotik-stairs2`     | MikroTik switch, stairs 2       | `stairs-02-main.network.lan`   |
| `mikrotik-stairs1`     | MikroTik switch, stairs 1       | `stairs-01-main.network.lan`   |
| `nas-01`               | Synology NAS                    | `192.168.220.17`               |
| `nas-02`               | Synology NAS                    | `192.168.220.18`               |

What is polled, and why:

- every device: uptime and `sysName`, and per interface (tagged `if_name` and `if_alias`) the 64-bit traffic counters, link speed, operational status, errors and discards, for traffic and port health (`snmp_uptime`, `snmp_interface_*`)
- MikroTik: CPU and board temperature, from the RouterOS 7 gauge table (`snmp_mikrotik_gauge_value`, by `sensor`) or the RouterOS 6 scalars (`snmp_mikrotik_cpu_temperature`, `snmp_mikrotik_board_temperature`), and PoE status, voltage, current and power per PoE port (`snmp_mikrotik_poe_*`), to catch overheating switches and overloaded PoE ports
- Synology: system status and temperature, power and fan status (`snmp_synology_*`), per-disk status, temperature, health, bad sectors and remaining life (`snmp_synology_disk_*`), the SMART attributes DSM reports (`snmp_synology_smart_*`), storage pool (RAID) status and size (`snmp_synology_raid_*`), and volume size and use from HOST-RESOURCES `hrStorage`, `/volumeN` rows only (`snmp_storage_*`), so a failing disk, a degraded pool or a full volume raises an alert

Every OID in `snmp.conf` is numeric, so the image needs no MIB files. The devices accept only SNMPv3 with authentication and privacy (SHA and AES): set `SNMP_V3_USER`, `SNMP_V3_AUTH_PASSWORD` and `SNMP_V3_PRIV_PASSWORD` in `.env` to the credentials configured on them; `docker compose` refuses to start the stack while any of them is unset. The NAS boxes are powered off most of the week, so a short timeout keeps a poll of a missing device to about 24 seconds, and the other devices are polled in parallel and never wait for it; `telegraf-snmp` logs a timeout for each missing device every minute, which is expected. The `Switches & NAS` Grafana dashboard shows each switch's trunk ports first (interface names matching the `Trunk ports` regex on the dashboard, `sfp.*|qsfp.*|bond.*|combo.*` by default), then its other ports, followed by the NAS disks, pools, volumes and network traffic.

To add a device, add its address to the matching `[[inputs.snmp]]` `agents` list and to the `processors.enum` host mapping in `snmp.conf`, and to `SNMP_TARGETS` in `firewall/egress`. `./update` recreates `telegraf-snmp`, so a changed `snmp.conf` applies straight away.

### Zyxel access points

The four Zyxel APs (`Zyxel-Stairs`, `Zyxel-Office`, `Zyxel-MarkBedroom`, `Zyxel-Garden`) are Nebula cloud-managed: they have no SNMP and no metrics endpoint, but they send their log to VictoriaLogs over syslog, and every 15 seconds or so it includes a system snapshot (`note="SYSTEM STATUS"`, `msg="cpu:6,memory:46,sessions:46,uptime:20:54:40"`) and a line per radio interface and Ethernet port (`note="INTERFACE STATISTICS"`, `msg="interface_name:wlan-2-1,status:Up,...,TxB/s:N,RxB/s:N"` or `msg="interface_name:PORT1,status:2500M/Full,..."`).

`vmalert-logs`, a second vmalert instance whose datasource is VictoriaLogs (vmalert queries a single datasource), turns those lines into metrics every minute with the LogsQL recording rules (type `vlogs`) in `server/victoriaMetrics/vmalert/logs-rules/zyxel.rules.yml`, taking each AP's newest line of the minute, and writes them to VictoriaMetrics. Each series has an `ap` label (the hostname without `Zyxel-`) and a `stats_result` label that vmalert adds:

| Metric                                                                   | Meaning                                                                     |
|--------------------------------------------------------------------------|-----------------------------------------------------------------------------|
| `zyxel_ap_cpu_percent`, `zyxel_ap_memory_percent`, `zyxel_ap_sessions`   | From the system snapshot                                                    |
| `zyxel_ap_uptime_seconds`                                                | Uptime; a day count before `h:m:s` is accepted too                          |
| `zyxel_ap_wlan_up{interface}`                                            | 1 when the radio interface (SSID slot) is Up, else 0                        |
| `zyxel_ap_wlan_tx_bytes_per_second`, `zyxel_ap_wlan_rx_bytes_per_second` | Per radio interface                                                         |
| `zyxel_ap_port_up{port}`, `zyxel_ap_port_speed_mbps{port}`               | Ethernet port: 1 unless Down; link speed (2500 for `2500M/Full`, 0 if Down) |
| `zyxel_ap_last_report_timestamp_seconds`                                 | Unix time of the newest system snapshot in the last hour                    |
| `zyxel_ap_last_report_seconds`                                           | Its age, recorded by vmalert (`vmalert/rules/zyxel.rules.yml`)              |

The alerts are ordinary vmalert rules on those metrics (`vmalert/rules/zyxel.rules.yml`), with unit tests in `vmalert/tests/zyxel.test.yml`. The `PR: vmalert Rules` workflow runs `vmalert -dryRun` on both rule directories and the unit tests with `vmalert-tool`. The Grafana dashboard "Zyxel APs" shows each AP's uptime, CPU, memory, sessions, uplink speed and per-SSID throughput.

`ZyxelApSsidDown` counts the up SSID interfaces per AP and radio rather than watching each interface. The APs number SSID interfaces `wlan-<radio>-<n>` by position among the enabled SSIDs and renumber them when SSIDs change and on reboot, and the stats lines carry no SSID name, so an interface that was up can come back unused while the same SSID comes up under another number. The rule takes the radio from the first number in the interface name and fires when a radio's count of up interfaces has been below its 6-hour maximum for 10 minutes. It stays quiet for 30 minutes after the AP restarts. Disabling an SSID on purpose also lowers the count and fires it; the alert resolves 6 hours later.

`ZyxelApRebooted` ignores the scheduled nightly reboots set in Nebula (Stairs 02:30, Office 03:00, Bedroom 03:30, Garden 04:00, Europe/London): any restart between 02:00 and 04:30 London time is taken as scheduled, whatever the uptime before it, so the nightly reboot after a manual reboot during the day (needed after an SSID change) does not alert. vmalert's `hour()` and `minute()` are UTC, so the rule uses 01:00 to 04:30 UTC, which covers that window in both GMT and BST. Outside the window a restart alerts only after less than 23 hours of uptime.

### Alerting

`vmalert` evaluates the alerting rules in `server/victoriaMetrics/vmalert/rules/` against VictoriaMetrics and sends firing alerts to Alertmanager, which routes them to a Slack- or Discord-compatible chat webhook (Discord accepts Slack-formatted payloads via its `/slack` webhook suffix). vmalert's UI is available on port `8880`, Alertmanager's on port `9093`.

The webhook URL is never committed: create `server/victoriaMetrics/alertmanager/webhook_url` on the host (a plain text file containing only the URL) before running `./install`; that path is gitignored.

Alertmanager also sends every alert (firing and resolved) to a second receiver, `familiar-webhook`: an inbound webhook of the Familiar agent, which investigates each alert and reports the cause. Its URL is a secret too: put it alone in `server/victoriaMetrics/alertmanager/familiar_webhook_url` (gitignored, mode 640). `./install` and `./update` create the file empty if it is missing; while it is empty that receiver just logs failed sends and the chat webhook is unaffected.

The starting rule set covers:

- a host that has stopped reporting metrics
- disk usage over 85%, or predicted to fill within 7 days from the 48-hour trend (`DiskWillFillWithin7Days`)
- a disk over 90% full, or still growing at a rate that fills it within 4 hours (`DiskFillingFast`, critical)
- sustained high CPU usage
- low available memory
- a Docker container that is restart-looping
- the metrics ingestion pipeline stalling entirely
- a disk whose SMART health check fails (`SmartDeviceUnhealthy`)
- a disk that has stopped returning SMART data while its host is still reporting (`SmartDeviceNotReporting`); it also fires, and clears 24 hours later, when a disk is excluded, unplugged or given a different `/dev` name on reboot or hot-plug, so silence it then
- a Telegraf input that keeps failing to gather, such as the SMART input when `sudo` refuses `smartctl --scan` so no device is listed at all (`TelegrafInputGatherErrors`, from the `internal_gather_errors` series of `[[inputs.internal]]`)
- a disk whose SMART data cannot be read because `sudo` or `smartctl` refuses the query or `smartctl` cannot work out the device type, for example a USB disk behind an unsupported USB bridge (`SmartDataUnavailable`); such a disk can be skipped with `excludes = ["/dev/sdX"]` in the `[[inputs.smart]]` section of `client/Telegraf/telegraf.conf`, which raises `SmartDeviceNotReporting` once for that disk for up to 24 hours
- a disk listed for at least 7 days that has returned no SMART health result in that time, because `smartctl` cannot open it or it has been asleep that long (`SmartHealthStale`); silence it, or skip the disk with `excludes`, if it is expected to sleep for more than 7 days
- an SSD or NVMe drive nearing the end of its rated wear (`SmartDeviceWearHigh`)
- a NAS storage pool that is degraded or crashed (`NasRaidDegraded`, critical), or in any other state but Normal, such as rebuilding or a scheduled data scrub (`NasRaidNotNormal`, warning)
- a NAS disk whose status is neither Normal nor Initialized (`NasDiskStatusAbnormal`)
- a NAS disk above 50 C for 10 minutes (`NasDiskTemperatureHigh`)
- a NAS volume over 85% full (`NasVolumeSpaceLow`)
- a MikroTik switch CPU above 70 C for 10 minutes (`MikrotikCpuTemperatureHigh`)
- a Zyxel AP that has sent no stats line for 10 minutes (`ZyxelApNotReporting`); it also fires for every AP when VictoriaLogs or `vmalert-logs` is down
- a Zyxel AP that restarted outside the 02:00-04:30 (Europe/London) scheduled reboot window after less than 23 hours of uptime (`ZyxelApRebooted`, for 15 minutes after the restart); a restart inside the window never alerts, so the scheduled reboot after a manual one during the day stays quiet
- a Zyxel AP uplink (the port that ran at 2500 Mbit/s in the last day) down or slower for 5 minutes (`ZyxelApUplinkDegraded`)
- a Zyxel AP radio with fewer SSIDs up than at any time in the last 6 hours, for 10 minutes (`ZyxelApSsidDown`); see "Zyxel access points"

Renaming a host, for example moving it onto a per-VLAN name such as `<host>.<vlan>.lan`, gives every series it sends a new, full `host` label: the old name's series end and the new name's start, and nothing relabels either to a short name. `HostNotReporting` then fires for the old name until 7 days after its last sample, so silence it for the old name for that long; `SmartDeviceNotReporting` only fires while a host is still reporting, so it stays quiet for the old name. Rules that look back over history have none for the new name until it builds up: `DiskWillFillWithin7Days` needs 48 hours of data and `SmartHealthStale` 7 days, so they cannot fire for the renamed host before then. The build machine exclusion in `SustainedHighCpuUsage` allows an optional zone label (`development.dev.lan`, `dev-upgrader-1.dev.lan`), so renamed build machines stay excluded.

The NAS rules only look at values a NAS has just reported: a NAS that is powered off raises no alert, and an alert that was firing resolves while it is off.

Firing alerts do not yet surface inside Grafana; that is tracked separately in [#20][alerting-in-grafana].

### MCP servers

The stack runs four [Model Context Protocol][mcp] servers so an AI client can query the monitoring data directly. All use the streamable HTTP transport:

| Service                       | Host port | Endpoint                 | Backed by                                       |
|-------------------------------|-----------|--------------------------|-------------------------------------------------|
| `mcp-victoriametrics`         | `8081`    | `http://<host>:8081/mcp` | VictoriaMetrics (queries, series, labels)       |
| `mcp-grafana`                 | `8082`    | `http://<host>:8082/mcp` | Grafana (dashboards, datasources, alerts)       |
| `mcp-victorialogs`            | `8083`    | `http://<host>:8083/mcp` | VictoriaLogs (log search, stats, streams)       |
| `mcp-victoriametrics-funfair` | `8084`    | `http://<host>:8084/mcp` | VictoriaMetrics, Funfair hosts only (see below) |

To connect a client, add each endpoint as a streamable HTTP MCP server. For example, in a client that reads an `mcpServers` JSON configuration:

```json
{
  "mcpServers": {
    "victoriametrics": {
      "type": "http",
      "url": "http://<host>:8081/mcp",
      "headers": { "Authorization": "Bearer <MCP_VICTORIAMETRICS_AUTH_TOKEN>" }
    },
    "grafana": {
      "type": "http",
      "url": "http://<host>:8082/mcp",
      "headers": { "Authorization": "Bearer <MCP_GRAFANA_SERVER_TOKEN>" }
    },
    "victorialogs": {
      "type": "http",
      "url": "http://<host>:8083/mcp",
      "headers": { "Authorization": "Bearer <MCP_VICTORIALOGS_AUTH_TOKEN>" }
    }
  }
}
```

Each endpoint requires a bearer token: clients must send `Authorization: Bearer <token>`, and requests without the right token are rejected with `401` before any tool runs. The tokens are set in `.env` (`MCP_VICTORIAMETRICS_AUTH_TOKEN`, `MCP_GRAFANA_SERVER_TOKEN`, `MCP_VICTORIALOGS_AUTH_TOKEN`); generate each with `openssl rand -hex 32`. `docker compose` refuses to start the stack while any of them is unset. Health and metrics paths (`/health/*`, `/metrics`) stay unauthenticated.

`mcp-victorialogs` v1.10.0 does not support `MCP_AUTH_TOKEN` yet (it is on upstream `main`), so port 8083 stays open to anyone who can reach it until a release that includes it is out. No configuration change is needed then: the MCP servers use `:latest` images and the next scheduled `./update` picks up the new release.

The `:latest` images (the four MCP servers) are kept up to date by the hourly `./update` (see [Scheduled updates](#scheduled-updates)). Images pinned to a version are left alone: `docker compose pull` only fetches a newer image for the same tag.

The tokens only control who may use the MCP servers. `mcp-victoriametrics` has full query access to every metric and `mcp-victorialogs` to every log line (VictoriaMetrics and VictoriaLogs themselves have no authentication), and `mcp-grafana` has whatever the Grafana service account below allows. `mcp-grafana` also runs with `--disable-write`, so it offers no tools that create or change anything in Grafana. The traffic is plain HTTP, so keep the ports on the LAN only and put TLS in front (a reverse proxy) for anything that crosses an untrusted network.

`mcp-grafana` authenticates to Grafana with a service account token from `GRAFANA_SERVICE_ACCOUNT_TOKEN` in `.env`. Grafana provisioning does not create the account, so on first setup:

1. Run `./install` with the placeholder token from `.env.example`. Grafana tools exposed by `mcp-grafana` cannot work until a real token is set.
2. In Grafana, open **Administration > Users and access > Service accounts** and select **Add service account**. Give it a name such as `mcp-grafana` and the `Viewer` role, so the MCP server has read-only access.
3. On the new service account, select **Add service account token**, generate a token and copy it (it is shown only once).
4. Set `GRAFANA_SERVICE_ACCOUNT_TOKEN` in `.env` to the token, then recreate the container with `sudo docker compose up -d mcp-grafana`.

#### Restricted MCP server for the Funfair fleets

`mcp-victoriametrics-funfair` is a second VictoriaMetrics MCP server that can only see the Funfair hosts (`buildagent-NN` and `N-clients-funfair-io`), so it can be shared outside the homelab without exposing any other host's metrics. It does not query VictoriaMetrics directly but goes through `vmauth-funfair` (vmauth, configured in `server/victoriaMetrics/vmauth/funfair.yml`), which adds `extra_filters[]={host=~"buildagent-[0-9]+|[0-9]+-clients-funfair-io"}` to every request, so VictoriaMetrics only returns series from those hosts. vmauth does not forward a client query argument that clashes with one in `url_prefix`, so callers cannot widen the filter.

Only the read APIs the MCP query tools need are routed: `/api/v1/query`, `/api/v1/query_range`, `/api/v1/series`, `/api/v1/labels` and `/api/v1/label/<name>/values`. vmauth rejects every other path. The tools that need other APIs are disabled with `MCP_DISABLED_TOOLS`: `export`, `flags`, `metric_relabel_debug`, `downsampling_filters_debug`, `retention_filters_debug`, `test_rules`, `active_queries`, `alerts`, `rules`, `metric_statistics`, `metrics_metadata`, `tsdb_status`, `top_queries` and `tenants`.

To change which hosts it can see, edit the `host=~"..."` regex in the `url_prefix` of `vmauth/funfair.yml`, then recreate the container with `sudo docker compose up -d --force-recreate vmauth-funfair`.

It is reached from outside through the reverse proxies: the firewall lets only the proxies reach port 8084, and they check the bearer token (`FUNFAIR_MCP_TOKEN` in credfeto-traeffic's `.env`) before forwarding. Set `MCP_FUNFAIR_AUTH_TOKEN` in `.env` to the same value so the server checks it too. Unlike the other MCP tokens it is optional: unset means no check on the server itself.

### Firewall

`./update` (by hand, or from the timer when there are new commits) and `./install` run `firewall/configure`, which locks the host down for ingress and egress:

| Filter                               | Traffic                     | Allowed                                                                                                                                                                                                                    |
|--------------------------------------|-----------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `mon_ingress` (nftables)             | LAN -> published ports      | syslog (514) and the VictoriaLogs ingest (9428) from the internal networks; Grafana (3000), metrics ingest (8428) and the MCP servers (8081-8083) from the reverse proxies only                                            |
| `host_out` (nftables `mon_egress`)   | host -> anywhere            | DNS to the fleet's DNS servers, NTP to the router, HTTPS to the proxies (Docker Hub mirror, pacman cache, metrics and log shipping), GitHub, ghcr.io, Docker Hub, Cloudflare, chaotic-aur, pkgstats and the Arch WKD, ICMP |
| `docker_fwd` (nftables `mon_egress`) | containers -> outside world | DNS, HTTPS to the proxies, Discord (Alertmanager), grafana.com (Grafana), SNMP (UDP 161) to the switches and NAS boxes (telegraf-snmp)                                                                                     |

SSH to the host is left to the host's base configuration.

Syslog lines that are pure noise are dropped by an iptables chain of their own, `MON_SYSLOG_DROP`; see [Dropping syslog noise](#dropping-syslog-noise).

Ingress is an nftables table of its own (`firewall/ingress.nft.template`, loaded by `monitoring-ingress-firewall.service` before Docker starts) rather than a firewalld policy, because Docker translates published ports itself and firewalld accepts all translated traffic before its policies run. The table only looks at new connections to published ports and matches the published port number. Egress is a table of its own too: the whole table, address sets included, is replaced in a single `nft -f` transaction, so a refresh never makes firewalld reload, and a ruleset that fails to load leaves the previous one in place.

Destinations without a stable address are address sets in the table that `monitoring-egress-refresh.timer` rebuilds 30 seconds after boot and then every 10 minutes, loading the table only when it differs from the loaded one: names resolved from DNS (a name that does not resolve keeps its last good addresses), plus GitHub's and Cloudflare's published ranges (`firewall/github-egress-ranges` and `firewall/cloudflare-egress-ranges`, regenerated on a workstation with the matching `firewall/update-*-egress-ranges` script). Cloudflare is allowed as a whole range because it fronts Discord and Docker Hub's image CDN and rotates their addresses too fast for resolved addresses to keep up.

`MONITORING_METRICS_WRITERS_V4` in `.env` also opens 8428 to the IPv4 hosts it lists (addresses, CIDRs or `a-b` ranges, space or comma separated), so they can write metrics straight to VictoriaMetrics instead of through the proxies, for example the Proxmox nodes. Empty or unset keeps 8428 to the proxies only.

`MONITORING_FIREWALL_ENFORCE` in `.env` is the only switch. Unset or anything other than `true` is observation mode: every rule is in place, but traffic that matches none of them still flows and is logged with the prefix `mon-ingress-unmatched:`, `mon-egress-unmatched:` or `mon-egress-docker-unmatched:` (rate-limited to 30 a minute). Run in observation mode first and check the journal for anything legitimate that is not covered:

```sh
sudo journalctl -k --since -1d | grep -E 'mon-[a-z-]+-unmatched'
```

then set `MONITORING_FIREWALL_ENFORCE=true` and run `./update` to drop everything else. To see the live egress rules:

```sh
sudo nft list table inet mon_egress
```

The firewall keeps itself in step with the repo, like the zone sync on the DNS servers: `monitoring-firewall-sync.timer` (every 15 minutes) refreshes the egress table, pulls the checkout and re-runs `firewall/configure` when anything under `server/victoriaMetrics/firewall/` changed since the commit it last applied. Container and compose changes are applied by `monitoring-update.timer` (see [Scheduled updates](#scheduled-updates)). The `Repo: Update egress ranges` workflow regenerates the GitHub and Cloudflare range files daily and commits any change to main, refusing a list that has shrunk by more than a fifth, so new ranges reach the host within a day without anyone running anything.

### Client: Telegraf

`client/Telegraf/` contains the install and configuration scripts for the Telegraf agent deployed to each monitored host.

```sh
cd client/Telegraf
./install.sh  # installs Telegraf and the SMART tools, then validates and deploys telegraf.conf and telegraf.d/docker.conf
```

`install.sh` is the one script for a host: it installs or updates Telegraf, `smartmontools` and `nvme-cli` (Ubuntu/Debian or Arch), the SMART sudoers rule and the systemd drop-ins, then validates and deploys `telegraf.conf` and the Docker input drop-in `telegraf.d/docker.conf` and starts or restarts the service only when something changed. Re-run it after every `git pull`; a second run changes nothing.

On Ubuntu/Debian, installing smartmontools also enables `smartd`, which is left running; without a mail server its warnings go only to the journal, and on hosts with no SMART-capable disk, such as VMs with virtual disks, `smartd.service` may fail with "Unable to monitor any SMART enabled devices", which is harmless.

`install.sh` checks `telegraf.conf` together with the drop-ins Telegraf will load from `/etc/telegraf/telegraf.d` (`telegraf config check --config-directory`, available from Telegraf 1.32) before deploying it, and stops without touching `/etc/telegraf` or the service if Telegraf rejects the configuration. The drop-ins checked are the host's own `*.conf` files there, plus the repo `docker.conf` when the host has none. Pull requests that change `client/Telegraf/` run the same check, of `telegraf.conf` with `telegraf.d/`, against the latest Telegraf release.

When the installed Telegraf systemd unit reads `/etc/default/telegraf` (as the InfluxData package unit does), `install.sh` creates that file with `TELEGRAF_OPTS=""` if it is missing, or appends `TELEGRAF_OPTS=""` if the file does not define the variable, so systemd stops warning about an unset variable on every start. An existing `TELEGRAF_OPTS` definition is never changed, and the service is restarted only when the file was created or updated.

On systemd hosts, `install.sh` also installs the same telegraf reliability fixes the Arch fleet gets from credfeto-setup-arch-vm's `roles/telegraf`: the `telegraf.service.d` drop-ins `10-http1.conf` (outputs use HTTP/1.1, so a connection a firewall or ISP drop killed is replaced on the next write instead of failing writes for about 15 minutes) and `hardening.conf` (sandboxing that adds no mount namespace, so disk series do not change; unlike the Arch copy it leaves out `NoNewPrivileges`, because the SMART input runs `smartctl` through `sudo`, which can never gain root under `no_new_privs`), and `telegraf-write-watchdog` with its `.service` and `.timer` (every 2 minutes, it restarts telegraf when its writes have failed for most of the last 5 minutes, at most once every 15 minutes). The files live in `client/Telegraf/systemd/` as copies of `roles/telegraf/files` in credfeto-setup-arch-vm, byte-identical except `hardening.conf`: change them there and copy them across, keeping `NoNewPrivileges` out of `hardening.conf` here. Each file is copied only when it differs, systemd is reloaded only when something changed, and telegraf is restarted once, only when a drop-in or the configuration did, so re-running `install.sh` changes nothing. Check a host with `systemctl show telegraf -p Environment` (shows `GODEBUG=http2client=0`) and `systemctl list-timers telegraf-write-watchdog.timer`.

`install.sh` also installs `/etc/sudoers.d/telegraf-smart` (validated with `visudo`), which lets the `telegraf` user run through `sudo` only the read-only `smartctl` commands the SMART input uses: the device scans and the health and attribute query for each of `/dev/sda` to `/dev/sdz` and `/dev/nvme0` to `/dev/nvme15`, listed by exact path with no wildcards so the rule works under both classic `sudo` and `sudo-rs`. Each command is listed for every path that reaches the installed `smartctl` (for example both `/usr/bin/smartctl` and `/usr/sbin/smartctl` on Arch, where `/usr/sbin` links to `/usr/bin`), so the rule matches whichever one Telegraf's service `PATH` finds. It does not allow `nvme`, because the SMART input only runs it when `enable_extensions` is set. Under classic `sudo` it turns off sudo's log entry and PAM session for those commands so each poll does not add lines to the auth log; `sudo-rs` (the default on Ubuntu 26.04) has no such settings, so `install.sh` leaves that line out there and each poll is still logged. `sudo-rs` is recognised from `sudo --version` or from the installed `sudo` binary, and every generated rule is checked with `visudo` before it is installed: if `visudo` rejects the line, the rule is regenerated without it. Every run regenerates the rule and replaces an installed file that differs, so a rule that no longer passes `visudo` (for example after a host switches to `sudo-rs` on upgrading to Ubuntu 26.04) is repaired by the next `install.sh` run. Disks beyond `/dev/sdz` or `/dev/nvme15`, or that `smartctl --scan` reports under other names (for example hardware RAID `/dev/bus/N`), are refused by `sudo`, so Telegraf reports only `exit_status` 1 for them, with no health or wear data, and `SmartDataUnavailable` fires for each; extend the list in `install.sh` if a host needs more. The SMART input needs this to read disk health and wear, which it polls every 5 minutes rather than at the agent's normal interval.

The Docker input keeps only the `com.docker.compose.project` and `com.docker.compose.service` container labels as tags; all other labels are dropped to avoid a new series every time a container is recreated.

The Docker input lives in its own drop-in, `client/Telegraf/telegraf.d/docker.conf`, which `install.sh` installs as `/etc/telegraf/telegraf.d/docker.conf` (root-owned, mode 0644) only when the host has no `docker.conf` there, restarting Telegraf once in the same run as any `telegraf.conf` change. By default it collects from every container. To change it on one host, for example to leave out short-lived CI job containers on a build agent, replace `/etc/telegraf/telegraf.d/docker.conf` with your own copy: `install.sh` never changes an existing `docker.conf`, so the override survives every re-run, and it still checks the host copy before restarting Telegraf. The override must replace the file rather than add a second `[[inputs.docker]]` block elsewhere, because each block runs its own collector and blocks do not merge. A build-agent override that keeps only the long-running service containers looks like this:

```toml
[[inputs.docker]]
  endpoint = "unix:///var/run/docker.sock"
  gather_services = false
  source_tag = false
  container_name_include = ["cache", "devpkg-*", "funfair-*"]
  container_name_exclude = []
  timeout = "5s"
  perdevice_include = ["cpu", "blkio", "network"]
  total_include = ["cpu"]
  docker_label_include = ["com.docker.compose.project", "com.docker.compose.service"]
  docker_label_exclude = []
```

The drop-in only takes effect when the Telegraf service loads `/etc/telegraf/telegraf.d`. On systemd hosts `install.sh` checks the unit's `ExecStart` for `--config-directory /etc/telegraf/telegraf.d` (the InfluxData package unit passes it), or for `TELEGRAF_OPTS` from `/etc/default/telegraf` supplying it, and, when neither does, stops before deploying any Telegraf configuration or restarting the service, naming the unit file it inspected. It does not rewrite the unit; add the flag to the unit (on Arch, in credfeto-setup-arch-vm's `roles/telegraf`) and re-run `install.sh`.

#### Testing the client

A test run of the client must never write to production: its metrics would carry the test machine's or container's host name, and `HostNotReporting` then fires for a host that never existed. `telegraf.conf` sends metrics to `${TELEGRAF_OUTPUT_URL:-https://monitoring.markridgwell.com}`, so production is used only when `TELEGRAF_OUTPUT_URL` is unset, and every test run sets it to a test endpoint.

- `test/telegraf-test-output.sh` runs `telegraf --once` with `telegraf.conf` and `telegraf.d/` on an internal container network with no route out, host name `telegraf-test`, and `TELEGRAF_OUTPUT_URL` pointing at `test/write_recorder.py`. The production host name resolves to the recorder too, and the script fails if anything connects to it, if no write reached the test endpoint, or if the writes lack `host=telegraf-test`. The `PR: Telegraf Config` workflow runs it; run it locally with `CONTAINER_ENGINE=podman test/telegraf-test-output.sh`.
- `install.sh` stops before installing anything when it runs in a podman or docker container (`/run/.containerenv` or `/.dockerenv`) and `/etc/default/telegraf` does not set `TELEGRAF_OUTPUT_URL` to something other than the production host. To test `install.sh` in a container, start it with `--hostname telegraf-test`, `--add-host monitoring.markridgwell.com:127.0.0.1` and `--add-host monitoring.markridgwell.com:::1` (both, or the host name still resolves to its public IPv6 address), run `test/write_recorder.py` in it, and write `TELEGRAF_OUTPUT_URL=http://127.0.0.1:8086` to `/etc/default/telegraf` before the first run. The service reads that file, so Telegraf writes to the recorder. LXC containers have neither marker file, so a host that is an LXC container installs as normal.
- `telegraf --test` and `telegraf config check` never write to any output, so they are safe as they are.

## Changelog

View [changelog][changelog]

## Contributing

See [CONTRIBUTING][contributing]

## Security

See [SECURITY][security]

## Licence

See [LICENSE][licence]

[alerting-in-grafana]: https://github.com/credfeto/credfeto-monitoring/issues/20
[alertmanager]: https://prometheus.io/docs/alerting/latest/alertmanager/
[changelog]: CHANGELOG.md
[contributing]: CONTRIBUTING.md
[grafana]: https://grafana.com/
[licence]: LICENSE
[licence-img]: https://img.shields.io/github/license/credfeto/credfeto-monitoring
[mcp]: https://modelcontextprotocol.io/
[pre-release]: https://github.com/credfeto/credfeto-monitoring/actions/workflows/build-and-publish-pre-release.yml
[pre-release-img]: https://github.com/credfeto/credfeto-monitoring/actions/workflows/build-and-publish-pre-release.yml/badge.svg
[release]: https://github.com/credfeto/credfeto-monitoring/actions/workflows/build-and-publish-release.yml
[release-img]: https://github.com/credfeto/credfeto-monitoring/actions/workflows/build-and-publish-release.yml/badge.svg
[security]: SECURITY.md
[telegraf]: https://www.influxdata.com/time-series-platform/telegraf/
[victoriametrics]: https://victoriametrics.com/
[vmalert]: https://docs.victoriametrics.com/victoriametrics/vmalert/
[victorialogs]: https://docs.victoriametrics.com/victorialogs/
