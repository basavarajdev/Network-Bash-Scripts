#!/usr/bin/env bash
# Layered local network health check: link, IP, gateway, IPv6, DNS, internet reachability.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [INTERFACE] [--json]
Checks link state, IPv4/IPv6, gateway reachability, NIC error counters, DNS
latency and internet reachability (loss/RTT/jitter), plus Wi-Fi signal when the
interface is wireless. Exit: 0 ok, 1 warnings, 2 failures.
EOF
}

extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
IFACE="${1:-}"
[[ -n "$IFACE" ]] || IFACE=$(default_iface)
[[ -n "$IFACE" ]] || die "$EX_USAGE" 'Cannot determine interface; specify one'

report_init "Network diagnostics for $IFACE"

# --- L1/L2: link -------------------------------------------------------------
if ip link show "$IFACE" >/dev/null 2>&1; then
    STATE=$(ip -o link show "$IFACE" | sed -n 's/.* state \([A-Z]*\).*/\1/p')
    MTU=$(ip -o link show "$IFACE" | sed -n 's/.* mtu \([0-9]*\).*/\1/p')
    case "$STATE" in
        UP) add_check pass 'Link' "$IFACE is up (MTU ${MTU:-?})" ;;
        UNKNOWN) add_check warn 'Link' "$IFACE state UNKNOWN (normal for tunnels/virtual interfaces)" ;;
        *) add_check fail 'Link' "$IFACE state is ${STATE:-unknown}" ;;
    esac
    [[ -n "${MTU:-}" ]] && set_metric mtu "$MTU"

    read -r RX_ERR RX_DROP TX_ERR TX_DROP < <(ip -s link show dev "$IFACE" 2>/dev/null | awk '
        /RX:/ {m="rx"; next} /TX:/ {m="tx"; next}
        m!="" && NF>=4 {e[m]=$3; d[m]=$4; m=""}
        END {printf "%d %d %d %d\n", e["rx"], d["rx"], e["tx"], d["tx"]}')
    if (( ${RX_ERR:-0} + ${TX_ERR:-0} > 0 )); then
        add_check warn 'NIC counters' "errors rx=$RX_ERR tx=$TX_ERR (cumulative since boot; check cable/driver)"
    elif (( ${RX_DROP:-0} + ${TX_DROP:-0} > 0 )); then
        add_check info 'NIC counters' "drops rx=$RX_DROP tx=$TX_DROP (cumulative since boot)"
    else
        add_check pass 'NIC counters' 'no errors or drops'
    fi
else
    add_check fail 'Link' "Interface $IFACE not found"
fi

if have iw && iw dev "$IFACE" info >/dev/null 2>&1; then
    SIGNAL=$(iw dev "$IFACE" link 2>/dev/null | awk '/signal:/{print int($2); exit}')
    if [[ -z "$SIGNAL" ]]; then add_check info 'Wi-Fi' 'not associated'
    else
        if (( SIGNAL <= -80 )); then add_check fail 'Wi-Fi signal' "${SIGNAL} dBm (very weak)"
        elif (( SIGNAL <= -70 )); then add_check warn 'Wi-Fi signal' "${SIGNAL} dBm (weak)"
        else add_check pass 'Wi-Fi signal' "${SIGNAL} dBm"; fi
        set_metric wifi_signal_dbm "$SIGNAL"
    fi
fi

# --- L3: addressing and gateway ----------------------------------------------
ADDR=$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
if [[ -n "$ADDR" ]]; then
    case "$ADDR" in
        169.254.*) add_check warn 'IPv4' "link-local $ADDR (DHCP likely failed)" ;;
        *) add_check pass 'IPv4' "address $ADDR" ;;
    esac
else add_check fail 'IPv4' 'no address assigned'; fi

