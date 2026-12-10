#!/usr/bin/env bash
set -euo pipefail
HOST="${1:-}"
PORT="${2:-443}"
WARN_DAYS="${3:-30}"
usage() { echo "Usage: $0 HOST [PORT] [WARN_DAYS]"; }
if [[ -z "$HOST" || "$HOST" == -h || "$HOST" == --help ]]; then usage; exit 0; fi
[[ "$PORT" =~ ^[0-9]+$ && "$WARN_DAYS" =~ ^[0-9]+$ ]] || { echo 'Port and warning days must be integers' >&2; exit 2; }
command -v openssl >/dev/null || { echo 'Install openssl first' >&2; exit 1; }
CERT=$(timeout 15 openssl s_client -connect "$HOST:$PORT" -servername "$HOST" </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates 2>/dev/null) || true
[[ -n "$CERT" ]] || { echo "Could not retrieve certificate from $HOST:$PORT" >&2; exit 1; }
printf '%s\n' "$CERT"
EXPIRY=$(awk -F= '/notAfter=/{print $2}' <<< "$CERT")
EPOCH=$(date -d "$EXPIRY" +%s)
LEFT=$(( (EPOCH-$(date +%s))/86400 ))
if (( LEFT < 0 )); then echo "ERROR: certificate expired $((-LEFT)) days ago" >&2; exit 1
elif (( LEFT < WARN_DAYS )); then echo "WARNING: certificate expires in $LEFT days" >&2
else echo "Certificate expiry in $LEFT days"; fi