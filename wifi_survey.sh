#!/usr/bin/env bash
set -euo pipefail
IFACE="${1:-${WIFI_IFACE:-wlx503eaaac7bc7}}"
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then echo "Usage: $0 [INTERFACE]"; exit 0; fi
command -v iw >/dev/null || { echo "Install iw first" >&2; exit 1; }
ip link show "$IFACE" >/dev/null 2>&1 || { echo "Interface not found: $IFACE" >&2; exit 1; }
SCAN=$(iw dev "$IFACE" scan 2>&1) || { echo "$SCAN" >&2; echo 'Scan may require root or an idle interface' >&2; exit 1; }
printf '%-18s %-28s %-8s %-10s %s\n' BSSID SSID CHANNEL SIGNAL SECURITY
awk '
function flush() {
  if (bssid == "") return
  if (freq >= 2412 && freq <= 2484) channel=int((freq-2407)/5); else channel=int((freq-5000)/5)
  printf "%-18s %-28s %-8s %-10s %s\n", bssid, (ssid==""?"<hidden>":ssid), channel, signal" dBm", security
}
/^BSS / { flush(); bssid=$2; sub(/\(.*/,"",bssid); ssid=""; freq=0; signal="?"; security="Open" }
/freq:/ { freq=$2 }
/signal:/ { signal=$2 }
/SSID:/ { sub(/^[ \t]*SSID: /,""); ssid=$0 }
/RSN:/ { security="WPA2/WPA3" }
/WPA:/ { if (security=="Open") security="WPA" }
/SAE/ { security="WPA3-SAE" }
/capability:.*Privacy/ { if (security=="Open") security="WEP/secured" }
END { flush() }
' <<< "$SCAN" | sort -k4,4nr