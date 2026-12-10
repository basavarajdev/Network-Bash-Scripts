#!/usr/bin/env bash
set -euo pipefail
HOST="${1:-}"
COUNT="${2:-10}"
LOG="${3:-}"
usage() { echo "Usage: $0 HOST [COUNT] [LOGFILE]"; }
if [[ "$HOST" == -h || "$HOST" == --help || -z "$HOST" ]]; then usage; exit 0; fi
[[ "$COUNT" =~ ^[1-9][0-9]*$ ]] || { echo 'COUNT must be a positive integer' >&2; exit 2; }
if command -v mtr >/dev/null; then OUTPUT=$(mtr -rwbzc "$COUNT" "$HOST" 2>&1) || true
elif command -v traceroute >/dev/null; then OUTPUT=$(traceroute "$HOST" 2>&1) || true
else echo 'Install mtr or traceroute' >&2; exit 1; fi
printf '%s\n' "$OUTPUT"
if [[ -n "$LOG" ]]; then { printf '# %s target=%s\n' "$(date -Is)" "$HOST"; printf '%s\n' "$OUTPUT"; } >> "$LOG"; fi