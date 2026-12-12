#!/usr/bin/env bash
# Host discovery / port scan with service detection and baseline diffing (authorized networks only).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [CIDR] [PORTS]
Defaults to host discovery on the local subnet. Providing PORTS scans only
those ports. Scan only networks you are authorized to test.
Options:
  --services       Detect service names/versions on open ports (needs PORTS)
  --baseline FILE  Compare with a previous scan: new hosts/ports warn, vanished ones
                   are noted. The file is created on first use.
  --json           Machine-readable output
Exit: 0 ok, 1 differences from the baseline, 2 failure.
EOF
}

SERVICES=0; BASELINE=''; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --services) SERVICES=1 ;;
        --baseline) BASELINE="${2:-}"; [[ -n "$BASELINE" ]] || die "$EX_USAGE" '--baseline needs a file'; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
SUBNET="${POS[0]:-}"; PORTS="${POS[1]:-}"
need nmap
(( SERVICES )) && [[ -z "$PORTS" ]] && die "$EX_USAGE" '--services needs PORTS (e.g. 22,80,443)'

if [[ -z "$SUBNET" ]]; then
    IFACE=$(default_iface)
    [[ -n "$IFACE" ]] || die "$EX_USAGE" 'Specify a CIDR subnet'
    SUBNET=$(ip -o -4 addr show dev "$IFACE" | awk '{print $4; exit}')
fi
[[ -n "$SUBNET" ]] || die "$EX_USAGE" 'Could not determine subnet'
(( JSON )) || echo "Authorized network scan target: $SUBNET"

# parse_gnmap: nmap -oG output -> "H|ip|hostname" and "P|ip|port/proto|service|version" (open ports only)
parse_gnmap() {
    awk -F'\t' '
        /^Host:/ {
            split($1, a, " "); ip = a[2]; name = a[3]; gsub(/[()]/, "", name)
            if ($2 ~ /^Status: Up/) print "H|" ip "|" name
            for (i = 2; i <= NF; i++) if ($i ~ /^Ports: /) {
                p = substr($i, 8); np = split(p, ports, /, /)
                for (j = 1; j <= np; j++) {
                    nf = split(ports[j], f, "/")
                    if (f[2] == "open") { ver = f[7]; print "P|" ip "|" f[1] "/" f[3] "|" f[5] "|" ver }
                }
            }
        }'
}

if [[ -n "$PORTS" ]]; then
    ARGS=(-p "$PORTS"); (( SERVICES )) && ARGS+=(-sV)
else ARGS=(-sn); fi
RAW=$(nmap "${ARGS[@]}" -oG - "$SUBNET" 2>&1) || true
PARSED=$(parse_gnmap <<< "$RAW")

report_init "Scan of $SUBNET"
if ! grep -q '^# Nmap done' <<< "$RAW"; then
    add_check fail 'Scan' "nmap did not complete: $(head -n1 <<< "$RAW")"
    report_finish
fi
NHOSTS=$(grep -c '^H|' <<< "$PARSED")
add_check info 'Hosts up' "$NHOSTS"; set_metric hosts_up "$NHOSTS"

CURRENT=$(mktemp); trap 'rm -f "$CURRENT"' EXIT
while IFS='|' read -r KIND IP A B C; do
    case "$KIND" in
        H) add_check info "Host $IP" "${A:-no hostname}"; echo "$IP" >> "$CURRENT" ;;
        P) add_check info "Open $IP" "$A${B:+ $B}${C:+ ($C)}"; echo "$IP:$A" >> "$CURRENT" ;;
    esac
done <<< "$PARSED"
sort -u -o "$CURRENT" "$CURRENT"

if [[ -n "$BASELINE" ]]; then
    if [[ -f "$BASELINE" ]]; then
        NEW=$(comm -13 <(sort -u "$BASELINE") "$CURRENT" | paste -sd' ' -)
        GONE=$(comm -23 <(sort -u "$BASELINE") "$CURRENT" | paste -sd' ' -)
        if [[ -n "$NEW" ]]; then add_check warn 'New since baseline' "$NEW"; fi
        if [[ -n "$GONE" ]]; then add_check info 'Gone since baseline' "$GONE"; fi
        [[ -z "$NEW$GONE" ]] && add_check pass 'Baseline' "no changes versus $BASELINE"
    else
        cp "$CURRENT" "$BASELINE"; add_check info 'Baseline' "saved to $BASELINE"
    fi
fi

report_finish
