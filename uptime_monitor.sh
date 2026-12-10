#!/usr/bin/env bash
set -uo pipefail
TARGET="${1:-1.1.1.1}"
INTERVAL="${2:-5}"
LOG="${3:-uptime_monitor.log}"
usage() { echo "Usage: $0 [TARGET] [INTERVAL_SECONDS] [LOGFILE]"; }
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi
[[ "$INTERVAL" =~ ^[1-9][0-9]*$ ]] || { echo 'Interval must be a positive integer' >&2; exit 2; }
CHECKS=0; FAILS=0; OUTAGE=0
summary() {
    if (( OUTAGE )); then
        END=$(date +%s); DURATION=$((END-OUTAGE)); printf 'OUTAGE_END %s duration=%ss (open at exit)\n' "$(date -Is)" "$DURATION" | tee -a "$LOG"
    fi
    printf 'Stopped: checks=%d failures=%d\n' "$CHECKS" "$FAILS"
    exit 0
}
trap summary INT TERM
echo "Monitoring $TARGET every ${INTERVAL}s; Ctrl+C to stop. Log: $LOG"
while true; do
    CHECKS=$((CHECKS+1))
    if ping -c 1 -W 2 "$TARGET" >/dev/null 2>&1; then
        if (( OUTAGE )); then
            NOW=$(date +%s); DURATION=$((NOW-OUTAGE)); printf 'OUTAGE_END %s duration=%ss\n' "$(date -Is)" "$DURATION" | tee -a "$LOG"; OUTAGE=0
        fi
    else
        FAILS=$((FAILS+1))
        if (( ! OUTAGE )); then OUTAGE=$(date +%s); printf 'OUTAGE_START %s target=%s\n' "$(date -Is)" "$TARGET" | tee -a "$LOG"; fi
    fi
    sleep "$INTERVAL"
done