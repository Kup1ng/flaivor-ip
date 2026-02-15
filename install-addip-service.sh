#!/usr/bin/env bash
set -euo pipefail

log() { echo "[*] $*"; }
err() { echo "[!] $*" >&2; }

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "Please run as root (e.g. sudo bash install-addip-service.sh)"
    exit 1
  fi
}

# Read from terminal even when script stdin is a pipe
prompt() {
  local msg="$1"
  local var
  if [[ -t 0 ]]; then
    read -r -p "$msg" var
  else
    read -r -p "$msg" var </dev/tty
  fi
  printf '%s' "$var"
}

valid_ipv4_or_cidr() {
  local ip="$1"
  if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[1-2][0-9]|3[0-2]))?$ ]]; then
    return 1
  fi
  local base="${ip%%/*}"
  IFS='.' read -r o1 o2 o3 o4 <<<"$base"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    [[ "$o" -ge 0 && "$o" -le 255 ]] || return 1
  done
  return 0
}

# Parse comma-separated list -> newline list, trim spaces/tabs/newlines, drop empties
parse_ip_list() {
  local raw="$1"
  raw="${raw//[$'\r\n\t ']/}"   # remove whitespace
  raw="${raw%,}"               # strip trailing comma if any
  raw="${raw#,}"               # strip leading comma if any
  # turn commas into newlines
  printf '%s' "$raw" | tr ',' '\n' | awk 'NF'
}

require_root

DEFAULT_IFACE="$(ip route | awk '/^default /{print $5; exit}' || true)"
DEFAULT_IFACE="${DEFAULT_IFACE:-eth0}"

echo "=== Floating IP add/remove systemd service installer ==="

ACTION="$(prompt "Action [add/remove] (default: add): ")"
ACTION="${ACTION:-add}"
ACTION="${ACTION,,}"  # to lowercase

if [[ "$ACTION" != "add" && "$ACTION" != "remove" ]]; then
  err "Invalid action: '$ACTION' (use add or remove)"
  exit 1
fi

RAW_IPS="$(prompt "IP(s) (comma-separated) (e.g. 5.75.211.30,5.75.212.224/32): ")"
RAW_IPS="${RAW_IPS//[$'\r\n\t ']/}"

if [[ -z "$RAW_IPS" ]]; then
  err "No IPs provided."
  exit 1
fi

mapfile -t IPS < <(parse_ip_list "$RAW_IPS")

if [[ "${#IPS[@]}" -eq 0 ]]; then
  err "No valid IP entries found."
  exit 1
fi

# Validate + normalize CIDR
NORMALIZED_IPS=()
for ip in "${IPS[@]}"; do
  if ! valid_ipv4_or_cidr "$ip"; then
    err "Invalid IP format: '$ip'"
    exit 1
  fi

  if [[ "$ip" != */* ]]; then
    ip="${ip}/32"
  fi
  NORMALIZED_IPS+=("$ip")
done

IFACE="$(prompt "Network interface [${DEFAULT_IFACE}]: ")"
IFACE="${IFACE:-$DEFAULT_IFACE}"

if ! ip link show "$IFACE" >/dev/null 2>&1; then
  err "Interface '$IFACE' not found."
  exit 1
fi

DEFAULT_SVC_NAME="floating-ip-${ACTION}"
SVC_NAME="$(prompt "Service name [${DEFAULT_SVC_NAME}]: ")"
SVC_NAME="${SVC_NAME:-$DEFAULT_SVC_NAME}"
SVC_NAME="${SVC_NAME// /-}"
SVC_NAME="${SVC_NAME%.service}"

UNIT_PATH="/etc/systemd/system/${SVC_NAME}.service"

# Build IP list as a single space-separated string for the service loop
IP_LIST_STR="$(printf '%s ' "${NORMALIZED_IPS[@]}")"
IP_LIST_STR="${IP_LIST_STR% }"

log "Creating service: ${UNIT_PATH}"
log "Action: ${ACTION}"
log "Interface: ${IFACE}"
log "IPs:"
for ip in "${NORMALIZED_IPS[@]}"; do
  echo "    - $ip"
done

# For remove, RemainAfterExit should be 'no' (makes more sense), but keeping it harmless either way.
REMAIN="yes"
if [[ "$ACTION" == "remove" ]]; then
  REMAIN="no"
fi

cat > "$UNIT_PATH" <<EOF
[Unit]
Description=${ACTION^} floating IP(s) on ${IFACE}
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'set -euo pipefail; for ip in ${IP_LIST_STR}; do /usr/sbin/ip addr ${ACTION/add/add}/${ACTION/remove/del} "\$ip" dev ${IFACE}; done'
RemainAfterExit=${REMAIN}

[Install]
WantedBy=multi-user.target
EOF

log "Reloading systemd..."
systemctl daemon-reload

log "Enabling service on boot..."
systemctl enable "${SVC_NAME}.service"

log "Starting service now..."
systemctl start "${SVC_NAME}.service"

log "Done."
log "Verify:"
echo "    ip addr show dev ${IFACE}"
echo "    journalctl -u ${SVC_NAME}.service -b --no-pager"
