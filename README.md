# Zabbix Template & Integration for Oxidized

**Language:** **English** | [Русский](README.ru.md)

A production-ready monitoring integration for **Oxidized** (native Linux `systemd` deployment on Ubuntu/Debian) using **Zabbix Agent 2 (Passive)**, compatible with **Zabbix 7.0, 7.4, 8.0, and 8.2**.

## Architecture

This integration works without requiring `oxidized-web` or opening inbound Zabbix Trapper ports (`10051`):

1. **Oxidized `exec` hook** (`scripts/oxidized-zabbix-hook` -> `/usr/local/bin/oxidized-zabbix-hook`) runs on `node_success`, `node_fail`, `post_store`, and `nodes_done`, atomically persisting per-node state and cycle telemetry under `/var/lib/oxidized-zabbix/`.
2. **Zabbix Agent 2 collector** (`scripts/oxidized-zabbix-collector` -> `/usr/local/bin/oxidized-zabbix-collector`) is invoked via `UserParameter=oxidized.status` and outputs compact JSON with summary metrics and per-device state.
3. **Universal Zabbix template** ([`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml), `7.0` export schema — natively supported by Zabbix 7.0 and automatically upgraded on import by Zabbix 7.4, 8.0, and 8.2) polls the master item `oxidized.status` (`history: 0`, so raw JSON is not stored in the DB), checks `systemd.unit.info["{$OXIDIZED.SERVICE.NAME}",ActiveState]`, uses Low-Level Discovery (LLD) to automatically create per-device dependent items and severity-tiered triggers, and includes a 2-page **Oxidized Overview** template dashboard (**Overview** + interactive **Devices** explorer).

## Monitored Events & Trigger Severities

| Trigger | Severity | Condition |
| --- | --- | --- |
| `Oxidized: Service {$OXIDIZED.SERVICE.NAME} is not active` | **High** | Oxidized `systemd` unit is not `active` |
| `Oxidized: All devices failed backup` | **High** | Every tracked device failed on its latest backup attempt |
| `Oxidized: Backup cycle stalled` | **High** | No `nodes_done` event observed for longer than `{$OXIDIZED.CYCLE.MAX_AGE}` (default `7200`s) |
| `Oxidized [{#OX.NODE}]: Backup failed` | **Average** | Device failed (`fail`, `no_connection`, `timelimit`) for `{$OXIDIZED.FAIL.CONSECUTIVE}` consecutive attempts; event name includes IP and `OX_ERR_REASON` |
| `Oxidized: No backup cycle has completed yet` | **Warning** | Monitored for longer than `{$OXIDIZED.CYCLE.MAX_AGE}` without a single completed `nodes_done` cycle |
| `Oxidized [{#OX.NODE}]: Backup is outdated` | **Warning** | Last successful backup is older than `{$OXIDIZED.BACKUP.MAX_AGE}` (default `86400`s). Depends on service availability trigger |
| `Oxidized [{#OX.NODE}]: Never backed up successfully` | **Warning** | Device has never succeeded since monitoring started |
| `Oxidized [{#OX.NODE}]: Configuration changed` | **Info** | `post_store` recorded a config change and Git commit ref (auto-resolves on the next poll) |
| `Oxidized [{#OX.NODE}]: Slow backup fetch` | **Info** | Two consecutive fetch jobs exceeded `{$OXIDIZED.JOB.MAX_TIME}` (default `180`s) |

## Installation

### 1. Install on the Oxidized server (Ubuntu / Debian)

**One-line install (without cloning the repository):**

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash
```

Non-interactive one-line install (accept auto-detected defaults):

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash -s -- --yes
```

Or install from a local git clone:

```bash
git clone https://github.com/qwertykolea/zabbix-template-Oxidized.git
cd zabbix-template-Oxidized
sudo ./install.sh
```

`install.sh` automatically:
- Detects the Oxidized `systemd` service, system user, and config path (`~/.config/oxidized/config` or `/etc/oxidized/config`).
- Installs `/usr/local/bin/oxidized-zabbix-hook` and `/usr/local/bin/oxidized-zabbix-collector`.
- Configures `/var/lib/oxidized-zabbix` (`<oxidized_user>:<zabbix_group>`, mode `2750`).
- Installs `/etc/zabbix/zabbix_agent2.d/oxidized.conf`.
- Creates a timestamped backup of the Oxidized config, safely adds the `zabbix_monitoring` hook (preserving comments and `!ruby/regexp` tags), and validates YAML syntax using `ruby`.
- Tests the collector as the `zabbix` user and restarts `zabbix-agent2` and `oxidized`.

Available installer flags:
- `--oxidized-config PATH` — explicit path to Oxidized `config`
- `--oxidized-user USER` — explicit user running Oxidized
- `--service NAME` — explicit `systemd` service name (default: auto-detected, e.g. `oxidized.service`)
- `--state-dir PATH` — custom state directory (default: `/var/lib/oxidized-zabbix`)
- `--no-restart` — skip restarting services
- `--yes`, `-y` — non-interactive mode

### 2. Import the template on Zabbix Server (7.0 / 7.4 / 8.0 / 8.2)

1. In the Zabbix Web UI, go to **Data collection -> Templates -> Import**.
2. Select [`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml) and click **Import**.
3. Open your Oxidized Linux host (**Data collection -> Hosts**) and link the template **`Oxidized by Zabbix agent 2`**.

## Template Macros

- `{$OXIDIZED.SERVICE.NAME}` — Oxidized `systemd` unit name (default: `oxidized.service`)
- `{$OXIDIZED.CYCLE.MAX_AGE}` — max seconds without a completed `nodes_done` cycle (default: `7200`)
- `{$OXIDIZED.BACKUP.MAX_AGE}` — max age of last successful node backup in seconds (default: `86400`)
- `{$OXIDIZED.FAIL.CONSECUTIVE}` — consecutive failed attempts before triggering device alert (default: `1`)
- `{$OXIDIZED.JOB.MAX_TIME}` — slow backup fetch threshold in seconds (default: `180`)
- `{$OXIDIZED.LLD.LIFETIME}` — retention period for disappeared devices in Zabbix LLD (default: `7d`)
- `{$OXIDIZED.NODE.NAME.MATCHES}` / `{$OXIDIZED.NODE.NAME.NOT_MATCHES}` — LLD device name regex filters
- `{$OXIDIZED.NODE.GROUP.MATCHES}` / `{$OXIDIZED.NODE.GROUP.NOT_MATCHES}` — LLD group name regex filters

## Verification

```bash
# Test Zabbix Agent 2 item locally on the Oxidized server
sudo zabbix_agent2 -t oxidized.status

# Verify systemd unit item
sudo zabbix_agent2 -t 'systemd.unit.info[oxidized.service,ActiveState]'

# Inspect Oxidized service logs
journalctl -u oxidized -f
```

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/uninstall.sh | sudo bash -s -- --purge-state
```
