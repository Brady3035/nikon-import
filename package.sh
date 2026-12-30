#!/bin/sh
# Builds a disk image in dist/ for sharing
set -e
cd "$(dirname "$0")"
NAME=$(plutil -extract CFBundleName raw Info.plist)
rm -rf dist; mkdir -p dist/dmg
OUT="$PWD/dist/dmg" ./build.sh
codesign --verify --deep --strict "dist/dmg/$NAME.app"
cp READ-ME.txt "dist/dmg/Read Me.txt"
cp LICENSE "dist/dmg/License.txt"
ln -s /Applications dist/dmg/Applications
hdiutil create -quiet -volname "$NAME" -srcfolder dist/dmg -format ULMO -ov "dist/$NAME.dmg"
du -h "dist/$NAME.dmg"
