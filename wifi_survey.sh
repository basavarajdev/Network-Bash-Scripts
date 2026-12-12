#!/usr/bin/env bash
# Wi-Fi survey: nearby networks with channel, width, signal, security, load, plus channel advice.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [INTERFACE]
Lists nearby access points sorted by signal with channel, band, width, security
(open/WEP/WPA/WPA2/WPA3/OWE/Enterprise) and BSS load when advertised, then
summarises per-channel usage and recommends the least congested 2.4 GHz channel.
Without root, cached scan results are used (iw scan dump).
Options:
  --band 2.4|5|6   Only show one band
  --file FILE      Analyse saved 'iw dev IF scan' output instead of scanning
  --json           Machine-readable output
INTERFACE defaults to \$WIFI_IFACE or the first wireless interface.
EOF
}

BAND=''; FILE=''; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --band) BAND="${2:-}"; [[ "$BAND" =~ ^(2\.4|5|6)$ ]] || die "$EX_USAGE" '--band must be 2.4, 5 or 6'; shift ;;
        --file) FILE="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done

if [[ -n "$FILE" ]]; then
    [[ -f "$FILE" ]] || die "$EX_USAGE" "File not found: $FILE"
    SCAN=$(cat "$FILE"); IFACE="(file)"; NOTE=''
else
    need iw
    IFACE=$(resolve_wifi_iface "${POS[0]:-}")
    require_iface "$IFACE"
    NOTE=''
    if ! SCAN=$(iw dev "$IFACE" scan 2>&1); then
        SCAN_ERR="$SCAN"
        if SCAN=$(iw dev "$IFACE" scan dump 2>&1) && [[ -n "$SCAN" ]]; then NOTE='live scan needs root or an idle interface; showing cached results'
        else die "$EX_FAIL" "Scan failed: $SCAN_ERR (try sudo)"; fi
    fi
fi

