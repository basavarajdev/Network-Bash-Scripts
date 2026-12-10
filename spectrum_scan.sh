#!/usr/bin/env bash
set -euo pipefail
IFACE="${1:-wlx503eaaac7bc7}"
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then echo "Usage: $0 [INTERFACE]"; exit 0; fi
command -v iw >/dev/null || { echo 'Install iw first' >&2; exit 1; }
ip link show "$IFACE" >/dev/null 2>&1 || { echo "Interface not found: $IFACE" >&2; exit 1; }
printf 'Survey data for %s (adapter/driver dependent; not a spectrum analyzer)\n' "$IFACE"
iw dev "$IFACE" survey dump | awk '
/Survey data from/ { if (freq!="") printrow(); freq=""; noise="n/a"; active="n/a"; busy="n/a"; used="" }
/frequency:/ { freq=$2; if ($0 ~ /in use/) used="*" }
/noise:/ { noise=$2 }
/channel active time:/ { active=$4 }
/channel busy time:/ { busy=$4 }
function printrow(){ printf "%-12s %-12s %-16s %-16s %s\n",freq" MHz",noise" dBm",active" ms",busy" ms",used }
END { if(freq!="") printrow() }
'