#!/usr/bin/env bash
# DHCP lease health and optional rogue-DHCP-server detection.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [INTERFACE]
Reports the dynamic lease on INTERFACE (address, remaining lease time and, with
NetworkManager, the DHCP server, router and DNS servers) and flags failed DHCP
(169.254.x.x addresses).
Options:
  --discover   ACTIVE probe (needs root and nmap): broadcasts one DHCPDISCOVER on
               the segment and lists every server that answers; more than one
               server suggests a rogue DHCP server. No lease is taken. Use only on
               networks you are authorized to test.
  --json       Machine-readable output
Exit: 0 ok, 1 warnings, 2 failures.
EOF
}

DISCOVER=0; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --discover) DISCOVER=1 ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
IFACE="${POS[0]:-}"; [[ -n "$IFACE" ]] || IFACE=$(default_iface)
[[ -n "$IFACE" ]] || die "$EX_USAGE" 'Cannot determine interface; specify one'
require_iface "$IFACE"

report_init "DHCP check on $IFACE"

LINE=$(ip -4 addr show dev "$IFACE" scope global 2>/dev/null | awk '/inet /{a=$2} /valid_lft/{v=$2; p=$4} END{if (a) print a, v, p}')
LL=$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '$4 ~ /^169\.254\./{print $4; exit}')
if [[ -n "$LL" ]]; then
    add_check fail 'Lease' "link-local address $LL: DHCP request failed or no server reachable"
elif [[ -z "$LINE" ]]; then
    add_check fail 'Lease' 'no IPv4 address on the interface'
else
    read -r ADDR VALID _ <<< "$LINE"
    if [[ "$VALID" == forever ]]; then add_check info 'Lease' "$ADDR is a static (permanent) address"
    else
        SECS="${VALID%sec}"
        if is_uint "$SECS" && (( SECS < 120 )); then add_check warn 'Lease' "$ADDR expires in ${SECS}s (short lease or renewal failing)"
        else add_check pass 'Lease' "$ADDR dynamic, ${SECS}s remaining"; fi
        set_metric lease_remaining_s "$SECS"
    fi
fi

if have nmcli; then
    NM=$(nmcli -t -f DHCP4 device show "$IFACE" 2>/dev/null)
    if [[ -n "$NM" ]]; then
        opt() { sed -n "s/^DHCP4\\.OPTION\\[[0-9]*\\]:$1 = //p" <<< "$NM" | head -n1; }
        SRV=$(opt dhcp_server_identifier); ROUTER=$(opt routers); DNS=$(opt domain_name_servers); LT=$(opt dhcp_lease_time)
        [[ -n "$SRV" ]] && add_check info 'DHCP server' "$SRV${ROUTER:+, router $ROUTER}${DNS:+, DNS $DNS}${LT:+, lease ${LT}s}"
    fi
fi

if (( DISCOVER )); then
    if [[ $EUID -ne 0 ]]; then add_check fail 'Rogue DHCP scan' 'needs root'
    elif ! have nmap; then add_check fail 'Rogue DHCP scan' 'needs nmap'
    else
        OUT=$(timeout 40 nmap --script broadcast-dhcp-discover -e "$IFACE" 2>&1)
        SERVERS=$(sed -n 's/.*Server Identifier: *\([0-9.]*\).*/\1/p' <<< "$OUT" | sort -u)
        N=$(grep -c . <<< "$SERVERS")
        if [[ -z "$SERVERS" ]]; then add_check warn 'Rogue DHCP scan' 'no DHCP server answered the discover'
        elif (( N > 1 )); then add_check warn 'Rogue DHCP scan' "$N DHCP servers answered: $(paste -sd' ' - <<< "$SERVERS") (expected exactly one unless failover is configured)"
        else add_check pass 'Rogue DHCP scan' "single DHCP server answered: $SERVERS"; fi
    fi
fi

report_finish
