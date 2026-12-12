#!/usr/bin/env bash
# TLS endpoint check: trust chain, hostname match, expiry, protocol/cipher, key strength.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<EOF
Usage: $0 HOST [PORT] [WARN_DAYS] [OPTIONS]
       $0 --file HOSTS.txt [OPTIONS]
Connects with openssl and checks: trust chain and hostname match, expiry
(WARN_DAYS default 30), negotiated protocol/cipher, key size, signature
algorithm, OCSP stapling and chain length.
Options:
  --crit-days N     Fail when the certificate expires within N days (default 7)
  --starttls PROTO  Use STARTTLS (smtp, imap, pop3, ftp, xmpp, ...)
  --sni NAME        Server name to send/verify (default HOST)
  --legacy          Also probe whether TLS 1.0/1.1 are still accepted
  --file FILE       Check many endpoints; one "host[:port]" per line (# comments ok)
  --json            Machine-readable output (an array with --file)
Exit: 0 ok, 1 warning, 2 failure.
EOF
}

CRIT_DAYS=7; STARTTLS=''; SNI=''; LEGACY=0; FILE=''; POS=()
extract_json_flag "$@"; set -- ${REST[@]+"${REST[@]}"}
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --crit-days) CRIT_DAYS="${2:-}"; shift ;;
        --starttls) STARTTLS="${2:-}"; shift ;;
        --sni) SNI="${2:-}"; shift ;;
        --legacy) LEGACY=1 ;;
        --file) FILE="${2:-}"; shift ;;
        -*) die "$EX_USAGE" "Unknown option: $1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done
need openssl

if [[ -n "$FILE" ]]; then
    [[ -f "$FILE" ]] || die "$EX_USAGE" "File not found: $FILE"
    ARGS=(); [[ -n "$STARTTLS" ]] && ARGS+=(--starttls "$STARTTLS"); (( LEGACY )) && ARGS+=(--legacy)
    WORST=0; SEP=''; (( JSON )) && printf '['
    while IFS= read -r LINE || [[ -n "$LINE" ]]; do
        LINE="${LINE%%#*}"; LINE="${LINE//[[:space:]]/}"
        [[ -n "$LINE" ]] || continue
        H="${LINE%%:*}"; P=443; [[ "$LINE" == *:* ]] && P="${LINE##*:}"
        if (( JSON )); then printf '%s' "$SEP"; "$0" "$H" "$P" "$((${POS[2]:-30}))" --crit-days "$CRIT_DAYS" "${ARGS[@]}" --json; RC=$?; SEP=','
        else printf '\n'; "$0" "$H" "$P" "$((${POS[2]:-30}))" --crit-days "$CRIT_DAYS" "${ARGS[@]}"; RC=$?; fi
        (( RC > WORST )) && WORST=$RC
    done < "$FILE"
    (( JSON )) && printf ']\n'
    exit "$WORST"
fi

HOST="${POS[0]:-}"; PORT="${POS[1]:-443}"; WARN_DAYS="${POS[2]:-30}"
[[ -n "$HOST" ]] || { usage >&2; exit "$EX_USAGE"; }
if ! { is_uint "$PORT" && is_uint "$WARN_DAYS" && is_uint "$CRIT_DAYS"; }; then
    die "$EX_USAGE" 'Port, warning days and --crit-days must be integers'
fi
[[ -n "$SNI" ]] || SNI="$HOST"

SSL_ARGS=(-connect "$HOST:$PORT" -showcerts -status)
if [[ "$HOST" =~ ^[0-9.]+$ || "$HOST" == *:* ]]; then SSL_ARGS+=(-verify_ip "$HOST")
else SSL_ARGS+=(-servername "$SNI" -verify_hostname "$SNI"); fi
[[ -n "$STARTTLS" ]] && SSL_ARGS+=(-starttls "$STARTTLS")

report_init "TLS check for $HOST:$PORT"
OUT=$(timeout 15 openssl s_client "${SSL_ARGS[@]}" </dev/null 2>&1) || true
if ! grep -q 'BEGIN CERTIFICATE' <<< "$OUT"; then
    add_check fail 'Connection' "could not retrieve a certificate from $HOST:$PORT"
    report_finish
fi
add_check pass 'Connection' "TLS handshake with $HOST:$PORT completed"

LEAF=$(awk '/BEGIN CERTIFICATE/{p=1} p{print} /END CERTIFICATE/{if(p) exit}' <<< "$OUT")
TEXT=$(openssl x509 -noout -subject -issuer -dates -ext subjectAltName -text <<< "$LEAF" 2>/dev/null)
SUBJECT=$(sed -n 's/^subject=//p' <<< "$TEXT" | head -n1)
ISSUER=$(sed -n 's/^issuer=//p' <<< "$TEXT" | head -n1)
add_check info 'Subject' "$SUBJECT"
add_check info 'Issuer' "$ISSUER"

