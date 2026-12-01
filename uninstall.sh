#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

OX_CONFIG=""
OX_SERVICE="oxidized.service"
STATE_DIR="/var/lib/oxidized-zabbix"
PURGE_STATE=0

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERR ] %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --oxidized-config) OX_CONFIG="$2"; shift 2 ;;
    --service)         OX_SERVICE="$2"; shift 2 ;;
    --state-dir)       STATE_DIR="$2"; shift 2 ;;
    --purge-state)     PURGE_STATE=1; shift ;;
    -h|--help)
      echo "Usage: sudo ./uninstall.sh [--oxidized-config PATH] [--service NAME] [--purge-state]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ "${EUID}" -eq 0 ]] || die "Please run as root."

rm -f /etc/zabbix/zabbix_agent2.d/oxidized.conf
rm -f /usr/local/bin/oxidized-zabbix-hook /usr/local/bin/oxidized-zabbix-collector
rm -rf /etc/oxidized-zabbix

if [[ "${PURGE_STATE}" -eq 1 ]]; then
  rm -rf "${STATE_DIR}"
  log "Removed state directory ${STATE_DIR}"
fi

if [[ -n "${OX_CONFIG}" && -f "${OX_CONFIG}" ]]; then
  cp -a "${OX_CONFIG}" "${OX_CONFIG}.bak.uninstall.$(date +%Y%m%d%H%M%S)"
  python3 "${SCRIPT_DIR}/scripts/oxidized-config-patch.py" remove "${OX_CONFIG}"
fi

systemctl restart zabbix-agent2.service 2>/dev/null || warn "Could not restart zabbix-agent2.service"
if [[ -n "${OX_CONFIG}" ]]; then
  systemctl restart "${OX_SERVICE}" 2>/dev/null || warn "Could not restart ${OX_SERVICE}"
fi

log "Uninstall complete."
