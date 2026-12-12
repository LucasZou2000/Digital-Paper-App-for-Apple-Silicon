#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Some standalone CLT distributions include Swift Testing, but miss macro discovery.
plugin="$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ "$plugin" == *CommandLineTools* && -f "$plugin" ]]; then
    set -- -Xswiftc -load-plugin-library -Xswiftc "$plugin" "$@"
fi
exec swift test --disable-xctest "$@"