# --- trust chain and hostname ---------------------------------------------------
VCODE=$(sed -n 's/^ *Verify return code: \([0-9]*\) (\(.*\))/\1|\2/p' <<< "$OUT" | tail -n1)
if [[ -z "$VCODE" ]]; then add_check warn 'Trust' 'verification result not reported by openssl'
elif [[ "${VCODE%%|*}" == 0 ]]; then add_check pass 'Trust' 'chain verifies and name matches'
else
    case "${VCODE%%|*}" in
        62|64) add_check fail 'Trust' "${VCODE#*|} (certificate does not match $SNI)" ;;
        *) add_check fail 'Trust' "${VCODE#*|}" ;;
    esac
fi
CHAIN=$(grep -c 'BEGIN CERTIFICATE' <<< "$OUT"); set_metric chain_length "$CHAIN"
add_check info 'Chain' "$CHAIN certificate(s) sent by server"

# --- expiry ---------------------------------------------------------------------
EXPIRY=$(sed -n 's/^notAfter=//p' <<< "$TEXT" | head -n1)
if EPOCH=$(date -d "$EXPIRY" +%s 2>/dev/null); then
    LEFT=$(( (EPOCH-$(date +%s))/86400 ))
    set_metric days_until_expiry "$LEFT"
    if (( LEFT < 0 )); then add_check fail 'Expiry' "expired $((-LEFT)) days ago ($EXPIRY)"
    elif (( LEFT < CRIT_DAYS )); then add_check fail 'Expiry' "expires in $LEFT days ($EXPIRY)"
    elif (( LEFT < WARN_DAYS )); then add_check warn 'Expiry' "expires in $LEFT days ($EXPIRY)"
    else add_check pass 'Expiry' "expires in $LEFT days ($EXPIRY)"; fi
else add_check warn 'Expiry' "could not parse notAfter: ${EXPIRY:-empty}"; fi

# --- protocol / cipher -----------------------------------------------------------
PROTO=$(sed -n 's/^New, \([^,]*\), Cipher is \(.*\)/\1|\2/p' <<< "$OUT" | head -n1)
if [[ -n "$PROTO" ]]; then
    case "${PROTO%%|*}" in
        TLSv1.3|TLSv1.2) add_check pass 'Protocol' "${PROTO%%|*}, cipher ${PROTO#*|}" ;;
        *) add_check warn 'Protocol' "${PROTO%%|*} negotiated (obsolete), cipher ${PROTO#*|}" ;;
    esac
else add_check info 'Protocol' 'not reported'; fi

if (( LEGACY )); then
    for V in tls1 tls1_1; do
        if timeout 10 openssl s_client -connect "$HOST:$PORT" -servername "$SNI" "-$V" ${STARTTLS:+-starttls "$STARTTLS"} </dev/null 2>&1 | grep -q 'BEGIN CERTIFICATE'; then
            add_check warn "Legacy $V" 'server still accepts this obsolete protocol'
        else add_check pass "Legacy $V" 'rejected (or not testable with the local openssl)'; fi
    done
fi

# --- key strength / signature -----------------------------------------------------
SIGALG=$(sed -n 's/^ *Signature Algorithm: *//p' <<< "$TEXT" | head -n1)
KEYBITS=$(sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' <<< "$TEXT" | head -n1)
KEYALG=$(sed -n 's/^ *Public Key Algorithm: *//p' <<< "$TEXT" | head -n1)
if [[ -n "$KEYBITS" ]]; then
    set_metric key_bits "$KEYBITS"
    if [[ "$KEYALG" == rsaEncryption && "$KEYBITS" -lt 2048 ]]; then add_check fail 'Key' "$KEYALG $KEYBITS bit (too weak)"
    else add_check pass 'Key' "$KEYALG $KEYBITS bit"; fi
fi
case "$SIGALG" in
    *md5*|*sha1*|*SHA1*) add_check fail 'Signature' "$SIGALG (broken hash)" ;;
    '') ;;
    *) add_check pass 'Signature' "$SIGALG" ;;
esac

SAN=$(awk '/Subject Alternative Name/{getline; gsub(/^[ \t]+/,""); print; exit}' <<< "$TEXT")
[[ -n "$SAN" ]] && add_check info 'SAN' "$SAN"

if grep -q 'OCSP Response Status: successful' <<< "$OUT"; then add_check pass 'OCSP stapling' 'server staples an OCSP response'
else add_check info 'OCSP stapling' 'no stapled response'; fi

report_finish
