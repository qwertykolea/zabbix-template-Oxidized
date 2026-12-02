# Zabbix Template & Integration for Oxidized

**Language:** **English** | [Русский](README.ru.md)

Monitoring integration for **Oxidized** (native Linux `systemd` deployment on Ubuntu/Debian) using **Zabbix Agent 2 (Passive)**, compatible with **Zabbix 7.0, 7.4, 8.0, and 8.2** (schema verified against official Zabbix 7.0–8.2 documentation; tested live on Debian + Oxidized 0.38.0 + Zabbix Agent 2).

## Architecture

This integration works without requiring `oxidized-web` or opening inbound Zabbix Trapper ports (`10051`):

1. **Oxidized `exec` hook** (`scripts/oxidized-zabbix-hook` -> `/usr/local/bin/oxidized-zabbix-hook`) runs on `node_success`, `node_fail`, `post_store`, and `nodes_done`, atomically persisting per-node state and cycle telemetry under `/var/lib/oxidized-zabbix/`.
2. **Zabbix Agent 2 collector** (`scripts/oxidized-zabbix-collector` -> `/usr/local/bin/oxidized-zabbix-collector`) is invoked via `UserParameter=oxidized.status`, `UserParameter=oxidized.version`, and `UserParameter=oxidized.web.version`, returning compact JSON and installed Oxidized / `oxidized-web` versions.
3. **Universal Zabbix template** ([`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml), `7.0` export schema — natively supported by Zabbix 7.0 and automatically upgraded on import by Zabbix 7.4, 8.0, and 8.2) polls `oxidized.status` (`history: 0`), computes ages on the Oxidized host (immune to clock skew), monitors `systemd.unit.info` (state + restarts), uses LLD with `DISABLE_AFTER` (`1d`), and includes a 2-page **Oxidized Overview** dashboard.

## Requirements

- Ubuntu / Debian with `systemd`
- **Python >= 3.8** (`python3`)
- **Zabbix Agent 2** (`zabbix-agent2`, user `zabbix`)
- Optional: `ruby` (used by `install.sh` to validate Oxidized YAML syntax after patching)

## Monitored Events & Trigger Severities

| Trigger | Severity | Condition |
| --- | --- | --- |
| `Oxidized: Service {$OXIDIZED.SERVICE.NAME} is not active` | **High** | Oxidized `systemd` unit is not `active` |
| `Oxidized: Service status data is missing` | **High** | `nodata()` on `systemd.unit.info` for `{$OXIDIZED.COLLECTOR.NODATA}` (default `5m`) |
| `Oxidized: Collector data is missing` | **High** | `nodata()` on `oxidized.collector.ts` for `{$OXIDIZED.COLLECTOR.NODATA}` (detects broken collector/permissions) |
| `Oxidized: All devices failed backup` | **High** | Every tracked device failed on its latest backup attempt |
| `Oxidized: Backup cycle stalled` | **High** | `last_cycle_age > {$OXIDIZED.CYCLE.MAX_AGE}` (default `7200`s) |
| `Oxidized [{#OX.NODE}]: Backup failed` | **Average** | Device failed (`fail`, `no_connection`, `timelimit`) for `{$OXIDIZED.FAIL.CONSECUTIVE:"{#OX.GROUP}"}` attempts; event name includes IP and sanitized `OX_ERR_REASON` |
| `Oxidized: Corrupt state files detected` | **Warning** | One or more malformed JSON state files were skipped (`corrupt_files > 0`) |
| `Oxidized: Service is restarting frequently` | **Warning** | `NRestarts` increased by `{$OXIDIZED.SERVICE.MAX_RESTARTS}` (default `3`) in 15m |
| `Oxidized: No backup cycle has completed yet` | **Warning** | Monitored for longer than `{$OXIDIZED.CYCLE.MAX_AGE}` without a completed `nodes_done` cycle |
| `Oxidized [{#OX.NODE}]: Backup is outdated` | **Warning** | `last_success_age > {$OXIDIZED.BACKUP.MAX_AGE:"{#OX.GROUP}"}` (default `86400`s). Depends on service state and backup failure triggers |
| `Oxidized [{#OX.NODE}]: Never backed up successfully` | **Warning** | Device has never succeeded since monitoring started |
| `Oxidized [{#OX.NODE}]: Configuration changed` | **Info** | `change(last_change) > 0`; auto-resolves when `last_change_age > 180` |
| `Oxidized [{#OX.NODE}]: Slow backup fetch` | **Info** | Two consecutive fetch jobs (`DISCARD_UNCHANGED` per job) exceeded `{$OXIDIZED.JOB.MAX_TIME:"{#OX.GROUP}"}` (default `180`s) |

## Installation

### 1. Install on the Oxidized server (Ubuntu / Debian)

**One-line install (without cloning the repository):**

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash
```

> **Note:** When piped via `curl | sudo bash`, the installer runs non-interactively and restarts `zabbix-agent2` and `oxidized` automatically. To pin a specific release tag, pass `-s -- --ref v1.0.0`, or clone the repository and inspect before running:

```bash
git clone https://github.com/qwertykolea/zabbix-template-Oxidized.git
cd zabbix-template-Oxidized
sudo ./install.sh
```

Installer flags:
- `--oxidized-config PATH` — explicit path to Oxidized `config`
- `--oxidized-user USER` — explicit user running Oxidized
- `--service NAME` — explicit `systemd` service name (default: auto-detected)
- `--state-dir PATH` — custom state directory (default: `/var/lib/oxidized-zabbix`)
- `--ref REF` — git tag/branch for standalone download (default: `main`)
- `--no-restart` — skip restarting services (useful during active backup windows)
- `--yes`, `-y` — non-interactive mode when running `./install.sh` directly

### 2. Import the template on Zabbix Server (7.0 / 7.4 / 8.0 / 8.2)

1. In the Zabbix Web UI, go to **Data collection -> Templates -> Import**.
2. Select [`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml) and click **Import**.
3. Open your Oxidized Linux host (**Data collection -> Hosts**) and link **`Oxidized by Zabbix agent 2`**.

## Template Macros

- `{$OXIDIZED.SERVICE.NAME}` — Oxidized `systemd` unit name (default: `oxidized.service`)
- `{$OXIDIZED.SERVICE.MAX_RESTARTS}` — restart threshold in 15m (default: `3`)
- `{$OXIDIZED.COLLECTOR.NODATA}` — missing-data threshold for collector & systemd (default: `5m`)
- `{$OXIDIZED.CYCLE.MAX_AGE}` — max seconds without `nodes_done` (default: `7200`)
- `{$OXIDIZED.BACKUP.MAX_AGE}` — max age of last successful backup in seconds (default: `86400`; supports group context `{$OXIDIZED.BACKUP.MAX_AGE:"{#OX.GROUP}"}`)
- `{$OXIDIZED.FAIL.CONSECUTIVE}` — consecutive failures before device alert (default: `1`; supports group context)
- `{$OXIDIZED.JOB.MAX_TIME}` — slow fetch threshold in seconds (default: `180`; supports group context)
- `{$OXIDIZED.LLD.DISABLE_AFTER}` — disable disappeared LLD devices after (default: `1d`)
- `{$OXIDIZED.LLD.LIFETIME}` — delete disappeared LLD devices after (default: `7d`)
- `{$OXIDIZED.NODE.NAME.MATCHES}` / `{$OXIDIZED.NODE.NAME.NOT_MATCHES}` — LLD device name regex filters
- `{$OXIDIZED.NODE.GROUP.MATCHES}` / `{$OXIDIZED.NODE.GROUP.NOT_MATCHES}` — LLD group name regex filters

## Sizing & Limits

- Payload size is roughly **~350–400 bytes per device** (e.g. ~150 KB for 400 devices).
- For **>300 devices**, set `Timeout=10` (or higher) in `/etc/zabbix/zabbix_agent2.conf`.
- If using **Zabbix Proxy**, note that Zabbix truncates text history values >64 KB in the proxy database; this template uses `history: 0` on the master item on the server, and direct Agent 2 polling is recommended for >150 devices.

## Verification & Troubleshooting

```bash
# Test Zabbix Agent 2 items locally
sudo zabbix_agent2 -t oxidized.status
sudo zabbix_agent2 -t oxidized.version
sudo zabbix_agent2 -t oxidized.web.version
sudo zabbix_agent2 -t 'systemd.unit.info[oxidized.service,ActiveState]'

# Test hook manually
sudo -u oxidized OX_EVENT=node_success OX_NODE_NAME=test-sw OX_NODE_IP=10.0.0.1 OX_JOB_STATUS=success OX_JOB_TIME=1.2 /usr/local/bin/oxidized-zabbix-hook

# Check Oxidized logs
journalctl -u oxidized -f
```

Common issues:
- `Permission denied` on `/var/lib/oxidized-zabbix`: verify directory ownership (`<oxidized_user>:zabbix`, mode `2750`).
- `Unsupported item key`: check `/etc/zabbix/zabbix_agent2.d/userparameter_oxidized.conf` and `Include=/etc/zabbix/zabbix_agent2.d/*.conf` in `/etc/zabbix/zabbix_agent2.conf`.
- `install.sh` creates timestamped backups of Oxidized `config` (`config.bak.<timestamp>`) containing your original credentials—clean up old backups if desired.

## Upgrade

Re-run `install.sh` (or `curl ... | sudo bash`) to update scripts and hooks safely, then re-import `zabbix/template_oxidized.yaml` in Zabbix UI with **Update existing** and **Create new** checked.

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/uninstall.sh | sudo bash -s -- --purge-state
```

Available flags: `--oxidized-config PATH`, `--service NAME`, `--state-dir PATH`, `--ref REF`, `--purge-state`.

## Development & Tests

```bash
python3 -B -m unittest discover -s tests -v
```

Licensed under the [MIT License](LICENSE).
