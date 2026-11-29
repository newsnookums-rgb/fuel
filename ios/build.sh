#!/bin/sh
# Builds Fuel.ipa for the iPhone on a Mac with Xcode (GitHub's cloud Mac runs it, see .github/workflows/ios.yml).
# The app is left unsigned for the phone: LiveContainer or AltStore signs it with your Apple ID when it installs.
# VER sets the build number.
set -eu
cd "$(dirname "$0")"
OUT=build
APP=$OUT/Payload/Fuel.app
rm -rf "$OUT"
mkdir -p "$APP/www"
xcrun -sdk iphoneos swiftc -O -parse-as-library -target arm64-apple-ios15.5 Fuel.swift -o "$APP/Fuel"
cp ../index.html ../zxing.min.js "$APP/www/"
sips -z 120 120 ../icon-512.png --out "$APP/AppIcon60x60@2x.png" >/dev/null
sips -z 180 180 ../icon-512.png --out "$APP/AppIcon60x60@3x.png" >/dev/null
sed "s/BUILD_NUMBER/${VER:-1}/" Info.plist > "$APP/Info.plist"
plutil -lint "$APP/Info.plist"
plutil -convert binary1 "$APP/Info.plist"
codesign -f -s - "$APP"  # placeholder signature only; the installer signs it for real
(cd "$OUT" && zip -qr Fuel.ipa Payload)
echo "built $OUT/Fuel.ipa"
