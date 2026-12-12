#!/usr/bin/env bash
# iperf3 throughput tests: TCP/UDP, parallel streams, reverse direction, bufferbloat.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage:
  $0 server [PORT]
  $0 client SERVER [DURATION] [PORT] [OPTIONS]
Options (client):
  -t SECS        Test duration (default 10; same as the positional DURATION)
  -p PORT        Server port (default 5201; same as the positional PORT)
  -u             UDP test: reports throughput, jitter and packet loss
  -b RATE        UDP target bitrate, e.g. 50M (default 50M)
  -P N           Parallel streams (default 1)
  --reverse      Also test the opposite direction (server to client)
  --bufferbloat  Compare ping latency idle vs. under load (needs the server to be
                 reachable by ping) and grade the difference
  --json         Machine-readable output (needs jq)
Positional order is DURATION then PORT. Only test hosts you control.
Exit: 0 ok, 1 warnings (loss, bufferbloat), 2 failure.
EOF
}

[[ "${1:-}" == -h || "${1:-}" == --help || $# -eq 0 ]] && { usage; exit 0; }
need iperf3 'install iperf3'
MODE="$1"; shift

case "$MODE" in
    server)
        PORT="${1:-5201}"; is_uint "$PORT" || die "$EX_USAGE" 'PORT must be an integer'
        exec iperf3 -s -p "$PORT" ;;
    client) ;;
    *) usage >&2; exit "$EX_USAGE" ;;
esac

extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
HOST="${1:-}"; [[ -n "$HOST" ]] || { usage >&2; exit "$EX_USAGE"; }; shift
DURATION=10; PORT=5201; REVERSE=0; UDP=0; RATE=50M; STREAMS=1; BLOAT=0; POSN=0
while (($#)); do
    case "$1" in
        -t) DURATION="${2:-}"; shift ;;
        -p) PORT="${2:-}"; shift ;;
        -u) UDP=1 ;;
        -b) RATE="${2:-}"; shift ;;
        -P) STREAMS="${2:-}"; shift ;;
        --reverse) REVERSE=1 ;;
        --bufferbloat) BLOAT=1 ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POSN=$((POSN+1))
           case "$POSN" in 1) DURATION="$1" ;; 2) PORT="$1" ;; *) die "$EX_USAGE" "Unexpected argument: $1" ;; esac ;;
    esac
    shift
done
if ! { is_pos_int "$DURATION" && is_uint "$PORT" && is_pos_int "$STREAMS"; }; then
    die "$EX_USAGE" 'DURATION, PORT and -P must be positive integers'
fi
if (( JSON )) && ! have jq; then die "$EX_UNAVAIL" '--json needs jq'; fi
USE_JSON_PARSE=0; have jq && USE_JSON_PARSE=1

BASE=(iperf3 -c "$HOST" -t "$DURATION" -p "$PORT" -P "$STREAMS")
(( UDP )) && BASE+=(-u -b "$RATE")

ping_avg() { sed -n 's|.*= [0-9.]*/\([0-9.]*\)/.*|\1|p' | head -n1; }

IDLE_MS=''
if (( BLOAT )); then
    need ping
    IDLE_MS=$(ping -c 5 -i 0.2 -W 2 "$HOST" 2>/dev/null | ping_avg)
    [[ -n "$IDLE_MS" ]] || die "$EX_FAIL" "Cannot ping $HOST; the bufferbloat test needs ICMP replies"
fi

