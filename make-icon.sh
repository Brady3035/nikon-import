#!/bin/sh
# Regenerates AppIcon.icns from icon.swift
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); I="$T/AppIcon.iconset"; mkdir "$I"
swift icon.swift "$T/icon.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$T/icon.png" --out "$I/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d "$T/icon.png" --out "$I/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$I" -o AppIcon.icns
cp "$T/icon.png" icon.png
rm -r "$T"