# parse_scan: iw scan text -> TSV: bssid ssid channel band width signal security stations util ('-' = unknown)
parse_scan() {
    awk "$AWK_FREQ_FUNCS"'
    function reset() { freq=0; signal="-"; ssid=""; akm=""; hasrsn=0; haswpa=0; privacy=0; sta="-"; util="-"; ht40=0; vw=-1; sec="" }
    function flush(   w, security, s) {
        if (bssid == "") return
        w = 20; if (vw == 1) w = 80; else if (vw == 2 || vw == 3) w = 160; else if (ht40) w = 40
        if (akm ~ /OWE/) security = "OWE"
        else if (akm ~ /SAE/) security = (akm ~ /PSK/) ? "WPA2/WPA3-Personal" : "WPA3-SAE"
        else if (akm ~ /802\.1X/) security = "WPA2/3-Enterprise"
        else if (akm ~ /PSK/) security = haswpa ? "WPA/WPA2-PSK" : "WPA2-PSK"
        else if (hasrsn) security = "RSN"
        else if (haswpa) security = "WPA"
        else if (privacy) security = "WEP"
        else security = "Open"
        s = ssid; if (s == "" || s ~ /^(\\x00)+$/) s = "<hidden>"
        printf "%s\t%s\t%d\t%s\t%d\t%s\t%s\t%s\t%s\n", bssid, s, chan(freq), band(freq), w, signal, security, sta, util
    }
    /^BSS / { flush(); reset(); bssid=$2; sub(/\(.*/, "", bssid); next }
    /^\t[A-Za-z]/ { sec=$0; sub(/^\t/, "", sec); sub(/:.*/, "", sec) }
    /^\tfreq:/ { freq=$2 + 0 }
    /^\tsignal:/ { signal=$2 }
    /^\tSSID:/ { ssid=substr($0, index($0, "SSID:") + 6) }
    /^\tcapability:/ { if ($0 ~ /Privacy/) privacy=1 }
    sec == "RSN" { hasrsn=1; if ($0 ~ /Authentication suites:/) akm=substr($0, index($0, ":") + 2) }
    sec == "WPA" { haswpa=1 }
    sec == "BSS Load" && /station count:/ { sta=$NF }
    sec == "BSS Load" && /channel utilisation:/ { split($NF, u, "/"); if (u[2] > 0) util=int(u[1] * 100 / u[2] + 0.5) }
    sec == "HT operation" && /secondary channel offset:/ { if ($0 ~ /above|below/) ht40=1 }
    sec == "VHT operation" && /channel width:/ { vw=$4 + 0 }
    END { flush() }'
}

# overlap_scores: TSV on stdin -> "channel score" for 2.4 GHz channels 1, 6, 11 (lower is better).
# An AP within 4 channels overlaps; strong APs weigh more than faint ones.
overlap_scores() {
    awk -F'\t' '
        $4 == "2.4" { n++; ch[n]=$3; sg[n]=$6 + 0 }
        END { for (c = 1; c <= 11; c += 5) { s = 0
                for (i = 1; i <= n; i++) { d = ch[i] - c; if (d < 0) d = -d
                    if (d <= 4) s += (sg[i] >= -70) ? 1 : (sg[i] >= -80 ? 0.5 : 0.2) }
                printf "%d %.1f\n", c, s } }'
}

TSV=$(parse_scan <<< "$SCAN" | sort -t$'\t' -k6,6nr)
[[ -n "$BAND" ]] && TSV=$(awk -F'\t' -v b="$BAND" '$4 == b' <<< "$TSV")
if [[ -z "$TSV" ]]; then
    if (( JSON )); then printf '{"interface":%s,"networks":[],"channels":{},"recommendation_2g":null}\n' "$(json_str "$IFACE")"; else echo "No networks found on $IFACE"; fi
    exit 0
fi
SCORES=$(overlap_scores <<< "$TSV")
BEST=''; BESTSCORE=''
while read -r C S; do
    if [[ -z "$BEST" ]] || awk -v a="$S" -v b="$BESTSCORE" 'BEGIN{exit !(a<b)}'; then BEST=$C; BESTSCORE=$S; fi
done <<< "$SCORES"
HAS24=$(awk -F'\t' '$4=="2.4"{c++} END{print c+0}' <<< "$TSV")

if (( JSON )); then
    printf '{"interface":%s,"note":%s,"networks":[' "$(json_str "$IFACE")" "$(json_str "$NOTE")"
    SEP=''
    while IFS=$'\t' read -r BSSID SSID CH BD W SIG SEC STA UTIL; do
        printf '%s{"bssid":%s,"ssid":%s,"channel":%s,"band":%s,"width_mhz":%s,"signal_dbm":%s,"security":%s,"stations":%s,"utilization_pct":%s}' \
            "$SEP" "$(json_str "$BSSID")" "$(json_str "$SSID")" "$CH" "$(json_str "$BD")" "$W" "$(json_val "$SIG")" "$(json_str "$SEC")" \
            "$([[ "$STA" == - ]] && echo null || echo "$STA")" "$([[ "$UTIL" == - ]] && echo null || echo "$UTIL")"
        SEP=','
    done <<< "$TSV"
    printf '],"channels":{'
    SEP=''
    while read -r CNT KEY; do printf '%s%s:%s' "$SEP" "$(json_str "$KEY")" "$CNT"; SEP=','; done < <(awk -F'\t' '{print $4 " GHz ch " $3}' <<< "$TSV" | sort | uniq -c | awk '{c=$1; $1=""; sub(/^ /,""); print c, $0}')
    printf '},"overlap_scores_2g":{'
    SEP=''; while read -r C S; do printf '%s"%s":%s' "$SEP" "$C" "$S"; SEP=','; done <<< "$SCORES"
    printf '},"recommendation_2g":%s}\n' "$( ((HAS24)) && echo "$BEST" || echo null)"
    exit 0
fi

[[ -n "$NOTE" ]] && echo "Note: $NOTE" >&2
printf '%-18s %-28s %-4s %-5s %-6s %-9s %-19s %-4s %s\n' BSSID SSID CH BAND WIDTH SIGNAL SECURITY STA UTIL
while IFS=$'\t' read -r BSSID SSID CH BD W SIG SEC STA UTIL; do
    [[ "$UTIL" == - ]] || UTIL="${UTIL}%"
    printf '%-18s %-28s %-4s %-5s %-6s %-9s %-19s %-4s %s\n' "$BSSID" "${SSID:0:28}" "$CH" "$BD" "${W}MHz" "${SIG} dBm" "$SEC" "$STA" "$UTIL"
done <<< "$TSV"

echo
echo 'Channel usage (APs per channel):'
awk -F'\t' '{k=$4 " GHz ch " $3; n[k]++} END{for (k in n) printf "  %-16s %d\n", k, n[k]}' <<< "$TSV" | sort -k1,1n -k4,4n
OPEN=$(awk -F'\t' '$7=="Open"{c++} END{print c+0}' <<< "$TSV")
LEGACY=$(awk -F'\t' '$7=="WEP"||$7=="WPA"{c++} END{print c+0}' <<< "$TSV")
(( OPEN > 0 )) && echo "Security: $OPEN open network(s) (no encryption)"
(( LEGACY > 0 )) && echo "Security: $LEGACY network(s) use WEP/WPA (deprecated)"
if (( HAS24 )); then
    echo "2.4 GHz overlap scores: $(awk '{printf "ch%s=%s ", $1, $2}' <<< "$SCORES")"
    echo "Recommendation: use 2.4 GHz channel $BEST (lowest overlap, score $BESTSCORE)"
fi
