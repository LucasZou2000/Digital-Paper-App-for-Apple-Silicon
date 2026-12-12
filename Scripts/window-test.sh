#!/bin/bash
# Run on a logged-in Mac. The test executable has its own identity and no release flags.
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d "${TMPDIR:-/tmp}/paperdesk-windows.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
swift build -c debug -Xswiftc -DPAPERDESK_WINDOW_TEST
products=$(swift build -c debug --show-bin-path)
cp "$products/PaperDesk" "$stage/PaperDeskWindowTest"
"$stage/PaperDeskWindowTest" -library "" -NSQuitAlwaysKeepsWindows NO
