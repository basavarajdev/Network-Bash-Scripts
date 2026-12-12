#!/usr/bin/env bash
# Clock-skew check: wrong time breaks TLS validation, Kerberos, token auth and log correlation.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [NTP_SERVER]
Measures the local clock offset, trying in order: a running chronyd (chronyc
tracking), an NTP query with ntpdate -q to NTP_SERVER (default pool.ntp.org),
and finally the HTTP Date header of --http-url (+/-1 s resolution; used when
UDP/123 is blocked).
Options:
  --warn SECS      Warn when |offset| exceeds SECS (default 1)
  --fail SECS      Fail when |offset| exceeds SECS (default 5)
  --http-url URL   Fallback source (default https://www.google.com)
  --json           Machine-readable output
Exit: 0 ok, 1 warning, 2 failure.
EOF
}

WARN=1; FAIL=5; HTTP_URL=https://www.google.com; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --warn) WARN="${2:-}"; shift ;;
        --fail) FAIL="${2:-}"; shift ;;
        --http-url) HTTP_URL="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
if ! { is_number "$WARN" && is_number "$FAIL"; }; then die "$EX_USAGE" '--warn and --fail must be numbers (seconds)'; fi
SERVER="${POS[0]:-pool.ntp.org}"

report_init "Clock check"

if have timedatectl; then
    SYNC=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
    case "$SYNC" in
        yes) add_check pass 'Synchronisation' 'system reports the clock as NTP-synchronised' ;;
        no) add_check warn 'Synchronisation' 'system reports the clock as NOT synchronised (enable systemd-timesyncd or chrony)' ;;
    esac
fi

OFFSET=''; METHOD=''; TOLERANCE=0
if have chronyc && CH=$(chronyc tracking 2>/dev/null) && [[ -n "$CH" ]]; then
    OFFSET=$(awk -F: '/^System time/{split($2, a, " "); s=a[1]; if ($2 ~ /slow/) s=-s; print s; exit}' <<< "$CH")
    [[ -n "$OFFSET" ]] && METHOD='chronyc tracking'
fi
if [[ -z "$OFFSET" ]] && have ntpdate; then
    # ntpdate prints a positive offset when the local clock is behind; flip the sign so positive = local ahead
    LINE=$(timeout 10 ntpdate -q -t 2 "$SERVER" 2>/dev/null | sed -n 's/.*offset \([-+0-9.]*\).*/\1/p' | head -n1)
    [[ -n "$LINE" ]] && { OFFSET=$(awk -v o="$LINE" 'BEGIN{printf "%.6f", -o}'); METHOD="ntpdate -q $SERVER"; }
fi
if [[ -z "$OFFSET" ]] && have curl; then
    HDR=$(curl -sI -m 8 "$HTTP_URL" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="date:"{sub(/^[^:]*: */,""); print; exit}')
    if [[ -n "$HDR" ]] && REMOTE=$(date -d "$HDR" +%s 2>/dev/null); then
        OFFSET=$(( $(date +%s) - REMOTE )); METHOD="HTTP Date header of $HTTP_URL (1 s resolution)"; TOLERANCE=1
    fi
fi

if [[ -z "$OFFSET" ]]; then
    add_check fail 'Clock offset' 'no time source reachable (NTP/UDP 123 blocked and no HTTP Date header)'
    report_finish
fi

ABS=$(awk -v o="$OFFSET" -v t="$TOLERANCE" 'BEGIN{a=(o<0?-o:o); a-=t; if(a<0)a=0; printf "%.3f", a}')
DIR=$(awk -v o="$OFFSET" 'BEGIN{print (o>0 ? "ahead of" : "behind")}')
RAW=$(awk -v o="$OFFSET" 'BEGIN{printf "%.3f", (o<0?-o:o)}')
DETAIL="local clock is ${RAW}s $DIR the reference (via $METHOD)"
set_metric offset_seconds "$OFFSET"
if awk -v a="$ABS" -v f="$FAIL" 'BEGIN{exit !(a>f)}'; then add_check fail 'Clock offset' "$DETAIL; TLS and Kerberos will likely break"
elif awk -v a="$ABS" -v w="$WARN" 'BEGIN{exit !(a>w)}'; then add_check warn 'Clock offset' "$DETAIL"
else add_check pass 'Clock offset' "$DETAIL"; fi

report_finish
