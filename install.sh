#!/usr/bin/env bash
set -euo pipefail

# Automated installer for Oxidized -> Zabbix monitoring (Ubuntu / Debian)
# Supports both local git checkout and standalone execution via:
#   curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash

REPO_REF="${OXIDIZED_ZABBIX_REF:-main}"
REPO_RAW_URL="${OXIDIZED_ZABBIX_REPO_URL:-}"

SRC_ENTRY="${BASH_SOURCE[0]:-}"
if [[ -n "${SRC_ENTRY}" && -f "${SRC_ENTRY}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${SRC_ENTRY}")" && pwd)"
else
  SCRIPT_DIR=""
fi

TMP_WORK_DIR=""
BACKUP_PATH=""
OX_CONFIG=""
OX_SERVICE=""
ROLLBACK_ARMED=0

cleanup() {
  if [[ -n "${TMP_WORK_DIR}" && -d "${TMP_WORK_DIR}" ]]; then
    rm -rf "${TMP_WORK_DIR}"
  fi
}

rollback_on_error() {
  local exit_code=$?
  if [[ "${ROLLBACK_ARMED}" -eq 1 && -n "${BACKUP_PATH}" && -f "${BACKUP_PATH}" && -n "${OX_CONFIG}" ]]; then
    warn "Installation failed; restoring Oxidized config backup ${BACKUP_PATH}..."
    cp -a "${BACKUP_PATH}" "${OX_CONFIG}" || true
  fi
  cleanup
  exit "${exit_code}"
}

trap cleanup EXIT
trap rollback_on_error ERR

STATE_DIR="/var/lib/oxidized-zabbix"
CONFIG_ENV_DIR="/etc/oxidized-zabbix"
BIN_DIR="/usr/local/bin"
ZBX_CONF_DIR="/etc/zabbix/zabbix_agent2.d"
ZBX_MAIN_CONF="/etc/zabbix/zabbix_agent2.conf"

OX_USER=""
ZBX_USER="zabbix"
ZBX_GROUP="zabbix"
ZBX_AGENT_SERVICE="zabbix-agent2.service"
NON_INTERACTIVE=0
NO_RESTART=0

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERR ] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]
   or: curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash

Options:
  --oxidized-config PATH   Path to Oxidized config file (auto-detected if omitted)
  --oxidized-user USER     System user running Oxidized (auto-detected if omitted)
  --service NAME           Systemd unit name for Oxidized (default: auto-detected)
  --state-dir PATH         State storage directory (default: /var/lib/oxidized-zabbix)
  --ref REF                Git tag or branch for standalone download (default: main)
  --no-restart             Do not restart oxidized / zabbix-agent2 services
  --yes, -y                Non-interactive mode (accept auto-detected defaults)
  -h, --help               Show this help
EOF
}

fetch_file() {
  local rel_path="$1"
  local dest_path="$2"
  local base_url="${REPO_RAW_URL:-https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/${REPO_REF}}"
  local url="${base_url%/}/${rel_path}"

  mkdir -p "$(dirname "${dest_path}")"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${url}" -o "${dest_path}"
  else
    python3 -c '
import sys, urllib.request
with urllib.request.urlopen(sys.argv[1], timeout=30) as resp:
    data = resp.read()
with open(sys.argv[2], "wb") as fh:
    fh.write(data)
' "${url}" "${dest_path}"
  fi
}

prepare_source_tree() {
  if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook" && -f "${SCRIPT_DIR}/zabbix/userparameter_oxidized.conf" ]]; then
    return 0
  fi

  local base_url="${REPO_RAW_URL:-https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/${REPO_REF}}"
  TMP_WORK_DIR="$(mktemp -d)"
  SCRIPT_DIR="${TMP_WORK_DIR}"
  log "Downloading installer assets from ${base_url}..."
  fetch_file "scripts/oxidized-zabbix-hook" "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook"
  fetch_file "scripts/oxidized-zabbix-collector" "${SCRIPT_DIR}/scripts/oxidized-zabbix-collector"
  fetch_file "scripts/oxidized-config-patch.py" "${SCRIPT_DIR}/scripts/oxidized-config-patch.py"
  fetch_file "zabbix/userparameter_oxidized.conf" "${SCRIPT_DIR}/zabbix/userparameter_oxidized.conf"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --oxidized-config) OX_CONFIG="$2"; shift 2 ;;
    --oxidized-user)   OX_USER="$2"; shift 2 ;;
    --service)         OX_SERVICE="$2"; shift 2 ;;
    --state-dir)       STATE_DIR="$2"; shift 2 ;;
    --ref)             REPO_REF="$2"; shift 2 ;;
    --no-restart)      NO_RESTART=1; shift ;;
    --yes|-y)          NON_INTERACTIVE=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 die "Unknown argument: $1" ;;
  esac
done

[[ "${EUID}" -eq 0 ]] || die "Please run as root (e.g. sudo ./install.sh)."

