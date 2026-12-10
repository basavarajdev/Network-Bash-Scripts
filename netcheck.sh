#!/usr/bin/env bash
set -uo pipefail
IFACE="${1:-}"
PASS=0; FAIL=0
ok() { printf '[PASS] %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '[FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then echo "Usage: $0 [INTERFACE]"; exit 0; fi
if [[ -z "$IFACE" ]]; then IFACE=$(ip route show default | awk '/default/{print $5; exit}'); fi
if [[ -z "$IFACE" ]]; then echo 'Cannot determine interface; specify one' >&2; exit 2; fi
echo "Network diagnostics for $IFACE"
if ip link show "$IFACE" >/dev/null 2>&1; then
    STATE=$(ip -o link show "$IFACE" | awk '{print $9}')
    [[ "$STATE" == UP ]] && ok "$IFACE is up" || bad "$IFACE state is ${STATE:-unknown}"
else bad "Interface $IFACE not found"; fi
ADDR=$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
[[ -n "$ADDR" ]] && ok "IPv4 address $ADDR" || bad 'No IPv4 address assigned'
GW=$(ip route show default | awk '/default/{print $3; exit}')
if [[ -n "$GW" ]]; then
    ok "Default gateway $GW configured"
    ping -c 1 -W 2 "$GW" >/dev/null 2>&1 && ok 'Gateway responds to ping' || bad 'Gateway ping failed (may filter ICMP)'
else bad 'No default gateway configured'; fi
NEIGHBORS=$(ip neigh show dev "$IFACE" 2>/dev/null | wc -l)
if (( NEIGHBORS > 0 )); then ok "$NEIGHBORS neighbor entries found"; else echo '[WARN] No neighbor entries yet'; fi
if getent ahosts example.com >/dev/null 2>&1; then ok 'System DNS resolves example.com'; else bad 'DNS lookup failed'; fi
if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then ok '1.1.1.1 responds to ping'; else echo '[WARN] 1.1.1.1 ping failed; ICMP may be blocked'; fi
printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))