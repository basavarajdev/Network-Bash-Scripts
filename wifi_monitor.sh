#!/usr/bin/env bash
# Switch a wireless interface between monitor and managed mode.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [INTERFACE] [CHANNEL] [enable|disable]
INTERFACE defaults to \$WIFI_IFACE or the first wireless interface; CHANNEL to 6.
EOF
}
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi

INTERFACE=$(resolve_wifi_iface "${1:-}")
CHANNEL="${2:-6}"
ACTION="${3:-enable}"
require_root
require_iface "$INTERFACE"
case "$ACTION" in
    enable)
        is_pos_int "$CHANNEL" || die "$EX_USAGE" 'Channel must be a positive integer'
        ip link set "$INTERFACE" down
        iw dev "$INTERFACE" set type monitor
        ip link set "$INTERFACE" up
        iw dev "$INTERFACE" set channel "$CHANNEL" || echo "Could not set channel $CHANNEL" >&2
        ;;
    disable)
        ip link set "$INTERFACE" down
        iw dev "$INTERFACE" set type managed
        ip link set "$INTERFACE" up
        ;;
    *) usage >&2; exit "$EX_USAGE" ;;
esac
iw dev "$INTERFACE" info
