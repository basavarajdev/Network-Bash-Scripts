#!/usr/bin/env bash
# Wi-Fi link health for the associated station: signal, bitrates, retries, beacon loss, roaming.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [INTERFACE]
Reports link quality of the current association using 'iw dev IF link' and
'station dump': signal (and average), tx/rx bitrate, retry and failure ratios,
beacon loss and connection time. A good signal with a high retry ratio points to
interference or hidden nodes rather than distance.
Options:
  --watch SECS   Sample every SECS seconds and print one line per sample, flagging
                 roams (BSSID changes) and disconnects. Ctrl+C stops.
  -c COUNT       With --watch: stop after COUNT samples
  --json         Machine-readable output (single-shot mode)
INTERFACE defaults to \$WIFI_IFACE or the first wireless interface.
Exit (single shot): 0 ok, 1 warnings, 2 not associated or poor link.
EOF
}

WATCH=0; COUNT=0; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --watch) WATCH="${2:-}"; is_pos_int "$WATCH" || die "$EX_USAGE" '--watch needs a positive integer'; shift ;;
        -c) COUNT="${2:-}"; is_uint "$COUNT" || die "$EX_USAGE" '-c needs a non-negative integer'; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
need iw
IFACE=$(resolve_wifi_iface "${POS[0]:-}")
require_iface "$IFACE"

# read_link: fills L_* (iw link) and S_* (station dump) globals; returns 1 when not associated.
read_link() {
    local link st
    link=$(iw dev "$IFACE" link 2>&1)
    L_BSSID=''; L_SSID=''; L_FREQ=''; L_SIGNAL=''; L_TX=''; L_RX=''; L_TXDESC=''
    S_RETRIES=''; S_FAILED=''; S_TXPKTS=''; S_BLOSS=''; S_CONN=''; S_AVG=''
    [[ "$link" == Connected* ]] || return 1
    L_BSSID=$(awk '/^Connected to/{print $3; exit}' <<< "$link")
    L_SSID=$(sed -n 's/^[[:space:]]*SSID: //p' <<< "$link" | head -n1)
    L_FREQ=$(awk '/freq:/{print int($2); exit}' <<< "$link")
    L_SIGNAL=$(awk '/signal:/{print int($2); exit}' <<< "$link")
    L_TX=$(awk '/tx bitrate:/{print $3; exit}' <<< "$link")
    L_RX=$(awk '/rx bitrate:/{print $3; exit}' <<< "$link")
    L_TXDESC=$(sed -n 's/^[[:space:]]*tx bitrate: [0-9.]* MBit\/s *//p' <<< "$link" | head -n1)
    st=$(iw dev "$IFACE" station dump 2>/dev/null)
    S_RETRIES=$(awk '/tx retries:/{print $3; exit}' <<< "$st")
    S_FAILED=$(awk '/tx failed:/{print $3; exit}' <<< "$st")
    S_TXPKTS=$(awk '/tx packets:/{print $3; exit}' <<< "$st")
    S_BLOSS=$(awk '/beacon loss:/{print $3; exit}' <<< "$st")
    S_CONN=$(awk '/connected time:/{print $3; exit}' <<< "$st")
    S_AVG=$(awk '/signal avg:/{print int($3); exit}' <<< "$st")
    return 0
}