# run_direction LABEL KEY [EXTRA iperf3 flags]: runs one test and records checks.
run_direction() {
    local label="$1" key="$2"; shift 2
    local pingfile="" ppid="" out rc loaded=''
    if (( BLOAT )); then
        pingfile=$(mktemp)
        ping -w "$DURATION" -i 0.2 -W 2 "$HOST" > "$pingfile" 2>&1 &
        ppid=$!
    fi
    if (( USE_JSON_PARSE )); then out=$("${BASE[@]}" -J "$@" 2>&1); rc=$?
    else
        "${BASE[@]}" "$@"; rc=$?
        if (( rc == 0 )); then add_check pass "$label" 'completed (install jq for a parsed summary)'
        else add_check fail "$label" "iperf3 exited with $rc"; fi
        [[ -n "$ppid" ]] && { wait "$ppid" 2>/dev/null; rm -f "$pingfile"; }
        return
    fi
    if [[ -n "$ppid" ]]; then wait "$ppid" 2>/dev/null; loaded=$(ping_avg < "$pingfile"); rm -f "$pingfile"; fi

    local err; err=$(jq -r '.error // empty' <<< "$out" 2>/dev/null)
    if (( rc != 0 )) || [[ -n "$err" ]]; then
        add_check fail "$label" "${err:-iperf3 failed (exit $rc): $(head -n1 <<< "$out")}"; return
    fi
    local mbps detail
    if (( UDP )); then
        local bps jitter lostp lostn pkts
        read -r bps jitter lostp lostn pkts < <(jq -r '.end.sum | [.bits_per_second, .jitter_ms, .lost_percent, .lost_packets, .packets] | @tsv' <<< "$out")
        mbps=$(awk -v b="$bps" 'BEGIN{printf "%.1f", b/1e6}')
        detail=$(printf '%s Mbps, jitter %.2f ms, loss %.2f%% (%s/%s packets)' "$mbps" "$jitter" "$lostp" "$lostn" "$pkts")
        set_metric "${key}_mbps" "$mbps"; set_metric "${key}_jitter_ms" "$(printf '%.3f' "$jitter")"; set_metric "${key}_loss_pct" "$(printf '%.3f' "$lostp")"
        if awk -v l="$lostp" 'BEGIN{exit !(l>=10)}'; then add_check fail "$label" "$detail"
        elif awk -v l="$lostp" 'BEGIN{exit !(l>=1)}'; then add_check warn "$label" "$detail"
        else add_check pass "$label" "$detail"; fi
    else
        local sent rcv retr
        read -r sent retr rcv < <(jq -r '[.end.sum_sent.bits_per_second, (.end.sum_sent.retransmits // 0), .end.sum_received.bits_per_second] | @tsv' <<< "$out")
        mbps=$(awk -v b="$rcv" 'BEGIN{printf "%.1f", b/1e6}')
        detail="$mbps Mbps received ($(awk -v b="$sent" 'BEGIN{printf "%.1f", b/1e6}') Mbps sent), $retr retransmits"
        set_metric "${key}_mbps" "$mbps"; set_metric "${key}_retransmits" "$retr"
        if (( retr > 100 )); then add_check warn "$label" "$detail (many retransmits: congestion, Wi-Fi retries or a duplex mismatch)"
        else add_check pass "$label" "$detail"; fi
    fi
    if [[ -n "$loaded" ]]; then
        local delta grade
        delta=$(awk -v l="$loaded" -v i="$IDLE_MS" 'BEGIN{d=l-i; printf "%.0f", (d<0?0:d)}')
        if (( delta < 30 )); then grade=A; elif (( delta < 60 )); then grade=B; elif (( delta < 200 )); then grade=C; else grade=D; fi
        set_metric "${key}_bufferbloat_ms" "$delta"
        local msg="idle ${IDLE_MS} ms, loaded ${loaded} ms (+${delta} ms) grade $grade"
        if [[ "$grade" == A || "$grade" == B ]]; then add_check pass "Latency under load ($key)" "$msg"
        elif [[ "$grade" == C ]]; then add_check warn "Latency under load ($key)" "$msg (bufferbloat: consider SQM/fq_codel)"
        else add_check fail "Latency under load ($key)" "$msg (severe bufferbloat)"; fi
    fi
}

report_init "Throughput test to $HOST:$PORT ($( ((UDP)) && echo "UDP $RATE" || echo TCP ), ${STREAMS} stream(s), ${DURATION}s)"
run_direction 'Upload (client to server)' upload
(( REVERSE )) && run_direction 'Download (server to client)' download -R
report_finish
