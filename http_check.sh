#!/usr/bin/env bash
# HTTP(S) check with timing breakdown (DNS/connect/TLS/TTFB/total) and captive-portal detection.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] URL [URL ...]
       $0 --captive
Fetches each URL with curl and reports status, HTTP version, redirects and a
timing breakdown: DNS, TCP connect, TLS handshake, time to first byte, total.
Options:
  --warn-ms N       Warn when the total time exceeds N ms (default 2000)
  --captive         Detect a captive portal: fetch a known 204 endpoint and flag
                    redirects or rewritten content
  --captive-url U   Endpoint for --captive (default http://connectivitycheck.gstatic.com/generate_204)
  --json            Machine-readable output
Exit: 0 ok, 1 warnings (4xx, slow, captive portal), 2 failures (5xx, no connection).
EOF
}

WARN_MS=2000; CAPTIVE=0; CAPTIVE_URL=http://connectivitycheck.gstatic.com/generate_204; URLS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --warn-ms) WARN_MS="${2:-}"; shift ;;
        --captive) CAPTIVE=1 ;;
        --captive-url) CAPTIVE_URL="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) URLS+=("$1") ;;
    esac
    shift
done
is_pos_int "$WARN_MS" || die "$EX_USAGE" '--warn-ms must be a positive integer'
((${#URLS[@]} > 0 || CAPTIVE)) || { usage >&2; exit "$EX_USAGE"; }
need curl

FMT='%{http_code}|%{http_version}|%{remote_ip}|%{num_redirects}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{url_effective}'
ms() { awk -v v="${1:-0}" 'BEGIN{printf "%.0f", v*1000}'; }

report_init "HTTP check"

if (( CAPTIVE )); then
    BODY=$(mktemp); ERR=$(mktemp); trap 'rm -f "$BODY" "$ERR"' EXIT
    CODE=$(curl -sS -m 8 -o "$BODY" -w '%{http_code}|%{redirect_url}' "$CAPTIVE_URL" 2>"$ERR")
    HTTP="${CODE%%|*}"; REDIR="${CODE#*|}"
    if [[ "$HTTP" == 204 && ! -s "$BODY" ]]; then add_check pass 'Captive portal' 'none detected (clean HTTP 204)'
    elif [[ "$HTTP" == 000 ]]; then add_check warn 'Captive portal' "no HTTP connectivity: $(head -n1 "$ERR")"
    else add_check warn 'Captive portal' "likely present: expected 204 but got HTTP $HTTP${REDIR:+ redirecting to $REDIR}; sign in via a browser"; fi
fi

for URL in "${URLS[@]}"; do
    [[ "$URL" =~ ^https?:// ]] || URL="https://$URL"
    ERRF=$(mktemp)
    OUT=$(curl -sS -L --max-redirs 5 -m 15 -o /dev/null -w "$FMT" "$URL" 2>"$ERRF"); RC=$?
    IFS='|' read -r CODE VER RIP NREDIR T_DNS T_CONN T_TLS T_TTFB T_TOTAL EFFECTIVE <<< "$OUT"
    ERRMSG=$(head -n1 "$ERRF"); rm -f "$ERRF"
    if (( RC != 0 )) || [[ "$CODE" == 000 ]]; then
        add_check fail "$URL" "${ERRMSG:-curl failed with exit code $RC}"; continue
    fi
    D=$(ms "$T_DNS"); C=$(awk -v a="$T_CONN" -v b="$T_DNS" 'BEGIN{printf "%.0f", (a-b)*1000}')
    TLS=0; if awk -v t="$T_TLS" 'BEGIN{exit !(t>0)}'; then TLS=$(awk -v a="$T_TLS" -v b="$T_CONN" 'BEGIN{printf "%.0f", (a-b)*1000}'); fi
    BASE=$(awk -v a="$T_TLS" -v b="$T_CONN" 'BEGIN{print (a>b?a:b)}')
    FB=$(awk -v a="$T_TTFB" -v b="$BASE" 'BEGIN{printf "%.0f", (a-b)*1000}'); TOT=$(ms "$T_TOTAL")
    DETAIL="HTTP $CODE (h$VER) via ${RIP}; dns ${D} ms, connect ${C} ms, tls ${TLS} ms, ttfb ${FB} ms, total ${TOT} ms"
    (( NREDIR > 0 )) && DETAIL+="; $NREDIR redirect(s) to $EFFECTIVE"
    HOSTKEY=$(sed -E 's|^https?://([^/:]+).*|\1|' <<< "$URL")
    set_metric "${HOSTKEY}_total_ms" "$TOT"; set_metric "${HOSTKEY}_ttfb_ms" "$FB"; set_metric "${HOSTKEY}_status" "$CODE"
    if [[ "$CODE" =~ ^5 ]]; then add_check fail "$URL" "$DETAIL (server error)"
    elif [[ "$CODE" =~ ^4 ]]; then add_check warn "$URL" "$DETAIL (client error)"
    elif (( TOT > WARN_MS )); then add_check warn "$URL" "$DETAIL (slow: over ${WARN_MS} ms)"
    else add_check pass "$URL" "$DETAIL"; fi
done

report_finish
