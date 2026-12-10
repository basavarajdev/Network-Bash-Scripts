#!/usr/bin/env bash
set -euo pipefail
INTERFACE="${1:-wlx503eaaac7bc7}"
CHANNEL="${2:-6}"
ACTION="${3:-enable}"
usage() { echo "Usage: $0 [INTERFACE] [CHANNEL] [enable|disable]"; }
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $EUID -eq 0 ]] || { echo 'Run as root' >&2; exit 1; }
ip link show "$INTERFACE" >/dev/null 2>&1 || { echo "Interface not found: $INTERFACE" >&2; exit 1; }
case "$ACTION" in
    enable)
        [[ "$CHANNEL" =~ ^[0-9]+$ ]] || { echo 'Channel must be a positive integer' >&2; exit 2; }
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
    *) usage >&2; exit 2 ;;
esac
iw dev "$INTERFACE" info