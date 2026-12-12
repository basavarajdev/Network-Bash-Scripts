#!/usr/bin/env bash
# Passive deauth/disassociation watcher with reason decoding and burst detection.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: sudo $0 [OPTIONS] [INTERFACE] [CHANNEL] [LOGFILE]
       $0 --replay CAPTURE.pcap [OPTIONS]
Passively logs deauthentication/disassociation frames with the decoded reason
code. It never transmits. A burst alert fires when BURST or more frames involve
the same BSSID within WINDOW seconds; this is a hint, not proof, of an attack
(roaming, AP load shedding and driver quirks produce similar frames).
Options:
  --replay FILE   Analyse an existing capture offline (no root, no monitor mode)
  --beacons       Also log the first beacon seen for each BSSID/SSID pair
  --burst N       Frames that trigger an alert (default 10)
  --window SECS   Sliding window for bursts (default 10)
  --json          One JSON object per event (JSONL)
CHANNEL defaults to 6; LOGFILE to deauth_watch_<timestamp>.log. A summary is
printed when the watch ends.
EOF
}

# reason_text CODE: IEEE 802.11 reason code description
reason_text() {
    case "$1" in
        1) echo 'unspecified' ;;
        2) echo 'previous authentication no longer valid' ;;
        3) echo 'station is leaving the BSS (deauth)' ;;
        4) echo 'inactivity timeout' ;;
        5) echo 'AP unable to handle all associated stations' ;;
        6) echo 'class 2 frame from non-authenticated station' ;;
        7) echo 'class 3 frame from non-associated station' ;;
        8) echo 'station is leaving the BSS (disassoc)' ;;
        9) echo 'station not authenticated yet' ;;
        14) echo 'MIC failure' ;;
        15) echo '4-way handshake timeout (wrong passphrase or poor link)' ;;
        16) echo 'group key handshake timeout' ;;
        17) echo 'IE in 4-way handshake differs' ;;
        23) echo 'IEEE 802.1X authentication failed' ;;
        34) echo 'excessive frames lacking ACK (poor link conditions)' ;;
        45) echo 'peer unreachable' ;;
        *) echo 'see IEEE 802.11 reason codes' ;;
    esac
}

