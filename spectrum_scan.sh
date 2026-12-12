#!/usr/bin/env bash
# Channel survey counters from the driver: busy %, noise and per-band least-busy channel.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [INTERFACE]
Shows per-channel airtime counters from 'iw dev IF survey dump' (adapter/driver
dependent; not a spectrum analyzer): noise floor, active/busy/transmit time and
busy %. Counters cover the time since the channel was last visited, so run
wifi_survey.sh (as root) first to refresh them.
Options:
  --file FILE   Analyse saved 'iw dev IF survey dump' output
  --json        Machine-readable output
INTERFACE defaults to \$WIFI_IFACE or the first wireless interface.
EOF
}

FILE=''; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --file) FILE="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done

if [[ -n "$FILE" ]]; then
    [[ -f "$FILE" ]] || die "$EX_USAGE" "File not found: $FILE"
    SURVEY=$(cat "$FILE"); IFACE='(file)'
else
    need iw
    IFACE=$(resolve_wifi_iface "${POS[0]:-}")
    require_iface "$IFACE"
    SURVEY=$(iw dev "$IFACE" survey dump 2>&1) || die "$EX_FAIL" "survey dump failed: $SURVEY"
fi

# parse_survey: TSV "freq channel band noise active_ms busy_ms tx_ms busy_pct in_use" ('-' = unavailable)
parse_survey() {
    awk "$AWK_FREQ_FUNCS"'
    function flush() {
        if (freq == "") return
        pct = (active > 0 && busy != "-") ? sprintf("%.1f", 100 * busy / active) : "-"
        printf "%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", freq, chan(freq), band(freq), noise, (active > 0 ? active : "-"), busy, tx, pct, used
    }
    /Survey data from/ { flush(); freq=""; noise="-"; active=0; busy="-"; tx="-"; used="no" }
    /frequency:/ { freq=$2; if ($0 ~ /in use/) used="yes" }
    /noise:/ { noise=$2 }
    /channel active time:/ { active=$4 }
    /channel busy time:/ { busy=$4 }
    /channel transmit time:/ { tx=$4 }
    END { flush() }'
}

TSV=$(parse_survey <<< "$SURVEY" | sort -t$'\t' -k1,1n)
if [[ -z "$TSV" ]]; then
    if (( JSON )); then printf '{"interface":%s,"channels":[],"least_busy":{}}\n' "$(json_str "$IFACE")"
    else echo "No survey data reported by the driver for $IFACE"; fi
    exit 0
fi

# least busy channel per band; ignores channels with too little airtime sampled (<20 ms)
# and channel 14 (not usable in most regions)
LEAST=$(awk -F'\t' '$8 != "-" && $5 + 0 >= 20 && $2 != 14 { if (!($3 in best) || $8 + 0 < bp[$3]) { best[$3]=$2; bp[$3]=$8 + 0 } }
                    END { for (b in best) printf "%s\t%s\t%.1f\n", b, best[b], bp[b] }' <<< "$TSV" | sort -n)

if (( JSON )); then
    printf '{"interface":%s,"channels":[' "$(json_str "$IFACE")"
    SEP=''
    while IFS=$'\t' read -r F C B N A BU TX P U; do
        nv() { [[ "$1" == - ]] && echo null || echo "$1"; }
        printf '%s{"freq_mhz":%s,"channel":%s,"band":"%s","noise_dbm":%s,"active_ms":%s,"busy_ms":%s,"transmit_ms":%s,"busy_pct":%s,"in_use":%s}' \
            "$SEP" "$F" "$C" "$B" "$(nv "$N")" "$(nv "$A")" "$(nv "$BU")" "$(nv "$TX")" "$(nv "$P")" "$([[ "$U" == yes ]] && echo true || echo false)"
        SEP=','
    done <<< "$TSV"
    printf '],"least_busy":{'
    SEP=''; while IFS=$'\t' read -r B C P; do [[ -n "$B" ]] && { printf '%s"%s":{"channel":%s,"busy_pct":%s}' "$SEP" "$B" "$C" "$P"; SEP=','; }; done <<< "$LEAST"
    printf '}}\n'
    exit 0
fi

printf 'Survey data for %s (adapter/driver dependent; not a spectrum analyzer)\n' "$IFACE"
printf '%-10s %-4s %-5s %-10s %-10s %-10s %-9s %-7s %s\n' FREQ CH BAND NOISE ACTIVE BUSY TX BUSY% ''
while IFS=$'\t' read -r F C B N A BU TX P U; do
    [[ "$N" == - ]] || N="$N dBm"; [[ "$A" == - ]] || A="$A ms"; [[ "$BU" == - ]] || BU="$BU ms"; [[ "$TX" == - ]] || TX="$TX ms"
    [[ "$P" == - ]] || P="$P%"
    printf '%-10s %-4s %-5s %-10s %-10s %-10s %-9s %-7s %s\n' "$F MHz" "$C" "$B" "$N" "$A" "$BU" "$TX" "$P" "$([[ "$U" == yes ]] && echo '<- in use')"
done <<< "$TSV"
echo
if [[ -z "$LEAST" ]]; then echo 'No busy-time counters reported; the driver does not expose airtime data.'
else
    while IFS=$'\t' read -r B C P; do [[ -n "$B" ]] && echo "Least busy $B GHz channel: $C (${P}% busy)"; done <<< "$LEAST"
    echo 'Check that the channel is allowed in your regulatory domain (iw reg get) and not a DFS channel you cannot use.'
fi
