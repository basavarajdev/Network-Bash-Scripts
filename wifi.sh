#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IFACE="${WIFI_IFACE:-wlx503eaaac7bc7}"
usage() {
    cat <<EOF
Usage: $0 [-i INTERFACE] COMMAND [ARGS]
Commands:
  status                    Show interface status and current link
  interfaces                List wireless interfaces
  channels                  List common Wi-Fi channels
  capture [CHANNEL] [SECS]  Capture packets to data/raw (requires tshark/root)
  analyze PCAP              Summarize captured packet protocols with tshark
  monitor on [CHANNEL]      Enable monitor mode
  monitor off               Restore managed mode
EOF
}
fail() { echo "Error: $*" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"; }
while [[ "${1:-}" == -i || "${1:-}" == --iface ]]; do
    [[ -n "${2:-}" ]] || fail 'Interface name required after -i'
    IFACE="$2"; shift 2
done
COMMAND="${1:-help}"; if [[ $# -gt 0 ]]; then shift; fi
case "$COMMAND" in
    help|-h|--help) usage ;;
    interfaces) require iw; iw dev | awk '/Interface/{print $2}' ;;
    status)
        require iw
        iw dev "$IFACE" info || fail "Wireless interface not found: $IFACE"
        iw dev "$IFACE" link || true
        ;;
    channels)
        printf '2.4 GHz: channels 1-13 (channel 14 is region-restricted)\n5 GHz: check regulatory/DFS support with iw list\n6 GHz: requires compatible hardware and regional support\n'
        ;;
    monitor)
        ACTION="${1:-}"
        [[ $EUID -eq 0 ]] || fail 'Monitor mode changes require root'
        require iw; require ip
        ip link set "$IFACE" down
        case "$ACTION" in
            on) iw dev "$IFACE" set type monitor; ip link set "$IFACE" up; iw dev "$IFACE" set channel "${2:-11}" ;;
            off) iw dev "$IFACE" set type managed; ip link set "$IFACE" up ;;
            *) usage >&2; exit 2 ;;
        esac
        ;;
    capture)
        [[ $EUID -eq 0 ]] || fail 'Capture requires root'
        require iw; require ip; require tshark
        CHANNEL="${1:-11}"; DURATION="${2:-0}"
        [[ "$CHANNEL" =~ ^[0-9]+$ && "$DURATION" =~ ^[0-9]+$ ]] || fail 'Channel and duration must be non-negative integers'
        OUTDIR="$SCRIPT_DIR/data/raw"; mkdir -p "$OUTDIR"
        OUT="$OUTDIR/monitor_ch${CHANNEL}_$(date +%Y-%m-%d_%H.%M.%S).pcap"
        TMP="$(mktemp --suffix=.pcap)"
        restore() {
            kill "$CAP_PID" 2>/dev/null || true
            wait "$CAP_PID" 2>/dev/null || true
            ip link set "$IFACE" down 2>/dev/null || true
            iw dev "$IFACE" set type managed 2>/dev/null || true
            ip link set "$IFACE" up 2>/dev/null || true
            [[ -s "$TMP" ]] && mv "$TMP" "$OUT" || rm -f "$TMP"
            echo "Capture saved to $OUT"
        }
        ip link set "$IFACE" down; iw dev "$IFACE" set type monitor
        ip link set "$IFACE" up; iw dev "$IFACE" set channel "$CHANNEL"
        if [[ "$DURATION" -gt 0 ]]; then tshark -i "$IFACE" -w "$TMP" -a "duration:$DURATION" -q &
        else tshark -i "$IFACE" -w "$TMP" -q & fi
        CAP_PID=$!; trap restore EXIT INT TERM
        wait "$CAP_PID" || true
        ;;
    analyze)
        PCAP="${1:-}"; [[ -f "$PCAP" ]] || fail 'Usage: wifi.sh analyze FILE.pcap'
        require tshark; tshark -r "$PCAP" -q -z io,phs
        ;;
    *) echo "Unknown command: $COMMAND" >&2; usage >&2; exit 2 ;;
esac