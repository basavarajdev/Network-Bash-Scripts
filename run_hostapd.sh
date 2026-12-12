#!/usr/bin/env bash
# Run hostapd on a wireless interface using a config template.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
    echo "Usage: $0 [INTERFACE] [CONFIG_FILE]"
    echo "INTERFACE defaults to \$WIFI_IFACE or the first wireless interface; CONFIG_FILE to hostapd.conf."
    exit 0
fi

INTERFACE=$(resolve_wifi_iface "${1:-}")
CONFIG_FILE="${2:-hostapd.conf}"
TEMP_CONFIG="$(mktemp)"
trap 'rm -f "$TEMP_CONFIG"' EXIT
require_root
require_iface "$INTERFACE"
[[ -f "$CONFIG_FILE" ]] || die "$EX_UNAVAIL" "Config not found: $CONFIG_FILE"
need hostapd
sed "s|^interface=.*|interface=$INTERFACE|" "$CONFIG_FILE" > "$TEMP_CONFIG"
ip link set "$INTERFACE" down || true
iw dev "$INTERFACE" set type __ap__
ip link set "$INTERFACE" up
hostapd "$TEMP_CONFIG"
