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
echo "Waiting for local reader on 127.0.0.1"
for i in {1..180}; do
    if grep -q '^Ready on 127.0.0.1:' "$log"; then
        PAPERDESK_LOOPBACK=1 Scripts/test.sh "$@"
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    if (( i % 30 == 0 )); then echo "Reader startup still pending"; cat "$log"; fi
    sleep 0.5
done
echo "Local reader did not start. Check Python dependencies and loopback ports 8080 and 8443." >&2
cat "$log" >&2
exit 1
