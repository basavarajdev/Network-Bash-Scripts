#!/usr/bin/env bash
# Compare DNS resolvers: status, answers, median latency, cross-resolver consistency, DNSSEC.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [HOSTNAME] [DNS_SERVER ...]
Queries HOSTNAME (default example.com) against each resolver (default: system
1.1.1.1 8.8.8.8 9.9.9.9) and compares status, answers and latency.
Options:
  -t TYPE      Record type (default A)
  -n COUNT     Queries per resolver; the median latency is reported (default 3)
  --slow MS    Warn when median latency exceeds MS (default 200)
  --tcp        Query over TCP
  --dnssec     Request DNSSEC and report whether the resolver validated (AD flag)
  --dot        Query over DNS-over-TLS (needs dig 9.18+; skipped for "system")
  --json       Machine-readable output
Exit: 0 ok, 1 warnings (e.g. resolvers disagree), 2 a resolver failed.
EOF
}

TYPE=A; COUNT=3; SLOW=200; EXTRA=(); DNSSEC=0; DOT=0; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -t) [[ -n "${2:-}" ]] || die "$EX_USAGE" '-t needs a record type'; TYPE="${2^^}"; shift ;;
        -n) COUNT="${2:-}"; shift ;;
        --slow) SLOW="${2:-}"; shift ;;
        --tcp) EXTRA+=(+tcp) ;;
        --dnssec) DNSSEC=1; EXTRA+=(+dnssec +adflag) ;;
        --dot) DOT=1 ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
is_pos_int "$COUNT" || die "$EX_USAGE" 'COUNT must be a positive integer'
is_pos_int "$SLOW" || die "$EX_USAGE" '--slow must be a positive integer'
need dig 'install dnsutils / bind-utils'
if (( DOT )); then
    dig -h 2>&1 | grep -q 'tls' || die "$EX_UNAVAIL" 'This dig build has no +tls (need BIND 9.18+)'
    EXTRA+=(+tls)
fi

HOST="${POS[0]:-example.com}"
SERVERS=("${POS[@]:1}")
((${#SERVERS[@]} > 0)) || SERVERS=(system 1.1.1.1 8.8.8.8 9.9.9.9)
# query the system resolver first: it decides how severe an unreachable public resolver is
ORDERED=(); for S in "${SERVERS[@]}"; do [[ "$S" == system ]] && ORDERED=(system); done
for S in "${SERVERS[@]}"; do [[ "$S" == system ]] || ORDERED+=("$S"); done
SERVERS=("${ORDERED[@]}")

# dns_query SERVER -> sets Q_STATUS (NOERROR|NXDOMAIN|...|TIMEOUT), Q_MS, Q_AD, Q_ANS (sorted, space separated)
dns_query() {
    local server="$1" out opts=()
    [[ "$server" == system ]] || opts=("@$server")
    out=$(dig +time=2 +tries=1 +noall +answer +comments +stats ${EXTRA[@]+"${EXTRA[@]}"} ${opts[@]+"${opts[@]}"} "$HOST" "$TYPE" 2>&1) || true
    Q_STATUS=$(sed -n 's/.*status: \([A-Z]*\).*/\1/p' <<< "$out" | head -n1)
    [[ -n "$Q_STATUS" ]] || Q_STATUS=TIMEOUT
    Q_MS=$(sed -n 's/.*Query time: \([0-9]*\) msec.*/\1/p' <<< "$out" | head -n1)
    Q_AD=0; grep -qE '^;; flags:[^;]* ad[ ;]' <<< "$out" && Q_AD=1
    Q_ANS=$(awk -v t="$TYPE" '$0 !~ /^;/ && NF>=5 && toupper($4)==t {r=$5; for(i=6;i<=NF;i++) r=r" "$i; print r}' <<< "$out" | sort -u | paste -sd' ' -)
}

report_init "DNS lookup for $HOST ($TYPE)"
declare -A SEEN_ANS=()
SYSTEM_OK=0
for SERVER in "${SERVERS[@]}"; do
    if [[ "$SERVER" == system ]] && (( DOT )); then add_check info "$SERVER" 'skipped (DoT needs an explicit server)'; continue; fi
    MS_LIST=(); OKQ=0; LAST_STATUS=''; ANS=''; AD=0; P50=''; MIN=''; MAX=''
    for ((n=0; n<COUNT; n++)); do
        dns_query "$SERVER"
        LAST_STATUS="$Q_STATUS"
        if [[ "$Q_STATUS" == NOERROR ]]; then
            OKQ=$((OKQ+1)); [[ -n "$Q_MS" ]] && MS_LIST+=("$Q_MS")
            [[ -n "$Q_ANS" ]] && ANS="$Q_ANS"
            (( Q_AD )) && AD=1
        fi
    done
    if ((${#MS_LIST[@]} > 0)); then read -r _ MIN _ MAX P50 _ _ < <(printf '%s\n' "${MS_LIST[@]}" | num_stats); fi
    LAT=''; [[ -n "$P50" ]] && LAT="median ${P50%.*} ms (min ${MIN%.*}, max ${MAX%.*}, $OKQ/$COUNT ok)"
    EXTRA_INFO=''
    if (( DNSSEC )); then if (( AD )); then EXTRA_INFO=' [DNSSEC validated]'; else EXTRA_INFO=' [not DNSSEC-validated]'; fi; fi
    [[ "$SERVER" == system ]] && (( OKQ > 0 )) && SYSTEM_OK=1
    if (( OKQ == 0 )) && (( SYSTEM_OK )) && [[ "$LAST_STATUS" == TIMEOUT ]]; then
        add_check warn "$SERVER" 'unreachable from this network (firewall or forced DNS?); the system resolver works'
    elif (( OKQ == 0 )); then
        add_check fail "$SERVER" "$LAST_STATUS (no successful response)"
    elif [[ -z "$ANS" ]]; then
        add_check warn "$SERVER" "NOERROR but no $TYPE records (NODATA); $LAT"
    elif [[ -n "$P50" ]] && (( ${P50%.*} > SLOW )); then
        add_check warn "$SERVER" "$ANS; slow: $LAT$EXTRA_INFO"
    elif (( OKQ < COUNT )); then
        add_check warn "$SERVER" "$ANS; intermittent failures: $LAT$EXTRA_INFO"
    else
        add_check pass "$SERVER" "$ANS; $LAT$EXTRA_INFO"
    fi
    [[ -n "$P50" ]] && set_metric "latency_ms_$SERVER" "${P50%.*}"
    [[ -n "$ANS" ]] && SEEN_ANS["$SERVER"]="$ANS"
done

if ((${#SEEN_ANS[@]} > 1)); then
    UNIQ=$(printf '%s\n' "${SEEN_ANS[@]}" | sort -u | wc -l)
    if (( UNIQ > 1 )); then
        add_check warn 'Consistency' 'resolvers returned different answers (normal for CDN/geo DNS; otherwise suspect hijacking or stale caches)'
    else add_check pass 'Consistency' 'all resolvers agree'; fi
fi

report_finish