GW=$(ip route show default dev "$IFACE" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}')
[[ -n "$GW" ]] || GW=$(default_gateway)
if [[ -n "$GW" ]]; then
    add_check pass 'Gateway' "default gateway $GW configured"
    if RTT=$(ping_rtt "$GW" 2); then
        add_check pass 'Gateway ping' "${RTT} ms"; set_metric gateway_rtt_ms "$RTT"
    else add_check warn 'Gateway ping' 'no reply (gateway may filter ICMP)'; fi
    GWMAC=$(ip neigh show "$GW" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print $(i+1); exit}}')
    [[ -n "$GWMAC" ]] && add_check info 'Gateway MAC' "$GWMAC"
else add_check fail 'Gateway' 'no default gateway configured'; fi

BADNEIGH=$(ip neigh show dev "$IFACE" 2>/dev/null | grep -cE 'FAILED|INCOMPLETE')
(( BADNEIGH > 0 )) && add_check warn 'Neighbors' "$BADNEIGH unresolved ARP/NDP entries"

# --- IPv6 (optional) -----------------------------------------------------------
V6=$(ip -o -6 addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4; exit}')
if [[ -n "$V6" ]]; then
    if ip -6 route show default 2>/dev/null | grep -q default; then
        if RTT6=$(ping_rtt 2606:4700:4700::1111 3 6); then add_check pass 'IPv6' "global $V6, internet reachable (${RTT6} ms)"
        else add_check warn 'IPv6' "global $V6 but no internet reachability over IPv6"; fi
    else add_check warn 'IPv6' "global $V6 but no IPv6 default route (check router advertisements)"; fi
else add_check info 'IPv6' 'no global IPv6 address (IPv4-only network)'; fi

# --- L7: DNS -----------------------------------------------------------------
DNS_OK=0; DNS_TOTAL=0; DNS_MS=()
for NAME in example.com cloudflare.com; do
    DNS_TOTAL=$((DNS_TOTAL+1))
    T0=$(date +%s%N)
    if getent ahosts "$NAME" >/dev/null 2>&1; then
        DNS_OK=$((DNS_OK+1)); DNS_MS+=($(( ($(date +%s%N)-T0)/1000000 )))
    fi
done
if (( DNS_OK == DNS_TOTAL )); then
    MAXMS=$(printf '%s\n' "${DNS_MS[@]}" | sort -n | tail -n1)
    if (( MAXMS > 500 )); then add_check warn 'DNS' "resolves, but slow (${MAXMS} ms)"
    else add_check pass 'DNS' "system resolver OK (max ${MAXMS} ms)"; fi
    set_metric dns_max_ms "$MAXMS"
elif (( DNS_OK > 0 )); then add_check warn 'DNS' "only $DNS_OK of $DNS_TOTAL test names resolved"
else add_check fail 'DNS' 'lookups failed'; fi

# --- internet reachability ---------------------------------------------------
PING_OUT=$(ping -c 5 -i 0.2 -W 2 1.1.1.1 2>&1)
LOSS=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' <<< "$PING_OUT")
RTTLINE=$(sed -n 's|.*= \([0-9.]*\)/\([0-9.]*\)/\([0-9.]*\)/\([0-9.]*\) ms.*|\2 \4|p' <<< "$PING_OUT")
if [[ -z "$LOSS" ]]; then add_check warn 'Internet ping' '1.1.1.1 gave no usable result; ICMP may be blocked'
elif [[ "${LOSS%.*}" == 100 ]]; then add_check warn 'Internet ping' '1.1.1.1 100% loss; ICMP may be blocked'
else
    read -r AVG MDEV <<< "$RTTLINE"
    set_metric internet_loss_pct "$LOSS"; set_metric internet_rtt_avg_ms "${AVG:-0}"; set_metric internet_jitter_ms "${MDEV:-0}"
    if (( ${LOSS%.*} > 0 )); then add_check warn 'Internet ping' "${LOSS}% loss, avg ${AVG} ms, jitter ${MDEV} ms"
    else add_check pass 'Internet ping' "0% loss, avg ${AVG} ms, jitter ${MDEV} ms"; fi
fi

report_finish
