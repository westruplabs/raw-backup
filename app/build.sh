#!/bin/bash
# Builds "Raw Backup.app" (universal: Apple Silicon + Intel) and Raw-Backup.zip.
# Needs macOS with Xcode or the Command Line Tools. Usage: VERSION=1.0.0 app/build.sh
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0.0}"
OUT="build"
APP="$OUT/Raw Backup.app"

swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/RawBackup"

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/RawBackup"
sed "s/__VERSION__/$VERSION/g" Info.plist > "$APP/Contents/Info.plist"
cp ../raw-backup.sh "$APP/Contents/Resources/raw-backup.sh"

# App icon from icon.png (1024x1024), if present
if [ -f icon.png ]; then
    ICONSET="$OUT/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
fi

# Ad-hoc signature (no Apple developer account): required to run on Apple Silicon
codesign --force --deep --sign - "$APP"
codesign --verify --deep "$APP"

(cd "$OUT" && ditto -c -k --keepParent "Raw Backup.app" "Raw-Backup.zip")
echo "Built $OUT/Raw-Backup.zip (version $VERSION)"
