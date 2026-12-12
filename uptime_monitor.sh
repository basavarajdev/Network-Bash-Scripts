#!/usr/bin/env bash
# Multi-layer connectivity monitor: gateway, target ping, DNS and optional HTTP probes with outage log.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [TARGET] [INTERVAL_SECONDS] [LOGFILE]
Every interval probes several layers so an outage can be localised:
  gateway  default gateway ping      target  TARGET ping (default 1.1.1.1)
  dns      system resolver lookup    http    optional URL fetch
Events (OUTAGE_START/OUTAGE_END with a diagnosis) go to LOGFILE (default
uptime_monitor.log). Ctrl+C stops and prints a latency/loss summary.
Options:
  -c COUNT       Stop after COUNT cycles (default: run until interrupted)
  --dns NAME     Name for the DNS probe (default example.com)
  --no-dns       Disable the DNS probe
  --http URL     Add an HTTP probe (2xx/3xx = up)
  --gateway IP   Gateway to probe (default: auto-detect)
  --no-gateway   Disable the gateway probe
  --csv FILE     Append one row per probe: timestamp,layer,ok,value_ms
  --max-log BYTES  Rotate LOGFILE to LOGFILE.1 beyond this size (default 5242880)
  --json         Print the final summary as JSON
Exit: 0 no failures, 1 some probes failed, 2 a layer lost >=20% of its probes.
EOF
}

COUNT=0; DNS_NAME=example.com; HTTP_URL=''; GW=''; USE_GW=1; CSV=''; MAXLOG=5242880; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -c) COUNT="${2:-}"; shift ;;
        --dns) DNS_NAME="${2:-}"; shift ;;
        --no-dns) DNS_NAME='' ;;
        --http) HTTP_URL="${2:-}"; shift ;;
        --gateway) GW="${2:-}"; shift ;;
        --no-gateway) USE_GW=0 ;;
        --csv) CSV="${2:-}"; shift ;;
        --max-log) MAXLOG="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
TARGET="${POS[0]:-1.1.1.1}"; INTERVAL="${POS[1]:-5}"; LOG="${POS[2]:-uptime_monitor.log}"
is_pos_int "$INTERVAL" || die "$EX_USAGE" 'Interval must be a positive integer'
is_uint "$COUNT" || die "$EX_USAGE" '-c must be a non-negative integer'
is_pos_int "$MAXLOG" || die "$EX_USAGE" '--max-log must be a positive integer'
if (( USE_GW )) && [[ -z "$GW" ]]; then GW=$(default_gateway); fi
[[ -n "$GW" ]] || USE_GW=0
[[ -n "$HTTP_URL" ]] && need curl

LAYERS=(); (( USE_GW )) && LAYERS+=(gateway)
LAYERS+=(target); [[ -n "$DNS_NAME" ]] && LAYERS+=(dns); [[ -n "$HTTP_URL" ]] && LAYERS+=(http)

TMPDIR_M=$(mktemp -d); trap 'rm -rf "$TMPDIR_M"' EXIT
declare -A CHECKS=() FAILS=() OUT_START=() OUTAGES=() LONGEST=() LAST_OK=()
for L in "${LAYERS[@]}"; do CHECKS[$L]=0; FAILS[$L]=0; OUT_START[$L]=0; OUTAGES[$L]=0; LONGEST[$L]=0; LAST_OK[$L]=1; : > "$TMPDIR_M/$L"; done

log() {
    rotate_log "$LOG" "$MAXLOG"
    if (( JSON )); then printf '%s\n' "$1" >> "$LOG"; else printf '%s\n' "$1" | tee -a "$LOG"; fi
}

# probe LAYER -> sets P_OK (0/1) and P_MS (value in ms or empty)
probe() {
    P_OK=0; P_MS=''
    local t0 code
    case "$1" in
        gateway) if P_MS=$(ping_rtt "$GW" 2); then P_OK=1; : "${P_MS:=0}"; fi ;;
        target) if P_MS=$(ping_rtt "$TARGET" 2); then P_OK=1; : "${P_MS:=0}"; fi ;;
        dns)
            t0=$(date +%s%N)
            if getent ahosts "$DNS_NAME" >/dev/null 2>&1; then P_OK=1; P_MS=$(( ($(date +%s%N)-t0)/1000000 )); fi ;;
        http)
            read -r code P_MS < <(curl -s -o /dev/null -m 5 -w '%{http_code} %{time_total}\n' "$HTTP_URL" 2>/dev/null || echo '000 0')
            if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then P_OK=1; P_MS=$(awk -v t="${P_MS:-0}" 'BEGIN{printf "%.0f", t*1000}'); else P_MS=''; fi ;;
    esac
}

