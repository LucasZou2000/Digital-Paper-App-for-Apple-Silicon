#!/bin/bash
# Exercise the iOS views, controller and transport against a local, disposable
# reader. This is Mac Catalyst coverage, not an iPhone SDK or device build.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/paperdesk-ios.XXXXXXXX")"
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
/usr/bin/python3 -B iOS/Tests/test_signing.py
sdk="$(xcrun --sdk macosx --show-sdk-path)"
ios="$sdk/System/iOSSupport"
flags=(-swift-version 5 -target arm64-apple-ios17.0-macabi -sdk "$sdk" -parse-as-library
       -F "$ios/System/Library/Frameworks" -I "$ios/usr/lib/swift" -I "$ios/usr/include"
       -L "$ios/usr/lib" -L "$ios/usr/lib/swift" -Xlinker -rpath -Xlinker /System/iOSSupport/usr/lib/swift)
if [[ ! -d .build/checkouts/BigInt/Sources ]]; then swift package resolve; fi
xcrun swiftc "${flags[@]}" -emit-library -static -emit-module -emit-module-path "$work/BigInt.swiftmodule" \
    -module-name BigInt .build/checkouts/BigInt/Sources/*.swift -o "$work/libBigInt.a"
xcrun swiftc "${flags[@]}" -D PAPERDESK_MOBILE_TEST -I "$work" -L "$work" -lBigInt \
    Sources/PaperDesk/{Discovery,Documents,IdentityStore,Pairing,PairingCrypto,Reader,SinglePDF,Transport}.swift \
    iOS/App/*.swift iOS/Tests/PhoneSmoke.swift -o "$work/PhoneSmoke"
python3 -Bu Integration/reader.py >"$work/fixture.log" 2>&1 &
pid=$!
for ((i=0; i<120; i++)); do
    if grep -q '^Ready on 127.0.0.1:' "$work/fixture.log"; then
        "$work/PhoneSmoke"
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.25
done
tail -8 "$work/fixture.log"
exit 1
