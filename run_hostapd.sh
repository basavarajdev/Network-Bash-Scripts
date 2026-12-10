#!/usr/bin/env bash
set -euo pipefail
INTERFACE="${1:-wlx503eaaac7bc7}"
CONFIG_FILE="${2:-hostapd.conf}"
TEMP_CONFIG="$(mktemp)"
trap 'rm -f "$TEMP_CONFIG"' EXIT
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then echo "Usage: $0 [INTERFACE] [CONFIG_FILE]"; exit 0; fi
[[ $EUID -eq 0 ]] || { echo 'This script must be run as root' >&2; exit 1; }
ip link show "$INTERFACE" >/dev/null 2>&1 || { echo "Interface not found: $INTERFACE" >&2; exit 1; }
[[ -f "$CONFIG_FILE" ]] || { echo "Config not found: $CONFIG_FILE" >&2; exit 1; }
command -v hostapd >/dev/null || { echo 'hostapd not found' >&2; exit 1; }
sed "s|^interface=.*|interface=$INTERFACE|" "$CONFIG_FILE" > "$TEMP_CONFIG"
ip link set "$INTERFACE" down || true
iw dev "$INTERFACE" set type __ap__
ip link set "$INTERFACE" up
hostapd "$TEMP_CONFIG"