command -v python3 >/dev/null 2>&1 || die "python3 is required (install via: apt-get update && apt-get install -y python3)."
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' || die "Python >= 3.8 is required."
command -v systemctl >/dev/null 2>&1 || die "systemd/systemctl is required."

# Detect Zabbix Agent 2 user, group, and service
if ! id "${ZBX_USER}" >/dev/null 2>&1; then
  die "System user '${ZBX_USER}' not found. Is zabbix-agent2 installed?"
fi
ZBX_GROUP="$(id -gn "${ZBX_USER}")"

if ! systemctl list-unit-files "${ZBX_AGENT_SERVICE}" --no-legend 2>/dev/null | grep -q "zabbix-agent2"; then
  warn "Unit ${ZBX_AGENT_SERVICE} not found via systemctl list-unit-files; continuing anyway."
fi

# Detect Oxidized systemd service
if [[ -z "${OX_SERVICE}" ]]; then
  if systemctl list-unit-files oxidized.service --no-legend 2>/dev/null | grep -q "^oxidized\.service"; then
    OX_SERVICE="oxidized.service"
  else
    detected_unit="$(systemctl list-unit-files '*oxidized*.service' --no-legend 2>/dev/null | awk 'NR==1{print $1}')"
    OX_SERVICE="${detected_unit:-oxidized.service}"
  fi
fi

# Detect Oxidized user
if [[ -z "${OX_USER}" ]]; then
  if systemctl cat "${OX_SERVICE}" >/dev/null 2>&1; then
    svc_user="$(systemctl show -p User --value "${OX_SERVICE}" 2>/dev/null || true)"
    if [[ -n "${svc_user}" ]] && id "${svc_user}" >/dev/null 2>&1; then
      OX_USER="${svc_user}"
    else
      # Empty User= in a systemd unit means the service runs as root.
      OX_USER="root"
    fi
  elif id "oxidized" >/dev/null 2>&1; then
    OX_USER="oxidized"
  else
    OX_USER="root"
  fi
fi

# Detect Oxidized binary for version reporting
OX_BIN=""
exec_start_raw="$(systemctl show -p ExecStart --value "${OX_SERVICE}" 2>/dev/null || true)"
if [[ "${exec_start_raw}" =~ path=([^[:space:]\;]+) ]]; then
  OX_BIN="${BASH_REMATCH[1]}"
fi
if [[ -z "${OX_BIN}" || ! -x "${OX_BIN}" ]]; then
  OX_BIN="$(command -v oxidized 2>/dev/null || true)"
fi

# Detect Oxidized config path
if [[ -z "${OX_CONFIG}" ]]; then
  svc_env="$(systemctl show -p Environment --value "${OX_SERVICE}" 2>/dev/null || true)"
  ox_home_env=""
  for token in ${svc_env}; do
    if [[ "${token}" == OXIDIZED_HOME=* ]]; then
      ox_home_env="${token#OXIDIZED_HOME=}"
      ox_home_env="${ox_home_env%\"}"
      ox_home_env="${ox_home_env#\"}"
    fi
  done

  ox_user_home="$(getent passwd "${OX_USER}" | cut -d: -f6 || echo "/home/${OX_USER}")"
  candidates=()
  [[ -n "${ox_home_env}" ]] && candidates+=("${ox_home_env}/config")
  candidates+=(
    "${ox_user_home}/.config/oxidized/config"
    "/etc/oxidized/config"
    "/root/.config/oxidized/config"
  )
  for c in "${candidates[@]}"; do
    if [[ -f "${c}" ]]; then
      OX_CONFIG="${c}"
      break
    fi
  done
fi

[[ -n "${OX_CONFIG}" && -f "${OX_CONFIG}" ]] || die "Could not locate Oxidized config file. Pass --oxidized-config /path/to/config"

log "Detected configuration:"
log "  Oxidized service : ${OX_SERVICE}"
log "  Oxidized user    : ${OX_USER}"
log "  Oxidized config  : ${OX_CONFIG}"
log "  Oxidized binary  : ${OX_BIN:-auto}"
log "  State directory  : ${STATE_DIR}"
log "  Zabbix agent user: ${ZBX_USER}:${ZBX_GROUP}"

if [[ "${NON_INTERACTIVE}" -eq 0 && -t 0 ]]; then
  read -r -p "Proceed with installation? [Y/n] " reply
  reply="${reply:-Y}"
  [[ "${reply}" =~ ^[Yy]$ ]] || die "Aborted by user."
fi

prepare_source_tree

# 1. Install hook and collector scripts
log "Installing hook and collector scripts into ${BIN_DIR}..."
install -m 0755 -o root -g root "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook" "${BIN_DIR}/oxidized-zabbix-hook"
install -m 0755 -o root -g root "${SCRIPT_DIR}/scripts/oxidized-zabbix-collector" "${BIN_DIR}/oxidized-zabbix-collector"

