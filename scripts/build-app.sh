#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
configuration="${1:-release}"
if [[ "$configuration" != "debug" && "$configuration" != "release" ]]; then
    echo "Usage: $0 [debug|release]" >&2
    exit 2
fi

swift build --configuration "$configuration" --product DiskAtlas
binary_dir="$(swift build --configuration "$configuration" --show-bin-path)"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

app="$staging/Disk Atlas.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$staging/DiskAtlas.iconset"
cp "$binary_dir/DiskAtlas" "$app/Contents/MacOS/DiskAtlas"
cp scripts/Info.plist "$app/Contents/Info.plist"
swiftc scripts/DrawIcon.swift Sources/DiskAtlas/DiskUsageArtwork.swift -o "$staging/draw-icon"
"$staging/draw-icon" "$staging/icon.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$staging/icon.png" --out "$staging/DiskAtlas.iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$staging/icon.png" --out "$staging/DiskAtlas.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$staging/DiskAtlas.iconset" -o "$app/Contents/Resources/DiskAtlas.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mkdir -p dist
ditto "$app" "dist/Disk Atlas.app"
echo "$PWD/dist/Disk Atlas.app"
