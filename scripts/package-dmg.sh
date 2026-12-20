#!/usr/bin/env bash
# Packages a signed OS Drop.app into a styled macOS DMG with hidden support files.
#
# Usage:
#   bash scripts/package-dmg.sh [--app <path>] [--output <path>] [--sign-identity <id>]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT/build/OS Drop.app"
OUTPUT_DMG=""
SIGN_IDENTITY="${SIGN_IDENTITY:-${APPLE_SIGNING_IDENTITY:-}}"

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --app)
      APP_BUNDLE="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DMG="$2"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "error: app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

APP_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist")"
ARCHS="$(lipo -archs "$APP_BUNDLE/Contents/MacOS/OSDrop")"
if [[ " $ARCHS " == *" arm64 "* && " $ARCHS " == *" x86_64 "* ]]; then
  ARCH_SUFFIX="universal"
else
  ARCH_SUFFIX="$(echo "$ARCHS" | tr ' ' '_')"
fi

if [[ -z "$OUTPUT_DMG" ]]; then
  OUTPUT_DMG="$ROOT/build/OSDrop_${APP_VERSION}_${ARCH_SUFFIX}.dmg"
fi

WORK_DIR="$(mktemp -d)"
MOUNT_POINT=""
MOUNT_DEV=""
STAGING_DIR="$WORK_DIR/staging"
RW_DMG="$WORK_DIR/working.dmg"
REQUIRE_STYLED_DMG="${REQUIRE_STYLED_DMG:-0}"

cleanup() {
  local detached=1
  if [[ -n "$MOUNT_DEV" || -n "$MOUNT_POINT" ]]; then
    local target="${MOUNT_DEV:-$MOUNT_POINT}"
    if ! hdiutil detach "$target" -quiet 2>/dev/null; then
      sleep 1
      if ! hdiutil detach "$target" -force -quiet 2>/dev/null; then
        echo "warning: could not detach disk image target '$target'" >&2
        detached=0
      fi
    fi
  fi
  if [[ "$detached" == "1" ]]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR/.background" "$(dirname "$OUTPUT_DMG")"

echo "▸ Generating DMG background artwork..."
swift "$ROOT/scripts/generate-dmg-background.swift" "$STAGING_DIR/.background/dmg-background.tiff"

echo "▸ Staging OS Drop.app for DMG..."
ditto "$APP_BUNDLE" "$STAGING_DIR/OS Drop.app"
ln -s /Applications "$STAGING_DIR/Applications"

ICON_SRC="$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Size RW image with generous headroom for Finder metadata & HFS+ overhead
APP_KB="$(du -sk "$STAGING_DIR" | awk '{print $1}')"
SIZE_MB="$(( (APP_KB / 1024) + 32 ))"

echo "▸ Creating read-write disk image (${SIZE_MB}m)..."
hdiutil create \
  -srcfolder "$STAGING_DIR" \
  -volname "OS Drop" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${SIZE_MB}m" \
  "$RW_DMG" >/dev/null

echo "▸ Mounting disk image to apply Finder layout..."
# Do NOT pass -nobrowse here so Finder can open the volume and write .DS_Store layout.
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
MOUNT_DEV="$(echo "$ATTACH_OUT" | awk '$1 ~ /^\/dev\/disk/ {print $1; exit}')"
MOUNT_POINT="$(echo "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT" ]]; then
  echo "error: failed to determine mounted volume path for $RW_DMG (dev=${MOUNT_DEV:-unknown})" >&2
  exit 1
fi
VOL_NAME="$(basename "$MOUNT_POINT")"

# Give Finder a moment to register the mounted volume, then apply layout.
sleep 1
if osascript - "$VOL_NAME" <<'APPLESCRIPT'
on run argv
    set volName to item 1 of argv
    tell application "Finder"
        tell disk volName
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {160, 120, 820, 548}
            set viewOptions to the icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to 128
            set text size of viewOptions to 13
            set background picture of viewOptions to file ".background:dmg-background.tiff"
            set position of item "OS Drop.app" of container window to {180, 182}
            set position of item "Applications" of container window to {480, 182}
            update without registering applications
            delay 1
            close
        end tell
    end tell
end run
APPLESCRIPT
then
  echo "▸ Applied Finder DMG window layout."
else
  if [[ "$REQUIRE_STYLED_DMG" == "1" ]]; then
    echo "error: Finder layout AppleScript failed while REQUIRE_STYLED_DMG=1" >&2
    exit 1
  fi
  echo "▸ Warning: Finder layout AppleScript skipped; creating empty .DS_Store placeholder." >&2
  touch "$MOUNT_POINT/.DS_Store"
fi

if [[ "$REQUIRE_STYLED_DMG" == "1" && ! -s "$MOUNT_POINT/.DS_Store" ]]; then
  echo "error: expected non-empty .DS_Store layout file while REQUIRE_STYLED_DMG=1" >&2
  exit 1
fi

# Install custom volume icon AFTER Finder finishes updating the window so Finder
# doesn't strip .VolumeIcon.icns during `update without registering applications`.
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$MOUNT_POINT/.VolumeIcon.icns"
  xcrun SetFile -a C "$MOUNT_POINT"
fi

sync
sleep 1

hdiutil detach "${MOUNT_DEV:-$MOUNT_POINT}" -quiet
MOUNT_DEV=""
MOUNT_POINT=""

echo "▸ Converting to compressed UDZO DMG..."
rm -f "$OUTPUT_DMG"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$OUTPUT_DMG" >/dev/null

echo "▸ Post-processing hidden DMG metadata..."
node "$ROOT/scripts/postprocess-macos-dmg.mjs" "$OUTPUT_DMG"

echo "▸ Verifying hidden DMG support files..."
bash "$ROOT/scripts/verify-macos-dmg-hidden-files.sh" "$OUTPUT_DMG"

if [[ -z "$SIGN_IDENTITY" ]]; then
  DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"Developer ID Application: \([^"]*\)".*/Developer ID Application: \1/p' | head -n 1 || true)"
  SIGN_IDENTITY="${DETECTED_ID:-}"
fi

if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  echo "▸ Signing DMG ($SIGN_IDENTITY)..."
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$OUTPUT_DMG" >/dev/null
  codesign --verify --verbose=2 "$OUTPUT_DMG"
fi

echo "✓ Packaged: $OUTPUT_DMG"
