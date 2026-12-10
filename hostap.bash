#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${HOSTAPD_CONFIG:-$SCRIPT_DIR/hostapd_wpa3_ft_clean.conf}"
HOSTAPD_BIN="${HOSTAPD_BIN:-$(command -v hostapd || true)}"
INTERFACE="${1:-}"
TEMP_CONFIG="$(mktemp)"
cleanup() { rm -f "$TEMP_CONFIG"; }
trap cleanup EXIT
usage() { printf 'Usage: %s [INTERFACE]\n' "$0"; }
if [[ "${INTERFACE:-}" == -h || "${INTERFACE:-}" == --help ]]; then usage; exit 0; fi
if [[ -z "$INTERFACE" ]]; then iw dev | awk '/Interface/{print $2}'; read -r -p 'Wireless interface: ' INTERFACE; fi
[[ -n "$INTERFACE" ]] || { echo 'Interface is required' >&2; exit 2; }
ip link show "$INTERFACE" >/dev/null 2>&1 || { echo "Interface not found: $INTERFACE" >&2; exit 1; }
[[ -f "$CONFIG_FILE" ]] || { echo "Config not found: $CONFIG_FILE" >&2; exit 1; }
[[ -n "$HOSTAPD_BIN" ]] || { echo 'hostapd not found; install hostapd or set HOSTAPD_BIN' >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo 'Run with sudo to configure an access point' >&2; exit 1; }
sed "s|^interface=.*|interface=$INTERFACE|" "$CONFIG_FILE" > "$TEMP_CONFIG"
echo "Starting hostapd on $INTERFACE using $CONFIG_FILE"
"$HOSTAPD_BIN" "$TEMP_CONFIG"