#!/bin/bash
# Builds "dist/ProLink Bridge.app". Needs Xcode.
#   SIGN_IDENTITY="Developer ID Application: …" ./build.sh   to sign for others
set -euo pipefail
cd "$(dirname "$0")"

app="dist/ProLink Bridge.app"
swift build -c release --arch arm64 --arch x86_64
binary="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/ProLinkBridge"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/ProLinkBridge"
cp Info.plist "$app/Contents/Info.plist"
cp ../prolink_bridge.py "$app/Contents/Resources/"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
"$binary" --render-icon "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"

codesign --force --sign "${SIGN_IDENTITY:--}" ${SIGN_IDENTITY:+--options runtime --timestamp} "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "dist/ProLink Bridge.zip"
echo "Built $PWD/$app"
