#!/usr/bin/env bash
# ARP/neighbor health: duplicate IP, gateway MAC stability, suspicious neighbor entries.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [INTERFACE]
Layer-2 sanity checks on the local segment:
  * duplicate IP address (arping -D; needs root and arping)
  * gateway MAC stability against a saved state file (flags ARP spoofing or a
    replaced gateway)
  * neighbor-table anomalies: unresolved entries, and the gateway MAC answering
    for other IPs (proxy ARP, or an attacker impersonating the gateway)
Options:
  --state FILE   Where to remember the gateway MAC
                 (default: \${XDG_STATE_HOME:-~/.local/state}/network-bash-scripts/gateway-<iface>)
  --no-state     Do not read or write the state file
  --json         Machine-readable output
Findings are hints: a changed gateway MAC is normal after replacing a router.
Exit: 0 ok, 1 warnings, 2 failures.
EOF
}

STATE=''; USE_STATE=1; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --state) STATE="${2:-}"; shift ;;
        --no-state) USE_STATE=0 ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
IFACE="${POS[0]:-}"; [[ -n "$IFACE" ]] || IFACE=$(default_iface)
[[ -n "$IFACE" ]] || die "$EX_USAGE" 'Cannot determine interface; specify one'
require_iface "$IFACE"
[[ -n "$STATE" ]] || STATE="${XDG_STATE_HOME:-$HOME/.local/state}/network-bash-scripts/gateway-$IFACE"

report_init "ARP/neighbor check on $IFACE"

# --- duplicate IP ------------------------------------------------------------
ADDR=$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}')
if [[ -z "$ADDR" ]]; then add_check warn 'Duplicate IP' 'no IPv4 address on the interface'
elif ! have arping; then add_check info 'Duplicate IP' 'skipped (install arping)'
elif [[ $EUID -ne 0 ]]; then add_check info 'Duplicate IP' 'skipped (arping needs root; run with sudo)'
else
    # Two incompatible arping builds exist: Thomas Habets' (any reply to a 0.0.0.0-sourced probe means
    # a conflict; exit 0 = reply) and iputils' (-D, exit 0 = no conflict).
    if arping --help 2>&1 | grep -qi habets; then
        arping -q -0 -c 2 -w 3 -i "$IFACE" "$ADDR" >/dev/null 2>&1; RC=$?
        case "$RC" in 0) RC=conflict ;; 1) RC=clear ;; *) RC=error ;; esac
    else
        arping -D -q -c 2 -w 3 -I "$IFACE" "$ADDR" >/dev/null 2>&1; RC=$?
        case "$RC" in 0) RC=clear ;; 1) RC=conflict ;; *) RC=error ;; esac
    fi
    case "$RC" in
        clear) add_check pass 'Duplicate IP' "no other host claims $ADDR" ;;
        conflict) add_check fail 'Duplicate IP' "another host answers for $ADDR (address conflict)" ;;
        *) add_check warn 'Duplicate IP' 'arping failed; could not run the check' ;;
    esac
fi

# --- gateway MAC stability -----------------------------------------------------
GW=$(ip route show default dev "$IFACE" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}')
GWMAC=''
if [[ -n "$GW" ]]; then
    ping -c 1 -W 1 "$GW" >/dev/null 2>&1 || true
    GWMAC=$(ip neigh show "$GW" dev "$IFACE" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')
fi
if [[ -z "$GW" ]]; then add_check info 'Gateway MAC' 'no default gateway on this interface'
elif [[ -z "$GWMAC" ]]; then add_check warn 'Gateway MAC' "gateway $GW did not resolve in the neighbor table"
elif (( ! USE_STATE )); then add_check info 'Gateway MAC' "$GW is at $GWMAC"
elif [[ -f "$STATE" ]]; then
    read -r OLDGW OLDMAC < "$STATE"
    if [[ "$OLDGW" != "$GW" ]]; then
        add_check info 'Gateway MAC' "gateway changed from $OLDGW to $GW; baseline updated ($GWMAC)"
        printf '%s %s\n' "$GW" "$GWMAC" > "$STATE"
    elif [[ "$OLDMAC" == "$GWMAC" ]]; then add_check pass 'Gateway MAC' "$GW is still at $GWMAC"
    else add_check warn 'Gateway MAC' "$GW moved from $OLDMAC to $GWMAC (new router, failover, or ARP spoofing); delete $STATE once verified"; fi
else
    mkdir -p "$(dirname "$STATE")" && printf '%s %s\n' "$GW" "$GWMAC" > "$STATE"
    add_check info 'Gateway MAC' "$GW is at $GWMAC (baseline saved to $STATE)"
fi

# --- neighbor table anomalies ------------------------------------------------------
NEIGH=$(ip neigh show dev "$IFACE" 2>/dev/null)
BAD=$(grep -cE 'FAILED|INCOMPLETE' <<< "$NEIGH")
if (( BAD > 0 )); then add_check warn 'Unresolved neighbors' "$BAD entries are FAILED/INCOMPLETE (hosts gone, or Wi-Fi client isolation)"; fi
if [[ -n "$GWMAC" ]]; then
    OTHERS=$(awk -v gw="$GW" -v mac="$GWMAC" '{ip=$1; for(i=1;i<NF;i++) if($i=="lladdr" && tolower($(i+1))==mac && ip!=gw && ip !~ /:/) print ip}' <<< "$NEIGH" | paste -sd' ' -)
    if [[ -n "$OTHERS" ]]; then add_check warn 'Gateway MAC reuse' "gateway MAC also answers for: $OTHERS (proxy ARP, or a host impersonating the gateway)"
    else add_check pass 'Gateway MAC reuse' 'gateway MAC is not claimed by other IPs'; fi
fi
DUPS=$(awk '{ip=$1; for(i=1;i<NF;i++) if($i=="lladdr" && ip !~ /:/) n[tolower($(i+1))]++} END{for (m in n) if (n[m]>1) c++; print c+0}' <<< "$NEIGH")
(( DUPS > 0 )) && add_check info 'Shared MACs' "$DUPS MAC address(es) appear under several IPs (VMs, containers, routers or proxy ARP)"
add_check info 'Neighbors' "$(grep -c . <<< "$NEIGH") entries in the neighbor table"

report_finish