pct() { awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{printf "%.1f", (b>0 ? 100*a/b : 0)}'; }

if (( WATCH )); then
    ROAMS=0; PREV_BSSID=''; PREV_R=0; PREV_P=0; N=0
    printf '%-20s %-18s %-7s %-9s %-8s %s\n' TIME BSSID SIGNAL TXRATE RETRY% EVENT
    trap 'printf "Stopped: %d samples, %d roam(s)\n" "$N" "$ROAMS"; exit 0' INT TERM
    while true; do
        N=$((N+1)); TS=$(date +%FT%T)
        if read_link; then
            EVENT=''
            if [[ -n "$PREV_BSSID" && "$PREV_BSSID" != "$L_BSSID" ]]; then ROAMS=$((ROAMS+1)); EVENT="ROAM $PREV_BSSID -> $L_BSSID"; PREV_R=0; PREV_P=0; fi
            DR=$(( ${S_RETRIES:-0} - PREV_R )); DP=$(( ${S_TXPKTS:-0} - PREV_P ))
            (( DR < 0 || DP < 0 )) && { DR=0; DP=0; }
            printf '%-20s %-18s %-7s %-9s %-8s %s\n' "$TS" "$L_BSSID" "${L_SIGNAL} dBm" "${L_TX:-?} Mb/s" "$(pct "$DR" "$DP")" "$EVENT"
            PREV_BSSID="$L_BSSID"; PREV_R=${S_RETRIES:-0}; PREV_P=${S_TXPKTS:-0}
        else
            printf '%-20s %-18s %-7s %-9s %-8s %s\n' "$TS" '-' '-' '-' '-' 'DISCONNECTED'
            PREV_BSSID=''; PREV_R=0; PREV_P=0
        fi
        (( COUNT > 0 && N >= COUNT )) && { printf 'Finished: %d samples, %d roam(s)\n' "$N" "$ROAMS"; exit 0; }
        sleep "$WATCH" & wait $!
    done
fi

report_init "Wi-Fi link health for $IFACE"
if ! read_link; then
    add_check fail 'Association' "$IFACE is not associated with an access point"
    report_finish
fi
add_check pass 'Association' "${L_SSID:-?} (${L_BSSID}) on ${L_FREQ:-?} MHz"
set_metric freq_mhz "${L_FREQ:-0}"

SIG="${S_AVG:-$L_SIGNAL}"
if [[ -z "$SIG" ]]; then add_check info 'Signal' 'not reported'
else
    set_metric signal_dbm "$SIG"
    if (( SIG <= -82 )); then add_check fail 'Signal' "${SIG} dBm (unusable; expect drops)"
    elif (( SIG <= -75 )); then add_check warn 'Signal' "${SIG} dBm (weak; low rates and retries likely)"
    elif (( SIG <= -67 )); then add_check pass 'Signal' "${SIG} dBm (fair)"
    else add_check pass 'Signal' "${SIG} dBm (good)"; fi
fi
[[ -n "$L_TX" ]] && { add_check info 'Bitrate' "tx ${L_TX} Mb/s ${L_TXDESC}, rx ${L_RX:-?} Mb/s"; set_metric tx_mbps "$L_TX"; }

if [[ -n "$S_TXPKTS" && "${S_TXPKTS:-0}" -gt 100 ]]; then
    RP=$(pct "$S_RETRIES" "$S_TXPKTS"); FP=$(pct "$S_FAILED" "$S_TXPKTS")
    set_metric tx_retry_pct "$RP"; set_metric tx_failed_pct "$FP"
    if awk -v r="$RP" 'BEGIN{exit !(r>=25)}'; then add_check fail 'Retries' "${RP}% of tx packets retried (heavy interference or hidden nodes)"
    elif awk -v r="$RP" 'BEGIN{exit !(r>=10)}'; then add_check warn 'Retries' "${RP}% of tx packets retried"
    else add_check pass 'Retries' "${RP}% of tx packets retried"; fi
    if awk -v r="$FP" 'BEGIN{exit !(r>=1)}'; then add_check warn 'Tx failures' "${FP}% of tx packets failed"; fi
else add_check info 'Retries' 'not enough tx packets to compute a ratio (or station stats unavailable)'; fi

if [[ -n "$S_BLOSS" ]]; then
    set_metric beacon_loss "$S_BLOSS"
    if (( S_BLOSS > 0 )); then add_check warn 'Beacon loss' "$S_BLOSS beacons lost (roaming or interference)"; else add_check pass 'Beacon loss' 'none'; fi
fi
[[ -n "$S_CONN" ]] && add_check info 'Connected time' "${S_CONN} s"
report_finish
