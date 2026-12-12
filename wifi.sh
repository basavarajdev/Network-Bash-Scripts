#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
IFACE="${WIFI_IFACE:-}"
usage() {
    cat <<EOF
Usage: $0 [-i INTERFACE] COMMAND [ARGS]
INTERFACE defaults to \$WIFI_IFACE or the first wireless interface.
Commands:
  status                    Show interface status and current link
  interfaces                List wireless interfaces
  channels                  List common Wi-Fi channels
  capture [CHANNEL] [SECS]  Capture packets to data/raw (requires tshark/root)
  analyze PCAP [--json]     Analyse a capture: protocol hierarchy, retry rate, management
                            frames, deauth/disassoc, EAPOL handshakes, signal, top talkers
  monitor on [CHANNEL]      Enable monitor mode
  monitor off               Restore managed mode
EOF
}
fail() { echo "Error: $*" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"; }
while [[ "${1:-}" == -i || "${1:-}" == --iface ]]; do
    [[ -n "${2:-}" ]] || fail 'Interface name required after -i'
    IFACE="$2"; shift 2
done
COMMAND="${1:-help}"; if [[ $# -gt 0 ]]; then shift; fi
case "$COMMAND" in
    status|monitor|capture) [[ -n "$IFACE" ]] || IFACE=$(resolve_wifi_iface "") ;;
esac
case "$COMMAND" in
    help|-h|--help) usage ;;
    interfaces) require iw; iw dev | awk '/Interface/{print $2}' ;;
    status)
        require iw
        iw dev "$IFACE" info || fail "Wireless interface not found: $IFACE"
        iw dev "$IFACE" link || true
        ;;
    channels)
        printf '2.4 GHz: channels 1-13 (channel 14 is region-restricted)\n5 GHz: check regulatory/DFS support with iw list\n6 GHz: requires compatible hardware and regional support\n'
        ;;
    monitor)
        ACTION="${1:-}"
        [[ $EUID -eq 0 ]] || fail 'Monitor mode changes require root'
        require iw; require ip
        ip link set "$IFACE" down
        case "$ACTION" in
            on) iw dev "$IFACE" set type monitor; ip link set "$IFACE" up; iw dev "$IFACE" set channel "${2:-11}" ;;
            off) iw dev "$IFACE" set type managed; ip link set "$IFACE" up ;;
            *) usage >&2; exit 2 ;;
        esac
        ;;
    capture)
        [[ $EUID -eq 0 ]] || fail 'Capture requires root'
        require iw; require ip; require tshark
        CHANNEL="${1:-11}"; DURATION="${2:-0}"
        [[ "$CHANNEL" =~ ^[0-9]+$ && "$DURATION" =~ ^[0-9]+$ ]] || fail 'Channel and duration must be non-negative integers'
        OUTDIR="$SCRIPT_DIR/data/raw"; mkdir -p "$OUTDIR"
        OUT="$OUTDIR/monitor_ch${CHANNEL}_$(date +%Y-%m-%d_%H.%M.%S).pcap"
        TMP="$(mktemp --suffix=.pcap)"
        restore() {
            kill "$CAP_PID" 2>/dev/null || true
            wait "$CAP_PID" 2>/dev/null || true
            ip link set "$IFACE" down 2>/dev/null || true
            iw dev "$IFACE" set type managed 2>/dev/null || true
            ip link set "$IFACE" up 2>/dev/null || true
            if [[ -s "$TMP" ]]; then mv "$TMP" "$OUT"; else rm -f "$TMP"; fi
            echo "Capture saved to $OUT"
        }
        ip link set "$IFACE" down; iw dev "$IFACE" set type monitor
        ip link set "$IFACE" up; iw dev "$IFACE" set channel "$CHANNEL"
        if [[ "$DURATION" -gt 0 ]]; then tshark -i "$IFACE" -w "$TMP" -a "duration:$DURATION" -q &
        else tshark -i "$IFACE" -w "$TMP" -q & fi
        CAP_PID=$!; trap restore EXIT INT TERM
        wait "$CAP_PID" || true
        ;;
    analyze)
        extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
        PCAP="${1:-}"; [[ -f "$PCAP" ]] || fail 'Usage: wifi.sh analyze FILE.pcap [--json]'
        require tshark
        if (( ! JSON )); then
            echo '== Protocol hierarchy =='; tshark -r "$PCAP" -q -z io,phs 2>/dev/null; echo
        fi
        # one tshark pass; fields: type subtype retry transmitter signal eapol-msg bssid
        STATS=$(tshark -r "$PCAP" -n -T fields -E separator='|' -e wlan.fc.type -e wlan.fc.type_subtype -e wlan.fc.retry \
            -e wlan.ta -e radiotap.dbm_antsignal -e wlan_rsna_eapol.keydes.msgnr 2>/dev/null | awk -F'|' '
            function sub_id(v,   i, d, r) {
                v = tolower(v); if (v !~ /^0x/) return v + 0
                r = 0; for (i = 3; i <= length(v); i++) { d = index("0123456789abcdef", substr(v, i, 1)) - 1; r = r * 16 + d }
                return r }
            { if ($1 == "") next; n++
              if ($3 == "1") retry++
              t = $1 + 0; st = sub_id($2)
              if (t == 0) { mgmt++
                if (st == 12) deauth++; else if (st == 10) disassoc++; else if (st == 8) beacon++
                else if (st == 4) probereq++; else if (st == 5) proberesp++
                else if (st == 11) auth++; else if (st == 0 || st == 2) assoc++ }
              else if (t == 1) ctrl++; else if (t == 2) data++
              if ($4 != "") tx[$4]++
              if ($5 != "") { split($5, sg, ","); v = sg[1] + 0; ss += v; sn++; if (sn == 1 || v < smin) smin = v; if (sn == 1 || v > smax) smax = v }
              if ($6 != "") { m = $6 + 0; if (m >= 1 && m <= 4) eap[m]++ } }
            END {
              printf "total=%d retry=%d mgmt=%d ctrl=%d data=%d beacon=%d probereq=%d proberesp=%d auth=%d assoc=%d deauth=%d disassoc=%d\n", n, retry, mgmt, ctrl, data, beacon, probereq, proberesp, auth, assoc, deauth, disassoc
              printf "eapol=%d,%d,%d,%d\n", eap[1], eap[2], eap[3], eap[4]
              if (sn > 0) printf "signal=%.0f,%d,%d\n", ss / sn, smin, smax
              for (a in tx) printf "tx=%s,%d\n", a, tx[a]
            }')
        declare -A ST=()
        read -ra KVS <<< "$(grep '^total=' <<< "$STATS")"
        for KV in "${KVS[@]}"; do ST[${KV%%=*}]=${KV#*=}; done
        TOTAL=${ST[total]:-0}; RETRY=${ST[retry]:-0}; DEAUTH=${ST[deauth]:-0}; DISASSOC=${ST[disassoc]:-0}
        report_init "802.11 capture analysis: $(basename "$PCAP")"
        if (( TOTAL == 0 )); then add_check fail 'Frames' 'no 802.11 frames found (is this a monitor-mode capture?)'; report_finish; fi
        add_check info 'Frames' "$TOTAL total: ${ST[mgmt]:-0} management, ${ST[ctrl]:-0} control, ${ST[data]:-0} data (${ST[beacon]:-0} beacons, ${ST[probereq]:-0} probe requests, ${ST[proberesp]:-0} probe responses)"
        set_metric frames "$TOTAL"
        RP=$(awk -v r="$RETRY" -v t="$TOTAL" 'BEGIN{printf "%.1f", 100*r/t}'); set_metric retry_pct "$RP"
        if awk -v r="$RP" 'BEGIN{exit !(r>=25)}'; then add_check fail 'Retry rate' "${RP}% of frames have the retry bit set (heavy interference/contention)"
        elif awk -v r="$RP" 'BEGIN{exit !(r>=10)}'; then add_check warn 'Retry rate' "${RP}% of frames have the retry bit set"
        else add_check pass 'Retry rate' "${RP}% of frames have the retry bit set"; fi
        DD=$((DEAUTH+DISASSOC)); set_metric deauth_disassoc "$DD"
        if (( DD >= 10 )); then add_check warn 'Deauth/disassoc' "$DEAUTH deauth + $DISASSOC disassoc frames (see deauth_watch.sh --replay for bursts and reason codes)"
        else add_check info 'Deauth/disassoc' "$DEAUTH deauth + $DISASSOC disassoc frames"; fi
        IFS=, read -r E1 E2 E3 E4 <<< "$(sed -n 's/^eapol=//p' <<< "$STATS")"
        if (( ${E1:-0} + ${E2:-0} + ${E3:-0} + ${E4:-0} == 0 )); then add_check info 'EAPOL handshake' 'no EAPOL frames (no association captured, or encrypted/open traffic only)'
        elif (( ${E4:-0} < ${E1:-0} )); then add_check warn 'EAPOL handshake' "msgs 1/2/3/4 = $E1/$E2/$E3/$E4: $((E1-E4)) handshake attempt(s) did not complete (wrong passphrase, weak signal or missed frames)"
        else add_check pass 'EAPOL handshake' "msgs 1/2/3/4 = $E1/$E2/$E3/$E4"; fi
        SIG=$(sed -n 's/^signal=//p' <<< "$STATS")
        if [[ -n "$SIG" ]]; then IFS=, read -r SAVG SMIN SMAX <<< "$SIG"; add_check info 'Signal (radiotap)' "avg $SAVG dBm, min $SMIN, max $SMAX"; set_metric signal_avg_dbm "$SAVG"; fi
        TOP=$(sed -n 's/^tx=//p' <<< "$STATS" | sort -t, -k2,2nr | head -n5 | awk -F, '{printf "%s%s (%d)", (NR>1?", ":""), $1, $2}')
        [[ -n "$TOP" ]] && add_check info 'Top transmitters' "$TOP"
        report_finish
        ;;
    *) echo "Unknown command: $COMMAND" >&2; usage >&2; exit 2 ;;
esac