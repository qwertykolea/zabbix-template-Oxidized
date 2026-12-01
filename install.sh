#!/usr/bin/env bash
set -euo pipefail

# Automated installer for Oxidized -> Zabbix 7.4 monitoring (Ubuntu / Debian)
# Supports both local git checkout and standalone execution via:
#   curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash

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

STATE_DIR="/var/lib/oxidized-zabbix"
CONFIG_ENV_DIR="/etc/oxidized-zabbix"
BIN_DIR="/usr/local/bin"
ZBX_CONF_DIR="/etc/zabbix/zabbix_agent2.d"
ZBX_MAIN_CONF="/etc/zabbix/zabbix_agent2.conf"

OX_SERVICE=""
OX_USER=""
OX_CONFIG=""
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
   or: curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash -s -- [OPTIONS]

Options:
  --oxidized-config PATH   Path to Oxidized config file (auto-detected if omitted)
  --oxidized-user USER     System user running Oxidized (auto-detected if omitted)
  --service NAME           Systemd unit name for Oxidized (default: auto-detected)
  --state-dir PATH         State storage directory (default: /var/lib/oxidized-zabbix)
  --no-restart             Do not restart oxidized / zabbix-agent2 services
  --yes, -y                Non-interactive mode (accept auto-detected defaults)
  -h, --help               Show this help
EOF
}

fetch_file() {
  local rel_path="$1"
  local dest_path="$2"
  local url="${REPO_RAW_URL%/}/${rel_path}"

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
  if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook" && -f "${SCRIPT_DIR}/zabbix/oxidized.conf" ]]; then
    return 0
  fi

  TMP_WORK_DIR="$(mktemp -d)"
  SCRIPT_DIR="${TMP_WORK_DIR}"
  log "Downloading installer assets from ${REPO_RAW_URL}..."
  fetch_file "scripts/oxidized-zabbix-hook" "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook"
  fetch_file "scripts/oxidized-zabbix-collector" "${SCRIPT_DIR}/scripts/oxidized-zabbix-collector"
  fetch_file "scripts/oxidized-config-patch.py" "${SCRIPT_DIR}/scripts/oxidized-config-patch.py"
  fetch_file "zabbix/oxidized.conf" "${SCRIPT_DIR}/zabbix/oxidized.conf"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --oxidized-config) OX_CONFIG="$2"; shift 2 ;;
    --oxidized-user)   OX_USER="$2"; shift 2 ;;
    --service)         OX_SERVICE="$2"; shift 2 ;;
    --state-dir)       STATE_DIR="$2"; shift 2 ;;
    --no-restart)      NO_RESTART=1; shift ;;
    --yes|-y)          NON_INTERACTIVE=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 die "Unknown argument: $1" ;;
  esac
done

[[ "${EUID}" -eq 0 ]] || die "Please run as root (e.g. sudo ./install.sh)."

command -v python3 >/dev/null 2>&1 || die "python3 is required (install via: apt-get update && apt-get install -y python3)."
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
  svc_user="$(systemctl show -p User --value "${OX_SERVICE}" 2>/dev/null || true)"
  if [[ -n "${svc_user}" ]] && id "${svc_user}" >/dev/null 2>&1; then
    OX_USER="${svc_user}"
  elif id "oxidized" >/dev/null 2>&1; then
    OX_USER="oxidized"
  else
    OX_USER="root"
  fi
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
log "  State directory  : ${STATE_DIR}"
log "  Zabbix agent user: ${ZBX_USER}:${ZBX_GROUP}"

if [[ "${NON_INTERACTIVE}" -eq 0 ]]; then
  if [[ -t 0 ]]; then
    read -r -p "Proceed with installation? [Y/n] " reply
    reply="${reply:-Y}"
    [[ "${reply}" =~ ^[Yy]$ ]] || die "Aborted by user."
  elif (exec </dev/tty) 2>/dev/null; then
    read -r -p "Proceed with installation? [Y/n] " reply </dev/tty
    reply="${reply:-Y}"
    [[ "${reply}" =~ ^[Yy]$ ]] || die "Aborted by user."
  else
    log "No interactive TTY available; proceeding automatically."
  fi
fi

prepare_source_tree

# 1. Install hook and collector scripts
log "Installing hook and collector scripts into ${BIN_DIR}..."
install -m 0755 -o root -g root "${SCRIPT_DIR}/scripts/oxidized-zabbix-hook" "${BIN_DIR}/oxidized-zabbix-hook"
install -m 0755 -o root -g root "${SCRIPT_DIR}/scripts/oxidized-zabbix-collector" "${BIN_DIR}/oxidized-zabbix-collector"

