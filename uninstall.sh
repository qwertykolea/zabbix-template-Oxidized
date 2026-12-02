#!/usr/bin/env bash
set -euo pipefail

# Automated uninstaller for Oxidized -> Zabbix monitoring
# Supports both local checkout and standalone execution via curl | sudo bash.

REPO_REF="${OXIDIZED_ZABBIX_REF:-main}"
REPO_RAW_URL="${OXIDIZED_ZABBIX_REPO_URL:-}"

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
OX_SERVICE=""
STATE_DIR=""
PURGE_STATE=0

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERR ] %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --oxidized-config) OX_CONFIG="$2"; shift 2 ;;
    --service)         OX_SERVICE="$2"; shift 2 ;;
    --state-dir)       STATE_DIR="$2"; shift 2 ;;
    --ref)             REPO_REF="$2"; shift 2 ;;
    --purge-state)     PURGE_STATE=1; shift ;;
    -h|--help)
      echo "Usage: sudo ./uninstall.sh [--oxidized-config PATH] [--service NAME] [--state-dir PATH] [--purge-state]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ "${EUID}" -eq 0 ]] || die "Please run as root."

# Read configured state directory before removing config.env
if [[ -z "${STATE_DIR}" && -f /etc/oxidized-zabbix/config.env ]]; then
  STATE_DIR="$(grep -E '^OXIDIZED_ZABBIX_STATE_DIR=' /etc/oxidized-zabbix/config.env | tail -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
fi
STATE_DIR="${STATE_DIR:-/var/lib/oxidized-zabbix}"

# Auto-detect Oxidized service if omitted
if [[ -z "${OX_SERVICE}" ]]; then
  if systemctl list-unit-files oxidized.service --no-legend 2>/dev/null | grep -q "^oxidized\.service"; then
    OX_SERVICE="oxidized.service"
  else
    detected_unit="$(systemctl list-unit-files '*oxidized*.service' --no-legend 2>/dev/null | awk 'NR==1{print $1}')"
    OX_SERVICE="${detected_unit:-oxidized.service}"
  fi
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

# 1. Remove hook from Oxidized config and restart Oxidized BEFORE deleting the hook script
if [[ -n "${OX_CONFIG}" && -f "${OX_CONFIG}" ]]; then
  patcher="${SCRIPT_DIR}/scripts/oxidized-config-patch.py"
  if [[ -z "${SCRIPT_DIR}" || ! -f "${patcher}" ]]; then
    TMP_WORK_DIR="$(mktemp -d)"
    patcher="${TMP_WORK_DIR}/oxidized-config-patch.py"
    base_url="${REPO_RAW_URL:-https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/${REPO_REF}}"
    url="${base_url%/}/scripts/oxidized-config-patch.py"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${url}" -o "${patcher}"
    else
      python3 -c 'import sys,urllib.request; open(sys.argv[2],"wb").write(urllib.request.urlopen(sys.argv[1],timeout=30).read())' "${url}" "${patcher}"
    fi
  fi
  cp -a "${OX_CONFIG}" "${OX_CONFIG}.bak.uninstall.$(date +%Y%m%d%H%M%S)"
  python3 "${patcher}" remove "${OX_CONFIG}"
  systemctl restart "${OX_SERVICE}" 2>/dev/null || warn "Could not restart ${OX_SERVICE}"
fi

# 2. Remove Zabbix Agent 2 config, scripts, and env
rm -f /etc/zabbix/zabbix_agent2.d/userparameter_oxidized.conf /etc/zabbix/zabbix_agent2.d/oxidized.conf
rm -f /usr/local/bin/oxidized-zabbix-hook /usr/local/bin/oxidized-zabbix-collector
rm -rf /etc/oxidized-zabbix

# 3. Safely purge state directory if requested
if [[ "${PURGE_STATE}" -eq 1 ]]; then
  case "${STATE_DIR}" in
    ""|"/"|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/srv"|"/sys"|"/tmp"|"/usr"|"/var"|"/var/lib")
      die "Refusing to purge unsafe state directory path: '${STATE_DIR}'"
      ;;
  esac
  if [[ "${STATE_DIR}" != /* ]]; then
    die "State directory must be an absolute path: '${STATE_DIR}'"
  fi
  if [[ -d "${STATE_DIR}" ]]; then
    if [[ -d "${STATE_DIR}/nodes" || -f "${STATE_DIR}/.lock" || -f "${STATE_DIR}/cycle.json" ]]; then
      rm -rf "${STATE_DIR}"
      log "Removed state directory ${STATE_DIR}"
    else
      warn "Directory ${STATE_DIR} does not contain Oxidized state markers; skipping removal."
    fi
  fi
fi

systemctl restart zabbix-agent2.service 2>/dev/null || warn "Could not restart zabbix-agent2.service"

log "Uninstall complete."