# 2. Write config.env and prepare state directory
log "Preparing state directory ${STATE_DIR}..."
mkdir -p "${CONFIG_ENV_DIR}"
{
  printf 'OXIDIZED_ZABBIX_STATE_DIR=%s\n' "${STATE_DIR}"
  printf 'OXIDIZED_ZABBIX_STALE_CYCLES=3\n'
  if [[ -n "${OX_BIN}" ]]; then
    printf 'OXIDIZED_BIN=%s\n' "${OX_BIN}"
  fi
} > "${CONFIG_ENV_DIR}/config.env"
chmod 0644 "${CONFIG_ENV_DIR}/config.env"

mkdir -p "${STATE_DIR}/nodes"
chown -R "${OX_USER}:${ZBX_GROUP}" "${STATE_DIR}"
chmod 2750 "${STATE_DIR}" "${STATE_DIR}/nodes"

# 3. Install Zabbix Agent 2 UserParameters (and remove legacy filename if present)
log "Installing Zabbix Agent 2 configuration in ${ZBX_CONF_DIR}/userparameter_oxidized.conf..."
mkdir -p "${ZBX_CONF_DIR}"
rm -f "${ZBX_CONF_DIR}/oxidized.conf"
install -m 0644 -o root -g root "${SCRIPT_DIR}/zabbix/userparameter_oxidized.conf" "${ZBX_CONF_DIR}/userparameter_oxidized.conf"

if [[ -f "${ZBX_MAIN_CONF}" ]] && ! grep -Eq '^[[:space:]]*Include=/etc/zabbix/zabbix_agent2\.d/\*\.conf([[:space:]]|$)' "${ZBX_MAIN_CONF}"; then
  warn "${ZBX_MAIN_CONF} does not appear to include ${ZBX_CONF_DIR}/*.conf. Appending Include line..."
  printf '\nInclude=%s/*.conf\n' "${ZBX_CONF_DIR}" >> "${ZBX_MAIN_CONF}"
fi

# 4. Patch Oxidized config safely with backup and Ruby YAML validation
BACKUP_PATH="${OX_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
cp -a "${OX_CONFIG}" "${BACKUP_PATH}"
ROLLBACK_ARMED=1
log "Backed up Oxidized config to ${BACKUP_PATH}"

python3 "${SCRIPT_DIR}/scripts/oxidized-config-patch.py" add "${OX_CONFIG}" --cmd "${BIN_DIR}/oxidized-zabbix-hook"

if command -v ruby >/dev/null 2>&1; then
  ruby -ryaml -e '
    path = ARGV[0]
    YAML.respond_to?(:unsafe_load_file) ? YAML.unsafe_load_file(path) : YAML.load_file(path)
  ' "${OX_CONFIG}" >/dev/null 2>&1 || die "Oxidized config failed Ruby YAML syntax validation after patching."
  log "Verified Oxidized config YAML syntax with Ruby."
fi

# 5. Seed version cache as Oxidized user and verify collector runs cleanly as zabbix user
log "Caching Oxidized version metadata as user '${OX_USER}'..."
su -s /bin/sh "${OX_USER}" -c "${BIN_DIR}/oxidized-zabbix-hook --refresh-versions" || warn "Could not pre-seed Oxidized version cache."

log "Testing collector output as user '${ZBX_USER}'..."
su -s /bin/sh "${ZBX_USER}" -c "${BIN_DIR}/oxidized-zabbix-collector" \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "summary" in d and "nodes" in d'

# 6. Restart services
if [[ "${NO_RESTART}" -eq 0 ]]; then
  log "Restarting ${ZBX_AGENT_SERVICE}..."
  systemctl restart "${ZBX_AGENT_SERVICE}"
  systemctl is-active --quiet "${ZBX_AGENT_SERVICE}" || die "${ZBX_AGENT_SERVICE} failed to start!"

  if command -v zabbix_agent2 >/dev/null 2>&1; then
    log "Verifying zabbix_agent2 -t oxidized.status..."
    zabbix_agent2 -t oxidized.status >/dev/null || warn "zabbix_agent2 -t oxidized.status returned non-zero."
  fi

  if systemctl list-unit-files "${OX_SERVICE}" --no-legend 2>/dev/null | grep -q "^${OX_SERVICE}[[:space:]]"; then
    log "Restarting ${OX_SERVICE}..."
    systemctl restart "${OX_SERVICE}"
    systemctl is-active --quiet "${OX_SERVICE}" || die "${OX_SERVICE} failed to start! Check journalctl -u ${OX_SERVICE}"
  else
    warn "Systemd service ${OX_SERVICE} not found; please restart Oxidized manually so it reloads config."
  fi
else
  log "Skipping service restarts (--no-restart specified)."
fi

ROLLBACK_ARMED=0

log "Next step: import zabbix/template_oxidized.yaml in Zabbix UI (Data collection -> Templates -> Import)"
log "and link 'Oxidized by Zabbix agent 2' to this Linux host (supports Zabbix 7.0, 7.4, 8.0, 8.2)."
if [[ "${OX_SERVICE}" != "oxidized.service" ]]; then
  log "Note: set host macro {\$OXIDIZED.SERVICE.NAME} = ${OX_SERVICE} on the host in Zabbix."
fi
log "Installation complete!"
