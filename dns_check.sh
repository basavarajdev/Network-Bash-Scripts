#!/usr/bin/env bash
set -euo pipefail
HOST="${1:-example.com}"
if [[ "$HOST" == -h || "$HOST" == --help ]]; then echo "Usage: $0 [HOSTNAME] [DNS_SERVER ...]"; exit 0; fi
command -v dig >/dev/null || { echo 'Install dnsutils (dig) first' >&2; exit 1; }
shift || true
SERVERS=("$@")
if ((${#SERVERS[@]} == 0)); then SERVERS=(system 1.1.1.1 8.8.8.8 9.9.9.9); fi
printf 'DNS lookup for %s\n' "$HOST"
for SERVER in "${SERVERS[@]}"; do
    if [[ "$SERVER" == system ]]; then OPTS=(); else OPTS=("@$SERVER"); fi
    RESULT=$(dig +time=2 +tries=1 +noall +answer +stats "${OPTS[@]}" "$HOST" 2>&1) || true
    ANSWERS=$(awk 'NF>=5 && $4 !~ /^;/ {printf "%s ", $5}' <<< "$RESULT")
    TIME=$(awk -F': ' '/Query time:/{print $2}' <<< "$RESULT")
    printf '  %-16s %-36s %s\n' "$SERVER" "${ANSWERS:-FAILED}" "${TIME:-n/a}"
done