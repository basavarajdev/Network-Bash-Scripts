#!/usr/bin/env bash
# Layered network diagnosis: runs the individual checks in dependency order and names the likely cause.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]
Runs these checks bottom-up and stops at the first failing foundation layer
(marked *), since higher layers cannot work without it:
  netcheck* link, IP, gateway, basic DNS/internet   arp     duplicate IP, gateway MAC
  dhcp      lease health                            dns*    resolver comparison
  mtu       path MTU                                http*   HTTPS timing/status
  tls       certificate and protocol                time    clock skew
Options:
  --host NAME    Target for the dns/mtu/http/tls checks (default example.com)
  --iface IF     Interface for netcheck/arp/dhcp (default: auto-detect)
  --skip LIST    Comma-separated layers to skip, e.g. --skip mtu,time
  --continue     Run every layer even after a foundation layer fails
  --json         Machine-readable combined report
Run with sudo to enable the duplicate-IP check. Exit: 0 ok, 1 warnings, 2 failures.
EOF
}

HOST=example.com; IFACE=''; SKIP=''; CONT=0
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --host) HOST="${2:-}"; shift ;;
        --iface) IFACE="${2:-}"; shift ;;
        --skip) SKIP=",${2:-},"; shift ;;
        --continue) CONT=1 ;;
        *) die "$EX_USAGE" "Unknown argument: $1" ;;
    esac
    shift
done
[[ -n "$HOST" ]] || die "$EX_USAGE" '--host needs a value'

IFARG=(); [[ -n "$IFACE" ]] && IFARG=("$IFACE")
# layer table: name|gating(1/0)|soft(1/0: a FAIL is downgraded to WARN)|command...
declare -A HINT=(
    [netcheck]='Check the cable/Wi-Fi association, DHCP lease and default gateway (run ./netcheck.sh and ./wifi_link.sh for detail)'
    [arp]='Address conflict or possible ARP spoofing on the LAN (run ./arp_check.sh as root)'
    [dhcp]='DHCP lease problem or multiple DHCP servers (./dhcp_check.sh --discover as root)'
    [dns]='Resolver unreachable or misbehaving: try another resolver, check /etc/resolv.conf or the router DNS (./dns_check.sh)'
    [mtu]='Path MTU smaller than the interface MTU (tunnel/PPPoE): lower MTU or clamp MSS (./mtu_check.sh)'
    [http]='Web access fails although lower layers work: proxy, firewall, captive portal (./http_check.sh --captive) or an upstream outage'
    [tls]='Certificate/TLS problem at the endpoint or a TLS-intercepting proxy (./tls_check.sh)'
    [time]='Clock skew breaks TLS validation and Kerberos (./ntp_check.sh)'
)
LAYERS=(
    "netcheck|1|0|$SCRIPT_DIR/netcheck.sh ${IFARG[*]:-}"
    "arp|0|0|$SCRIPT_DIR/arp_check.sh ${IFARG[*]:-}"
    "dhcp|0|0|$SCRIPT_DIR/dhcp_check.sh ${IFARG[*]:-}"
    "dns|1|0|$SCRIPT_DIR/dns_check.sh -n 2 $HOST"
    "mtu|0|1|$SCRIPT_DIR/mtu_check.sh $HOST"
    "http|1|0|$SCRIPT_DIR/http_check.sh https://$HOST"
    "tls|0|0|$SCRIPT_DIR/tls_check.sh $HOST"
    "time|0|0|$SCRIPT_DIR/ntp_check.sh"
)

WORST=0; STOPPED=''; NAMES=(); RCS=(); JSONS=(); IDX=0
for ENTRY in "${LAYERS[@]}"; do
    IFS='|' read -r NAME GATE SOFT CMD <<< "$ENTRY"
    IDX=$((IDX+1))
    if [[ "$SKIP" == *",$NAME,"* ]]; then continue; fi
    if [[ -n "$STOPPED" ]]; then NAMES+=("$NAME"); RCS+=(skipped); JSONS+=(''); continue; fi
    (( JSON )) || printf '\n===== [%d/%d] %s =====\n' "$IDX" "${#LAYERS[@]}" "$NAME"
    # shellcheck disable=SC2086
    if (( JSON )); then OUT=$($CMD --json 2>/dev/null); RC=$?
    else $CMD; RC=$?; OUT=''; fi
    if (( RC > 2 )); then RC=2; fi
    if (( SOFT && RC == 2 )); then RC=1; fi
    NAMES+=("$NAME"); RCS+=("$RC"); JSONS+=("$OUT")
    (( RC > WORST )) && WORST=$RC
    if (( GATE && RC == 2 && ! CONT )); then STOPPED="$NAME"; fi
done

label() { case "$1" in 0) echo PASS ;; 1) echo WARN ;; 2) echo FAIL ;; *) echo SKIPPED ;; esac; }

if (( JSON )); then
    printf '{"target":%s,"status":"%s","stopped_at":%s,"layers":[' "$(json_str "$HOST")" "$(label "$WORST" | tr '[:upper:]' '[:lower:]')" "$([[ -n "$STOPPED" ]] && json_str "$STOPPED" || echo null)"
    SEP=''
    for i in "${!NAMES[@]}"; do
        BODY="${JSONS[$i]}"; [[ "${BODY:0:1}" == '{' ]] || BODY=null
        printf '%s{"layer":%s,"result":"%s","exit_code":%s,"report":%s}' "$SEP" "$(json_str "${NAMES[$i]}")" "$(label "${RCS[$i]}" | tr '[:upper:]' '[:lower:]')" \
            "$([[ "${RCS[$i]}" == skipped ]] && echo null || echo "${RCS[$i]}")" "$BODY"
        SEP=','
    done
    printf '],"hints":['
    SEP=''
    for i in "${!NAMES[@]}"; do
        if [[ "${RCS[$i]}" == 1 || "${RCS[$i]}" == 2 ]]; then printf '%s{"layer":%s,"hint":%s}' "$SEP" "$(json_str "${NAMES[$i]}")" "$(json_str "${HINT[${NAMES[$i]}]}")"; SEP=','; fi
    done
    printf ']}\n'
else
    printf '\n===== Diagnosis summary for %s =====\n' "$HOST"
    for i in "${!NAMES[@]}"; do printf '  %-10s %s\n' "${NAMES[$i]}" "$(label "${RCS[$i]}")"; done
    FIRST=''
    for i in "${!NAMES[@]}"; do
        if [[ "${RCS[$i]}" == 2 ]]; then FIRST="${NAMES[$i]}"; break; fi
    done
    if [[ -n "$FIRST" ]]; then printf '\nMost likely cause (first failing layer: %s):\n  %s\n' "$FIRST" "${HINT[$FIRST]}"
    elif (( WORST == 1 )); then
        printf '\nWarnings to review:\n'
        for i in "${!NAMES[@]}"; do [[ "${RCS[$i]}" == 1 ]] && printf '  %s: %s\n' "${NAMES[$i]}" "${HINT[${NAMES[$i]}]}"; done
    else printf '\nAll checks passed.\n'; fi
    [[ -n "$STOPPED" ]] && printf 'Higher layers were skipped because %s failed (use --continue to run them anyway).\n' "$STOPPED"
fi
exit "$WORST"
