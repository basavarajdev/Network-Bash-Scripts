#!/usr/bin/env bash
set -euo pipefail
SUBNET="${1:-}"
PORTS="${2:-}"
usage() { cat <<EOF
Usage: $0 [CIDR] [PORTS]
Defaults to host discovery on the local subnet. Providing PORTS scans only
those ports on the specified subnet. Scan only networks you are authorized to test.
EOF
}
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi
command -v nmap >/dev/null || { echo 'Install nmap first' >&2; exit 1; }
if [[ -z "$SUBNET" ]]; then
    IFACE=$(ip route show default | awk '/default/{print $5; exit}')
    [[ -n "$IFACE" ]] || { echo 'Specify a CIDR subnet' >&2; exit 2; }
    SUBNET=$(ip -o -4 addr show dev "$IFACE" | awk '{print $4; exit}')
fi
[[ -n "$SUBNET" ]] || { echo 'Could not determine subnet' >&2; exit 2; }
echo "Authorized network scan target: $SUBNET"
if [[ -n "$PORTS" ]]; then nmap -p "$PORTS" "$SUBNET"; else nmap -sn "$SUBNET"; fi