# norm_subtype VALUE: tshark prints 0x0c / 0x000c or 12 depending on version
norm_subtype() {
    local v="${1,,}"
    if [[ "$v" == 0x* ]]; then echo $((v)); elif [[ "$v" =~ ^[0-9]+$ ]]; then echo $((10#$v)); else echo -1; fi
}

# ssid_text VALUE: newer tshark prints wlan.ssid as hex bytes; decode when it is clean hex
ssid_text() {
    local h="$1" out='' i
    if [[ "$h" =~ ^([0-9a-fA-F]{2})+$ ]]; then
        for ((i=0; i<${#h}; i+=2)); do printf -v out '%s\\x%s' "$out" "${h:i:2}"; done
        printf -v out '%b' "$out"
        [[ "$out" =~ ^[[:print:]]+$ ]] && { printf '%s' "$out"; return; }
    fi
    printf '%s' "$h"
}

declare -gA CNT_TYPE=() CNT_REASON=() BURST_TS=() LAST_ALERT=() SEEN_BEACON=()
EVENTS=0; ALERTS=0

emit() {
    printf '%s\n' "$1"
    [[ -n "${LOG_FILE:-}" ]] && printf '%s\n' "$1" >> "$LOG_FILE"
}

# process_events: reads "epoch|subtype|sa|da|bssid|ssid|reason" lines from stdin.
# Honors BURST, WINDOW, SHOW_BEACONS, JSON, LOG_FILE.
process_events() {
    local epoch subtype sa da bssid ssid reason kind now stamp rtext key ts keep count
    while IFS='|' read -r epoch subtype sa da bssid ssid reason; do
        [[ -n "$epoch" ]] || continue
        now=${epoch%.*}
        case "$(norm_subtype "$subtype")" in
            12) kind=deauth ;;
            10) kind=disassoc ;;
            8) [[ "${SHOW_BEACONS:-0}" == 1 && -n "$ssid" ]] || continue
               ssid=$(ssid_text "$ssid")
               key="$bssid|$ssid"; [[ -z "${SEEN_BEACON[$key]:-}" ]] || continue
               SEEN_BEACON[$key]=1; kind=beacon ;;
            *) continue ;;
        esac
        printf -v stamp '%(%FT%T)T' "$now"
        if [[ "$kind" == beacon ]]; then
            if (( JSON )); then emit "{\"time\":\"$stamp\",\"event\":\"beacon\",\"bssid\":$(json_str "$bssid"),\"ssid\":$(json_str "$ssid")}"
            else emit "$stamp BEACON ssid=$ssid bssid=${bssid:-?}"; fi
            continue
        fi
        EVENTS=$((EVENTS+1)); CNT_TYPE[$kind]=$(( ${CNT_TYPE[$kind]:-0} + 1 ))
        reason="${reason:-?}"; rtext=''
        if [[ "$reason" =~ ^[0-9]+$ ]]; then
            CNT_REASON[$reason]=$(( ${CNT_REASON[$reason]:-0} + 1 )); rtext=$(reason_text "$reason")
        elif [[ "$reason" == 0x* ]]; then
            reason=$((reason)); CNT_REASON[$reason]=$(( ${CNT_REASON[$reason]:-0} + 1 )); rtext=$(reason_text "$reason")
        fi
        if (( JSON )); then
            emit "{\"time\":\"$stamp\",\"event\":\"$kind\",\"src\":$(json_str "$sa"),\"dst\":$(json_str "$da"),\"bssid\":$(json_str "$bssid"),\"reason\":$(json_val "$reason"),\"reason_text\":$(json_str "$rtext")}"
        else
            emit "$stamp ${kind^^} src=${sa:-?} dst=${da:-?} bssid=${bssid:-?} reason=$reason${rtext:+ ($rtext)}"
        fi
        # sliding-window burst detection per BSSID
        key="${bssid:-${sa:-unknown}}"; keep=''; count=0
        for ts in ${BURST_TS[$key]:-} "$now"; do
            if (( now - ts <= WINDOW )); then keep+="$ts "; count=$((count+1)); fi
        done
        BURST_TS[$key]="$keep"
        if (( count >= BURST )) && (( now - ${LAST_ALERT[$key]:-0} >= WINDOW )); then
            LAST_ALERT[$key]=$now; ALERTS=$((ALERTS+1))
            if (( JSON )); then emit "{\"time\":\"$stamp\",\"event\":\"alert\",\"bssid\":$(json_str "$key"),\"frames\":$count,\"window_s\":$WINDOW}"
            else emit "$stamp ALERT $count deauth/disassoc frames involving $key within ${WINDOW}s (possible deauth flood, or a roaming/load event)"; fi
        fi
    done
}

print_summary() {
    local k
    (( JSON )) && return 0
    printf '\nSummary: %d deauth/disassoc frame(s), %d burst alert(s)\n' "$EVENTS" "$ALERTS"
    for k in "${!CNT_TYPE[@]}"; do printf '  %-9s %d\n' "$k" "${CNT_TYPE[$k]}"; done
    for k in $(printf '%s\n' "${!CNT_REASON[@]}" | sort -n); do printf '  reason %-3s %-4d %s\n' "$k" "${CNT_REASON[$k]}" "$(reason_text "$k")"; done
}

main() {
    set -uo pipefail
    local REPLAY='' CHANNEL=6 POS=() IFACE ORIG_TYPE FILTER
    BURST=10; WINDOW=10; SHOW_BEACONS=0; LOG_FILE=''
    extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
    while (($#)); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --replay) REPLAY="${2:-}"; shift ;;
            --beacons) SHOW_BEACONS=1 ;;
            --burst) BURST="${2:-}"; shift ;;
            --window) WINDOW="${2:-}"; shift ;;
            -*) die "$EX_USAGE" "Unknown option: $1" ;;
            *) POS+=("$1") ;;
        esac
        shift
    done
    if ! { is_pos_int "$BURST" && is_pos_int "$WINDOW"; }; then die "$EX_USAGE" '--burst and --window must be positive integers'; fi
    need tshark

    FILTER='wlan.fc.type_subtype==0x0c || wlan.fc.type_subtype==0x0a'
    (( SHOW_BEACONS )) && FILTER+=' || wlan.fc.type_subtype==0x08'
    local FIELDS=(-e frame.time_epoch -e wlan.fc.type_subtype -e wlan.sa -e wlan.da -e wlan.bssid -e wlan.ssid -e wlan.fixed.reason_code)

    if [[ -n "$REPLAY" ]]; then
        [[ -f "$REPLAY" ]] || die "$EX_USAGE" "Capture not found: $REPLAY"
        LOG_FILE="${POS[0]:-}"
        process_events < <(tshark -r "$REPLAY" -n -Y "$FILTER" -T fields -E separator='|' "${FIELDS[@]}" 2>/dev/null)
        print_summary
        exit 0
    fi

    require_root; need iw; need ip
    IFACE=$(resolve_wifi_iface "${POS[0]:-}")
    CHANNEL="${POS[1]:-6}"
    LOG_FILE="${POS[2]:-deauth_watch_$(date +%Y%m%d_%H%M%S).log}"
    is_pos_int "$CHANNEL" || die "$EX_USAGE" 'Channel must be a positive integer'
    require_iface "$IFACE"

    ORIG_TYPE=$(iw dev "$IFACE" info | awk '/type/{print $2; exit}')
    TSHARK_PID=''
    restore() {
        [[ -n "$TSHARK_PID" ]] && kill "$TSHARK_PID" 2>/dev/null
        ip link set "$IFACE" down 2>/dev/null || true
        iw dev "$IFACE" set type "${ORIG_TYPE:-managed}" 2>/dev/null || true
        ip link set "$IFACE" up 2>/dev/null || true
    }
    trap restore EXIT
    trap 'print_summary; exit 0' INT TERM
    ip link set "$IFACE" down
    iw dev "$IFACE" set type monitor
    ip link set "$IFACE" up
    iw dev "$IFACE" set channel "$CHANNEL"
    (( JSON )) || echo "Watching passively on $IFACE channel $CHANNEL; log: $LOG_FILE (Ctrl+C to stop; burst=$BURST/${WINDOW}s)" >&2
    printf '# started %s iface=%s channel=%s\n' "$(date -Is)" "$IFACE" "$CHANNEL" >> "$LOG_FILE"
    exec 3< <(tshark -i "$IFACE" -l -n -Y "$FILTER" -T fields -E separator='|' "${FIELDS[@]}" 2>/dev/null)
    TSHARK_PID=$!
    process_events <&3
    print_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
