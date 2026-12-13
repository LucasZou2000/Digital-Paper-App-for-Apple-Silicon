#!/bin/bash
# Build an iPhoneOS bundle on a Mac with Xcode. Never provision a device or
# access an Apple account. A personal installer supplies the final signature.
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/paperdesk-ipa.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
name=PaperDesk-iOS-unsigned.ipa
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
xcodebuild -project iOS/PaperDesk.xcodeproj -scheme PaperDesk \
    -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$stage/DerivedData" -onlyUsePackageVersionsFromResolvedFile \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    -quiet build
product="$stage/DerivedData/Build/Products/Release-iphoneos/PaperDesk.app"
check_app() {
    local app="$1" plist="$1/Info.plist" binary="$1/PaperDesk"
    [[ -x "$binary" && -f "$app/Assets.car" && -f "$app/PrivacyInfo.xcprivacy" ]]
    [[ -s "$app/LICENSE" && -s "$app/THIRD_PARTY_NOTICES.md" ]]
    [[ ! -e "$app/embedded.mobileprovision" && ! -e "$app/_CodeSignature" ]]
    [[ "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$plist")" == iPhoneOS ]]
    [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == io.github.LucasZou2000.PaperDesk.mobile ]]
    [[ "$(plutil -extract CFBundleExecutable raw "$plist")" == PaperDesk ]]
    [[ "$(plutil -extract NSBonjourServices.0 raw "$plist")" == _digitalpaper._tcp ]]
    xcrun lipo "$binary" -verify_arch arm64
    xcrun vtool -show-build "$binary" > "$stage/macho.txt"
    grep -Eq 'platform[[:space:]]+IOS[[:space:]]*$' "$stage/macho.txt"
    cat "$stage/macho.txt"
}
check_app "$product"
mkdir "$stage/Payload"
ditto --norsrc --noextattr "$product" "$stage/Payload/PaperDesk.app"
ditto -c -k --norsrc --noextattr --keepParent "$stage/Payload" "$stage/$name"
ditto -x -k "$stage/$name" "$stage/check"
check_app "$stage/check/Payload/PaperDesk.app"
diff -rq "$product" "$stage/check/Payload/PaperDesk.app"
mkdir -p dist
cp "$stage/$name" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
echo "Built unsigned device IPA at dist/$name. Personal signing required."
