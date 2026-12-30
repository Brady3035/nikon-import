#!/bin/sh
# Builds Nikon Import into ~/Applications
set -e
cd "$(dirname "$0")"
APP="${OUT:-$HOME/Applications}/Nikon Import.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 main.swift ptp.swift -o "$APP/Contents/MacOS/NikonImport"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
touch "$APP"
echo "Built $APP"
