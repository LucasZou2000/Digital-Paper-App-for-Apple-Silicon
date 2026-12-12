#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
log=$(mktemp)
python3 -u Integration/reader.py >"$log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$log"
}
trap cleanup EXIT
for _ in {1..100}; do
    if grep -q '^Ready on 127.0.0.1:' "$log"; then
        PAPERDESK_LOOPBACK=1 Scripts/test.sh "$@"
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
done
cat "$log" >&2
exit 1
