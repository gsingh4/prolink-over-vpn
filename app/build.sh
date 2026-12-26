#!/bin/bash
# Builds "dist/ProLink Bridge.app". Needs Xcode.
#   SIGN_IDENTITY="Developer ID Application: …" ./build.sh   to sign for others
set -euo pipefail
cd "$(dirname "$0")"

app="dist/ProLink Bridge.app"
swift build -c release --arch arm64 --arch x86_64
built="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$built/ProLinkBridge" "$built/prolink-bridge" "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/Info.plist"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
"$built/ProLinkBridge" --render-icon "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"

# The helper trusts this app by its signature. The hardened runtime keeps other
# programs from loading their code into it.
for item in "$app/Contents/MacOS/prolink-bridge" "$app"; do # Inside first.
    codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" ${SIGN_IDENTITY:+--timestamp} "$item"
done
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" "dist/ProLink Bridge.zip"
echo "Built $PWD/$app"
