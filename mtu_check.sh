#!/usr/bin/env bash
# Path-MTU discovery with DF-bit pings, plus black-hole detection.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] HOST
Finds the largest IPv4 packet that reaches HOST without fragmentation (ping with
the DF bit, binary search) and compares it with the interface MTU. A path MTU
below the interface MTU means a tunnel/PPPoE hop; if oversize packets vanish
silently (no ICMP 'fragmentation needed'), TCP can stall on large transfers.
Options:
  --json   Machine-readable output
Exit: 0 ok, 1 warnings, 2 failures (host unreachable).
EOF
}

POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
HOST="${POS[0]:-}"; [[ -n "$HOST" ]] || { usage >&2; exit "$EX_USAGE"; }

# probe SIZE: sets PROBE_OUT; returns 0 when a DF packet with SIZE payload bytes gets a reply
probe() { PROBE_OUT=$(ping -M 'do' -s "$1" -c 1 -W 1 "$HOST" 2>&1); }

IFACE=$(ip -o route get "$HOST" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
IFMTU=1500
[[ -n "$IFACE" ]] && IFMTU=$(ip -o link show "$IFACE" 2>/dev/null | sed -n 's/.* mtu \([0-9]*\).*/\1/p')
: "${IFMTU:=1500}"
(( IFMTU > 9216 )) && IFMTU=9216

report_init "Path MTU to $HOST"
if ! probe 56; then add_check fail 'Reachability' "$HOST does not answer ICMP echo (cannot measure path MTU)"; report_finish; fi

LO=56; HI=$((IFMTU-28))
if probe "$HI"; then LO=$HI
else
    LAST_FAIL_OUT="$PROBE_OUT"
    while (( HI - LO > 1 )); do
        MID=$(( (LO+HI)/2 ))
        if probe "$MID"; then LO=$MID; else HI=$MID; LAST_FAIL_OUT="$PROBE_OUT"; fi
    done
fi
PMTU=$((LO+28))
set_metric path_mtu "$PMTU"; set_metric interface_mtu "$IFMTU"

if (( PMTU >= IFMTU )); then add_check pass 'Path MTU' "$PMTU bytes (interface ${IFACE:-?} MTU $IFMTU): no fragmentation on the path"
else
    HINT=''
    case "$PMTU" in 1492) HINT=' (typical of PPPoE)' ;; 14[0-9][0-9]) HINT=' (typical of a VPN/tunnel)' ;; esac
    add_check warn 'Path MTU' "$PMTU bytes, below the interface MTU of $IFMTU$HINT; lower the MTU/MSS on affected clients or fix the tunnel"
    if ! grep -qiE 'frag needed|message too long|mtu=' <<< "${LAST_FAIL_OUT:-}"; then
        add_check warn 'PMTU black hole' "oversize packets are dropped silently (no ICMP 'fragmentation needed' returned); large TCP transfers may hang. Consider MSS clamping."
    else add_check pass 'PMTU black hole' "the path reports 'fragmentation needed', so PMTU discovery works"; fi
fi

report_finish