diagnose() { # explains a target outage using the other layers of the same cycle
    if (( USE_GW )) && (( ! LAST_OK[gateway] )); then echo 'local link or gateway is down'
    elif [[ -n "$DNS_NAME" ]] && (( ! LAST_OK[dns] )) && (( LAST_OK[target] )); then echo 'DNS failing while IP connectivity works'
    else echo 'gateway reachable: upstream/ISP/internet problem'; fi
}

CYCLE=0
summary() {
    local now L; now=$(date +%s)
    for L in "${LAYERS[@]}"; do
        if (( OUT_START[$L] )); then
            local d=$((now-OUT_START[$L])); (( d > LONGEST[$L] )) && LONGEST[$L]=$d
            log "OUTAGE_END $(date -Is) layer=$L duration=${d}s (open at exit)"
        fi
    done
    report_init "Stopped after ${CYCLE} cycle(s): target=$TARGET"
    local STAT sev
    for L in "${LAYERS[@]}"; do
        local c=${CHECKS[$L]} f=${FAILS[$L]} loss
        loss=$(awk -v f="$f" -v c="$c" 'BEGIN{printf "%.1f", (c? 100*f/c : 0)}')
        read -r _ MIN AVG MAX _ P95 JIT < <(num_stats < "$TMPDIR_M/$L")
        STAT="checks=$c failures=$f loss=${loss}%, outages=${OUTAGES[$L]} (longest ${LONGEST[$L]}s), latency min/avg/p95/max=${MIN}/${AVG}/${P95}/${MAX} ms, jitter ${JIT} ms"
        if (( f == 0 )); then sev=pass; elif awk -v l="$loss" 'BEGIN{exit !(l>=20)}'; then sev=fail; else sev=warn; fi
        add_check "$sev" "$L" "$STAT"
        set_metric "${L}_loss_pct" "$loss"; set_metric "${L}_avg_ms" "$AVG"; set_metric "${L}_p95_ms" "$P95"; set_metric "${L}_jitter_ms" "$JIT"; set_metric "${L}_outages" "${OUTAGES[$L]}"
    done
    report_finish
}
trap summary INT TERM

echo "Monitoring $TARGET every ${INTERVAL}s (layers: ${LAYERS[*]}); Ctrl+C to stop. Log: $LOG" >&2
while true; do
    CYCLE=$((CYCLE+1)); TS=$(date -Is)
    for L in "${LAYERS[@]}"; do
        probe "$L"; LAST_OK[$L]=$P_OK; CHECKS[$L]=$((CHECKS[$L]+1))
        [[ -n "$CSV" ]] && printf '%s,%s,%d,%s\n' "$TS" "$L" "$P_OK" "$P_MS" >> "$CSV"
        if (( P_OK )); then [[ -n "$P_MS" ]] && echo "$P_MS" >> "$TMPDIR_M/$L"; else FAILS[$L]=$((FAILS[$L]+1)); fi
    done
    for L in "${LAYERS[@]}"; do
        if (( LAST_OK[$L] )); then
            if (( OUT_START[$L] )); then
                D=$(( $(date +%s)-OUT_START[$L] )); (( D > LONGEST[$L] )) && LONGEST[$L]=$D
                log "OUTAGE_END $TS layer=$L duration=${D}s"; OUT_START[$L]=0
            fi
        elif (( ! OUT_START[$L] )); then
            OUT_START[$L]=$(date +%s); OUTAGES[$L]=$((OUTAGES[$L]+1))
            EXTRA=''; [[ "$L" == target ]] && EXTRA=" diagnosis=\"$(diagnose)\""
            log "OUTAGE_START $TS layer=$L target=$TARGET$EXTRA"
        fi
    done
    (( COUNT > 0 && CYCLE >= COUNT )) && summary
    sleep "$INTERVAL" & wait $!
done