# 2. Write config.env and prepare state directory
log "Preparing state directory ${STATE_DIR}..."
mkdir -p "${CONFIG_ENV_DIR}"
cat > "${CONFIG_ENV_DIR}/config.env" <<EOF
OXIDIZED_ZABBIX_STATE_DIR=${STATE_DIR}
EOF
chmod 0644 "${CONFIG_ENV_DIR}/config.env"

mkdir -p "${STATE_DIR}/nodes"
chown -R "${OX_USER}:${ZBX_GROUP}" "${STATE_DIR}"
chmod 2750 "${STATE_DIR}" "${STATE_DIR}/nodes"

# 3. Install Zabbix Agent 2 UserParameter
log "Installing Zabbix Agent 2 configuration in ${ZBX_CONF_DIR}/oxidized.conf..."
mkdir -p "${ZBX_CONF_DIR}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/zabbix/oxidized.conf" "${ZBX_CONF_DIR}/oxidized.conf"

if [[ -f "${ZBX_MAIN_CONF}" ]] && ! grep -Eq '^[[:space:]]*Include=.*/etc/zabbix/zabbix_agent2\.d' "${ZBX_MAIN_CONF}"; then
  warn "${ZBX_MAIN_CONF} does not appear to include ${ZBX_CONF_DIR}/*.conf. Appending Include line..."
  printf '\nInclude=%s/*.conf\n' "${ZBX_CONF_DIR}" >> "${ZBX_MAIN_CONF}"
fi

# 4. Patch Oxidized config safely with backup and Ruby YAML validation
BACKUP_PATH="${OX_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
cp -a "${OX_CONFIG}" "${BACKUP_PATH}"
log "Backed up Oxidized config to ${BACKUP_PATH}"

if ! python3 "${SCRIPT_DIR}/scripts/oxidized-config-patch.py" add "${OX_CONFIG}" --cmd "${BIN_DIR}/oxidized-zabbix-hook"; then
  cp -a "${BACKUP_PATH}" "${OX_CONFIG}"
  die "Failed to patch Oxidized config; restored backup."
fi

if command -v ruby >/dev/null 2>&1; then
  if ! ruby -ryaml -e '
    path = ARGV[0]
    YAML.respond_to?(:unsafe_load_file) ? YAML.unsafe_load_file(path) : YAML.load_file(path)
  ' "${OX_CONFIG}" >/dev/null 2>&1; then
    cp -a "${BACKUP_PATH}" "${OX_CONFIG}"
    die "Oxidized config failed Ruby YAML syntax validation after patching; restored backup."
  fi
  log "Verified Oxidized config YAML syntax with Ruby."
fi

# 5. Verify collector runs cleanly as zabbix user
log "Testing collector output as user '${ZBX_USER}'..."
collector_out="$(su -s /bin/sh "${ZBX_USER}" -c "${BIN_DIR}/oxidized-zabbix-collector")"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert "summary" in d and "nodes" in d' "${collector_out}" \
  || die "Collector test failed to produce valid JSON."

# 6. Restart services
if [[ "${NO_RESTART}" -eq 0 ]]; then
  log "Restarting ${ZBX_AGENT_SERVICE}..."
  systemctl restart "${ZBX_AGENT_SERVICE}"
  systemctl is-active --quiet "${ZBX_AGENT_SERVICE}" || die "${ZBX_AGENT_SERVICE} failed to start!"

  if command -v zabbix_agent2 >/dev/null 2>&1; then
    log "Verifying zabbix_agent2 -t oxidized.status..."
    zabbix_agent2 -t oxidized.status >/dev/null || warn "zabbix_agent2 -t oxidized.status returned non-zero."
  fi

  if systemctl list-unit-files "${OX_SERVICE}" --no-legend 2>/dev/null | grep -q "${OX_SERVICE%%.service}"; then
    log "Restarting ${OX_SERVICE}..."
    systemctl restart "${OX_SERVICE}"
    systemctl is-active --quiet "${OX_SERVICE}" || die "${OX_SERVICE} failed to start! Check journalctl -u ${OX_SERVICE}"
  else
    warn "Systemd service ${OX_SERVICE} not found; please restart Oxidized manually so it reloads config."
  fi
else
  log "Skipping service restarts (--no-restart specified)."
fi

log "Next step: import zabbix/template_oxidized_zabbix74.yaml in Zabbix UI (Data collection -> Templates -> Import)"
log "and link 'Oxidized by Zabbix agent 2' to this Linux host."
if [[ "${OX_SERVICE}" != "oxidized.service" ]]; then
  log "Note: set host macro {\$OXIDIZED.SERVICE.NAME} = ${OX_SERVICE} on the host in Zabbix."
fi
log "Installation complete!"
