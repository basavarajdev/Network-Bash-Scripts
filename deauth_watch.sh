#!/usr/bin/env bash
set -euo pipefail
IFACE="${1:-wlx503eaaac7bc7}"
CHANNEL="${2:-6}"
LOG="${3:-deauth_watch_$(date +%Y%m%d_%H%M%S).log}"
usage() { echo "Usage: sudo $0 [INTERFACE] [CHANNEL] [LOGFILE]"; }
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $EUID -eq 0 ]] || { echo 'Run as root' >&2; exit 1; }
command -v tshark >/dev/null || { echo 'Install tshark first' >&2; exit 1; }
ip link show "$IFACE" >/dev/null 2>&1 || { echo "Interface not found: $IFACE" >&2; exit 1; }
[[ "$CHANNEL" =~ ^[0-9]+$ ]] || { echo 'Channel must be a positive integer' >&2; exit 2; }
ORIG_TYPE=$(iw dev "$IFACE" info | awk '/type/{print $2; exit}')
restore() {
    ip link set "$IFACE" down 2>/dev/null || true
    iw dev "$IFACE" set type "${ORIG_TYPE:-managed}" 2>/dev/null || true
    ip link set "$IFACE" up 2>/dev/null || true
}
trap restore EXIT INT TERM
ip link set "$IFACE" down
iw dev "$IFACE" set type monitor
ip link set "$IFACE" up
iw dev "$IFACE" set channel "$CHANNEL"
echo "Watching passively on $IFACE channel $CHANNEL; log: $LOG (Ctrl+C to stop)"
printf '# started %s iface=%s channel=%s\n' "$(date -Is)" "$IFACE" "$CHANNEL" >> "$LOG"
tshark -i "$IFACE" -l -n -Y 'wlan.fc.type_subtype==0x0c || wlan.fc.type_subtype==0x0a || wlan.fc.type_subtype==0x08' \
  -T fields -E separator='|' -e frame.time -e wlan.fc.type_subtype -e wlan.sa -e wlan.bssid -e wlan.ssid -e wlan.fixed.reason_code 2>/dev/null |
while IFS='|' read -r TIME SUBTYPE SRC BSSID SSID REASON; do
    case "$SUBTYPE" in
        0x0c) EVENT="DEAUTH src=${SRC:-?} bssid=${BSSID:-?} reason=${REASON:-?}" ;;
        0x0a) EVENT="DISASSOC src=${SRC:-?} bssid=${BSSID:-?} reason=${REASON:-?}" ;;
        0x08) [[ -n "$SSID" ]] || continue; EVENT="BEACON ssid=$SSID bssid=${BSSID:-?}" ;;
        *) continue ;;
    esac
    printf '%s %s\n' "$TIME" "$EVENT" | tee -a "$LOG"
done