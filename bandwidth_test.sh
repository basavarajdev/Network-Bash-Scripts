#!/usr/bin/env bash
set -euo pipefail
usage() { cat <<EOF
Usage:
  $0 server [PORT]
  $0 client SERVER [DURATION] [PORT] [--reverse]
Runs an iperf3 server or measures throughput to one. --reverse also tests
the opposite direction. Only test hosts you control.
EOF
}
if [[ "${1:-}" == -h || "${1:-}" == --help || $# -eq 0 ]]; then usage; exit 0; fi
command -v iperf3 >/dev/null || { echo 'Install iperf3 first' >&2; exit 1; }
MODE="$1"; shift
case "$MODE" in
    server) exec iperf3 -s -p "${1:-5201}" ;;
    client)
        HOST="${1:-}"; [[ -n "$HOST" ]] || { usage >&2; exit 2; }; shift
        DURATION=10; PORT=5201; REVERSE=0
        while (($#)); do
            case "$1" in
                --reverse) REVERSE=1 ;;
                *) if [[ "$1" =~ ^[0-9]+$ && "$DURATION" == 10 ]]; then DURATION="$1"; else PORT="$1"; fi ;;
            esac
            shift
        done
        iperf3 -c "$HOST" -t "$DURATION" -p "$PORT"
        if (( REVERSE )); then iperf3 -c "$HOST" -t "$DURATION" -p "$PORT" -R; fi
        ;;
    *) usage >&2; exit 2 ;;
esac