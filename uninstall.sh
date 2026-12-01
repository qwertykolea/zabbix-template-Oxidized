#!/usr/bin/env bash
set -euo pipefail

# Automated uninstaller for Oxidized -> Zabbix 7.4 monitoring
# Supports both local checkout and standalone execution via curl | sudo bash.

DEFAULT_REPO_RAW_URL="https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main"
REPO_RAW_URL="${OXIDIZED_ZABBIX_REPO_URL:-${DEFAULT_REPO_RAW_URL}}"

SRC_ENTRY="${BASH_SOURCE[0]:-}"
if [[ -n "${SRC_ENTRY}" && -f "${SRC_ENTRY}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${SRC_ENTRY}")" && pwd)"
else
  SCRIPT_DIR=""
fi

TMP_WORK_DIR=""
cleanup() {
  if [[ -n "${TMP_WORK_DIR}" && -d "${TMP_WORK_DIR}" ]]; then
    rm -rf "${TMP_WORK_DIR}"
  fi
}
trap cleanup EXIT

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

# Auto-detect Oxidized config if omitted
if [[ -z "${OX_CONFIG}" ]]; then
  svc_user="$(systemctl show -p User --value "${OX_SERVICE}" 2>/dev/null || true)"
  ox_user="${svc_user:-oxidized}"
  ox_home="$(getent passwd "${ox_user}" 2>/dev/null | cut -d: -f6 || echo "/home/${ox_user}")"
  for candidate in "${ox_home}/.config/oxidized/config" "/etc/oxidized/config" "/root/.config/oxidized/config"; do
    if [[ -f "${candidate}" ]]; then
      OX_CONFIG="${candidate}"
      break
    fi
  done
fi

if [[ -n "${OX_CONFIG}" && -f "${OX_CONFIG}" ]]; then
  patcher="${SCRIPT_DIR}/scripts/oxidized-config-patch.py"
  if [[ -z "${SCRIPT_DIR}" || ! -f "${patcher}" ]]; then
    TMP_WORK_DIR="$(mktemp -d)"
    patcher="${TMP_WORK_DIR}/oxidized-config-patch.py"
    url="${REPO_RAW_URL%/}/scripts/oxidized-config-patch.py"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${url}" -o "${patcher}"
    else
      python3 -c 'import sys,urllib.request; open(sys.argv[2],"wb").write(urllib.request.urlopen(sys.argv[1],timeout=30).read())' "${url}" "${patcher}"
    fi
  fi
  cp -a "${OX_CONFIG}" "${OX_CONFIG}.bak.uninstall.$(date +%Y%m%d%H%M%S)"
  python3 "${patcher}" remove "${OX_CONFIG}"
fi

systemctl restart zabbix-agent2.service 2>/dev/null || warn "Could not restart zabbix-agent2.service"
if [[ -n "${OX_CONFIG}" ]]; then
  systemctl restart "${OX_SERVICE}" 2>/dev/null || warn "Could not restart ${OX_SERVICE}"
fi

log "Uninstall complete."
