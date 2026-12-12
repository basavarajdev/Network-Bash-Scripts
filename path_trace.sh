#!/usr/bin/env bash
# Path trace with analysis: real vs. rate-limited loss, latency jumps, route-change detection.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] HOST [COUNT] [LOGFILE]
Runs mtr (or traceroute as a fallback) and analyses the result.
Options:
  --names           Resolve hop names (slower)
  --baseline FILE   Compare the hop IP sequence with FILE to detect route changes;
                    the file is created on first use
  --json            Machine-readable analysis (mtr only)
Loss that appears at one hop but not at the destination is reported as ICMP
rate limiting (harmless); loss that persists to the destination is real.
Exit: 0 ok, 1 warnings, 2 failures.
EOF
}

NAMES=0; BASELINE=''; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --names) NAMES=1 ;;
        --baseline) BASELINE="${2:-}"; [[ -n "$BASELINE" ]] || die "$EX_USAGE" '--baseline needs a file'; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
HOST="${POS[0]:-}"; COUNT="${POS[1]:-10}"; LOG="${POS[2]:-}"
[[ -n "$HOST" ]] || { usage >&2; exit "$EX_USAGE"; }
is_pos_int "$COUNT" || die "$EX_USAGE" 'COUNT must be a positive integer'

# normalize_mtr: mtr report text -> TSV "hop<TAB>host<TAB>loss<TAB>snt<TAB>avg<TAB>worst<TAB>stdev"
normalize_mtr() {
    awk '
        /^ *[0-9]+\./ {
            hop=$1; sub(/\..*/, "", hop)
            host=$2; if (host ~ /^\|--/) host=$3
            if (host ~ /^AS[0-9?]+$/) host=$3
            n=NF
            if (n < 8) next
            loss=$(n-6); sub(/%/, "", loss)
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", hop, host, loss, $(n-5), $(n-3), $(n-1), $n
        }'
}

# analyze_trace: TSV on stdin -> lines "status|name|detail" plus "metric|key|value"
analyze_trace() {
    awk -F'\t' '
        NF >= 7 { n++; host[n]=$2; loss[n]=$3+0; avg[n]=$5+0; sd[n]=$7+0 }
        END {
            if (n == 0) { print "fail|Trace|no hops parsed (mtr produced no report)"; exit }
            dead = (host[n] == "???" || loss[n] >= 100)
            if (dead) print "warn|Destination|no response from final hop " n " (target may filter ICMP/UDP probes)"
            else {
                printf "pass|Destination|%s reached in %d hops, loss %.1f%%, avg %.1f ms, jitter %.1f ms\n", host[n], n, loss[n], avg[n], sd[n]
                print "metric|hop_count|" n
                print "metric|final_loss_pct|" loss[n]
                print "metric|final_avg_ms|" avg[n]
                print "metric|final_jitter_ms|" sd[n]
            }
            if (!dead) {
                start = 0
                for (i = n; i >= 1; i--) { if (loss[i] > 2) start = i; else break }
                if (start > 0) {
                    st = (loss[n] >= 10) ? "fail" : "warn"
                    printf "%s|Packet loss|real loss begins at hop %d (%s) and persists to the destination (%.1f%%)\n", st, start, host[start], loss[n]
                } else {
                    list = ""
                    for (i = 1; i < n; i++) if (loss[i] > 2 && host[i] != "???") list = list (list == "" ? "" : ", ") i " (" host[i] ")"
                    if (list != "") print "info|Packet loss|hops " list " drop probes but the destination is clean: ICMP rate limiting, harmless"
                    else print "pass|Packet loss|none"
                }
                prev = 0
                for (i = 1; i <= n; i++) {
                    if (host[i] == "???") continue
                    if (prev > 0 && avg[i] - avg[prev] >= 100) printf "info|Latency jump|+%.0f ms between hop %d and hop %d (long-haul link or congestion)\n", avg[i]-avg[prev], prev, i
                    prev = i
                }
                if (sd[n] > 30 || (sd[n] > 10 && sd[n] > avg[n] * 0.5)) printf "warn|Jitter|high variation at destination (stdev %.1f ms, avg %.1f ms)\n", sd[n], avg[n]
            }
        }'
}

# route_signature: TSV on stdin -> "hop ip" lines (responding hops only)
route_signature() { awk -F'\t' '$2 != "???" {print $1, $2}'; }

compare_route() { # compare_route BASELINE_FILE CURRENT_FILE -> "hop old new" lines for differing hops
    awk 'NR==FNR {old[$1]=$2; next} { cur[$1]=$2; if (($1 in old) && old[$1] != $2) print $1, old[$1], $2 }
         END { for (h in old) if (!(h in cur)) print h, old[h], "(missing)" }' "$1" "$2" | sort -n
}

if have mtr; then
    MTR_OPTS=(-rwn -c "$COUNT"); (( NAMES )) && MTR_OPTS=(-rwb -c "$COUNT")
    OUTPUT=$(mtr "${MTR_OPTS[@]}" "$HOST" 2>&1) || true
elif have traceroute; then
    OUTPUT=$(traceroute "$HOST" 2>&1) || true
    (( JSON )) && die "$EX_UNAVAIL" '--json needs mtr'
    printf '%s\n' "$OUTPUT"
    [[ -n "$LOG" ]] && { printf '# %s target=%s\n' "$(date -Is)" "$HOST"; printf '%s\n' "$OUTPUT"; } >> "$LOG"
    exit 0
else die "$EX_UNAVAIL" 'Install mtr or traceroute'; fi

(( JSON )) || printf '%s\n\n' "$OUTPUT"
[[ -n "$LOG" ]] && { printf '# %s target=%s\n' "$(date -Is)" "$HOST"; printf '%s\n' "$OUTPUT"; } >> "$LOG"

TSV=$(normalize_mtr <<< "$OUTPUT")
report_init "Path analysis for $HOST"
while IFS='|' read -r KIND NAME DETAIL; do
    [[ -n "$KIND" ]] || continue
    if [[ "$KIND" == metric ]]; then set_metric "$NAME" "$DETAIL"; else add_check "$KIND" "$NAME" "$DETAIL"; fi
done < <(analyze_trace <<< "$TSV")

if [[ -n "$BASELINE" && -n "$TSV" ]]; then
    CUR=$(mktemp); trap 'rm -f "$CUR"' EXIT
    route_signature <<< "$TSV" > "$CUR"
    if [[ -f "$BASELINE" ]]; then
        CHANGES=$(compare_route "$BASELINE" "$CUR" | awk '{printf "%shop %s: %s -> %s", (NR>1?"; ":""), $1, $2, $3}')
        if [[ -z "$CHANGES" ]]; then add_check pass 'Route' "unchanged versus baseline $BASELINE"
        else add_check warn 'Route' "changed versus baseline: $CHANGES"; fi
    else
        cp "$CUR" "$BASELINE"; add_check info 'Route' "baseline saved to $BASELINE"
    fi
fi

report_finish
