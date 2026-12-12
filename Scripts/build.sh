#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
[[ "$config" == "release" || "$config" == "debug" ]] || exit 2
swift build -c "$config" --arch arm64
products=$(swift build -c "$config" --arch arm64 --show-bin-path)
# Sign in a local staging directory. Cloud-backed desktops may add Finder
# metadata to .app directories before codesign can finish sealing the bundle.
stage=$(mktemp -d "${TMPDIR:-/tmp}/paperdesk-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/PaperDesk.app"
out="$app/Contents"
mkdir -p "$out/MacOS" "$out/Resources" .build/PaperDesk.iconset
cp "$products/PaperDesk" "$out/MacOS/PaperDesk"
cp Resources/Info.plist "$out/"
cp LICENSE THIRD_PARTY_NOTICES.md "$out/Resources/"
swift Scripts/Icon.swift .build/PaperDesk.iconset
iconutil -c icns .build/PaperDesk.iconset -o "$out/Resources/PaperDesk.icns"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
lipo "$out/MacOS/PaperDesk" -verify_arch arm64
mkdir -p dist
ditto -c -k --norsrc --noextattr --keepParent "$app" dist/PaperDesk-arm64.zip
ditto -x -k dist/PaperDesk-arm64.zip "$stage/unpacked"
codesign --verify --strict --deep "$stage/unpacked/PaperDesk.app"
diff -rq "$app" "$stage/unpacked/PaperDesk.app"
ditto "$app" dist/PaperDesk.app
codesign --verify dist/PaperDesk.app
(cd dist && shasum -a 256 PaperDesk-arm64.zip > SHA256SUMS.txt)
echo "Built $PWD/dist/PaperDesk.app"
