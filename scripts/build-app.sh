#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
configuration="${1:-release}"
architecture_option="${2:-}"
if [[ $# -gt 2 || ( "$configuration" != "debug" && "$configuration" != "release" ) ||
      ( -n "$architecture_option" && "$architecture_option" != "--universal" ) ]]; then
    echo "Usage: $0 [debug|release] [--universal]" >&2
    exit 2
fi

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

app="$staging/Disk Atlas.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$staging/DiskAtlas.iconset"
executable="$app/Contents/MacOS/DiskAtlas"
if [[ "$architecture_option" == "--universal" ]]; then
    for architecture in arm64 x86_64; do
        target="$architecture-apple-macosx14.0"
        swift build --configuration "$configuration" --product DiskAtlas --triple "$target"
        binary_dir="$(swift build --configuration "$configuration" --triple "$target" --show-bin-path)"
        cp "$binary_dir/DiskAtlas" "$staging/DiskAtlas-$architecture"
    done
    xcrun lipo -create "$staging/DiskAtlas-arm64" "$staging/DiskAtlas-x86_64" -output "$executable"
    architectures="$(xcrun lipo -archs "$executable")"
    if [[ "$architectures" != "x86_64 arm64" && "$architectures" != "arm64 x86_64" ]]; then
        echo "Expected a Universal executable, found $architectures" >&2
        exit 1
    fi
else
    swift build --configuration "$configuration" --product DiskAtlas
    binary_dir="$(swift build --configuration "$configuration" --show-bin-path)"
    cp "$binary_dir/DiskAtlas" "$executable"
fi
cp scripts/Info.plist "$app/Contents/Info.plist"
swiftc scripts/DrawIcon.swift Sources/DiskAtlas/DiskUsageArtwork.swift -o "$staging/draw-icon"
"$staging/draw-icon" "$staging/icon.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$staging/icon.png" --out "$staging/DiskAtlas.iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$staging/icon.png" --out "$staging/DiskAtlas.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$staging/DiskAtlas.iconset" -o "$app/Contents/Resources/DiskAtlas.icns"
codesign --force --options runtime --sign - "$app"
codesign --verify --strict "$app"
mkdir -p dist
if [[ -L dist || -L "dist/Disk Atlas.app" ]]; then
    echo "Refusing to install build output through a symbolic link." >&2
    exit 1
fi
if [[ -e "dist/Disk Atlas.app" ]]; then
    mv "dist/Disk Atlas.app" "$staging/Previous Disk Atlas.app"
fi
if ! mv "$app" "dist/Disk Atlas.app"; then
    if [[ -e "$staging/Previous Disk Atlas.app" ]]; then
        mv "$staging/Previous Disk Atlas.app" "dist/Disk Atlas.app"
    fi
    exit 1
fi
codesign --verify --strict "dist/Disk Atlas.app"
echo "$PWD/dist/Disk Atlas.app"
