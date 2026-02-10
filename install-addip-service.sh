#!/usr/bin/env bash
set -euo pipefail

log() { echo "[*] $*"; }
err() { echo "[!] $*" >&2; }

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "Please run as root: curl -fsSL ... | sudo bash"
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

require_root

DEFAULT_IFACE="$(ip route | awk '/^default /{print $5; exit}' || true)"
DEFAULT_IFACE="${DEFAULT_IFACE:-eth0}"

echo "=== Add IP systemd service installer ==="

EXTRA_IP="$(prompt "Extra IP to add (e.g. 5.75.211.30 or 5.75.211.30/32): ")"
EXTRA_IP="${EXTRA_IP//[$'\r\n\t ']/}"  # trim whitespace

if ! valid_ipv4_or_cidr "$EXTRA_IP"; then
  err "Invalid IP format: '$EXTRA_IP'"
  exit 1
fi

if [[ "$EXTRA_IP" != */* ]]; then
  EXTRA_IP="${EXTRA_IP}/32"
  log "No CIDR provided. Using: $EXTRA_IP"
fi

IFACE="$(prompt "Network interface [${DEFAULT_IFACE}]: ")"
IFACE="${IFACE:-$DEFAULT_IFACE}"

if ! ip link show "$IFACE" >/dev/null 2>&1; then
  err "Interface '$IFACE' not found."
  exit 1
fi

SVC_NAME="$(prompt "Service name [add-extra-ip]: ")"
SVC_NAME="${SVC_NAME:-add-extra-ip}"
SVC_NAME="${SVC_NAME// /-}"
SVC_NAME="${SVC_NAME%.service}"

UNIT_PATH="/etc/systemd/system/${SVC_NAME}.service"

log "Creating service: ${UNIT_PATH}"

cat > "$UNIT_PATH" <<EOF
[Unit]
Description=Add extra IP (${EXTRA_IP}) on ${IFACE} after network online
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/ip addr add ${EXTRA_IP} dev ${IFACE}
RemainAfterExit=yes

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
echo "    ip addr show dev ${IFACE} | grep -F '${EXTRA_IP%/*}'"
echo "    journalctl -u ${SVC_NAME}.service -b --no-pager"
