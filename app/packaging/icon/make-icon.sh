#!/bin/sh
# Draws AppIcon.icns again. Only needed after changing make-icon.swift.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -o "$tmp/make-icon" "$dir/make-icon.swift"
"$tmp/make-icon" "$tmp/AppIcon.iconset"
iconutil -c icns -o "$dir/AppIcon.icns" "$tmp/AppIcon.iconset"
echo "Wrote $dir/AppIcon.icns"
