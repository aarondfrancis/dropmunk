#!/usr/bin/env bash
# Packages a signed Dropmunk.app into a styled macOS DMG with hidden support files.
#
# Usage:
#   bash scripts/package-dmg.sh [--app <path>] [--output <path>] [--sign-identity <id>] [--unstyled]
#
# --unstyled skips Finder automation, for checks that only need a valid image.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/dmg-mount.sh
source "$ROOT/scripts/dmg-mount.sh"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
if [[ "$BUILD_DIR" != /* ]]; then BUILD_DIR="$ROOT/$BUILD_DIR"; fi
APP_BUNDLE="$BUILD_DIR/Dropmunk.app"
OUTPUT_DMG=""
UNSTYLED=0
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
    --unstyled)
      UNSTYLED=1
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$UNSTYLED" == 1 && "${REQUIRE_STYLED_DMG:-0}" == 1 ]]; then
  echo "error: --unstyled conflicts with REQUIRE_STYLED_DMG=1" >&2
  exit 2
fi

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
  OUTPUT_DMG="$BUILD_DIR/Dropmunk_${APP_VERSION}_${ARCH_SUFFIX}.dmg"
fi

WORK_DIR="$(mktemp -d)"
STAGING_DIR="$WORK_DIR/staging"
RW_DMG="$WORK_DIR/working.dmg"
REQUIRE_STYLED_DMG="${REQUIRE_STYLED_DMG:-0}"

cleanup() {
  local status=$?
  if [[ "$status" != 72 ]] && detach_dmg; then
    rm -rf "$WORK_DIR"
  else
    echo "Disk image preserved in $WORK_DIR" >&2
    exit 72
  fi
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR/.background" "$(dirname "$OUTPUT_DMG")"

echo "▸ Generating DMG background artwork..."
swift "$ROOT/scripts/generate-dmg-background.swift" "$STAGING_DIR/.background/dmg-background.tiff"

echo "▸ Staging Dropmunk.app for DMG..."
ditto "$APP_BUNDLE" "$STAGING_DIR/Dropmunk.app"
ln -s /Applications "$STAGING_DIR/Applications"

ICON_SRC="$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Size RW image with generous headroom for Finder metadata & HFS+ overhead
APP_KB="$(du -sk "$STAGING_DIR" | awk '{print $1}')"
SIZE_MB="$(( (APP_KB / 1024) + 32 ))"

echo "▸ Creating read-write disk image (${SIZE_MB}m)..."
hdiutil create \
  -srcfolder "$STAGING_DIR" \
  -volname "Dropmunk" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${SIZE_MB}m" \
  "$RW_DMG" >/dev/null

echo "▸ Mounting disk image..."
if [[ "$UNSTYLED" == 1 ]]; then attach_dmg "$RW_DMG" write; else attach_dmg "$RW_DMG" layout; fi
MOUNT_POINT="$DMG_MOUNT_POINT"

# Identify the precise mounted disk even if another Dropmunk volume is open.
if [[ "$UNSTYLED" == 1 ]]; then
  echo "▸ Skipping Finder layout."
  touch "$MOUNT_POINT/.DS_Store"
elif sleep 1; osascript - "$MOUNT_POINT" <<'APPLESCRIPT'
on run argv
    set mountedFolder to POSIX file (item 1 of argv) as alias
    set artwork to POSIX file ((item 1 of argv) & "/.background/dmg-background.tiff") as alias
    set expectedPath to (item 1 of argv) & "/"
    tell application "Finder"
        set layoutWindow to make new Finder window to mountedFolder
        try
            set actualPath to POSIX path of (target of layoutWindow as alias)
            if actualPath is not expectedPath then error "Unexpected mounted volume " & actualPath & " (expected " & expectedPath & ")"
            set current view of layoutWindow to icon view
            set toolbar visible of layoutWindow to false
            set statusbar visible of layoutWindow to false
            set the bounds of layoutWindow to {160, 120, 820, 548}
            set viewOptions to the icon view options of layoutWindow
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to 128
            set text size of viewOptions to 13
            set background picture of viewOptions to artwork
            set position of item "Dropmunk.app" of layoutWindow to {180, 182}
            set position of item "Applications" of layoutWindow to {480, 182}
            delay 1
            update mountedFolder without registering applications
            delay 1
        on error reason number code
            close layoutWindow
            error reason number code
        end try
        close layoutWindow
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

# Finder can defer its .DS_Store records until the volume is detached.
# Check the saved layout on the final compressed image below.
# Install custom volume icon AFTER Finder finishes updating the window so Finder
# doesn't strip .VolumeIcon.icns during `update without registering applications`.
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$MOUNT_POINT/.VolumeIcon.icns"
  xcrun SetFile -a C "$MOUNT_POINT"
fi

echo "▸ Marking DMG support files hidden..."
node "$ROOT/scripts/postprocess-macos-dmg.mjs" --mounted "$MOUNT_POINT"
sync
sleep 1
detach_dmg

echo "▸ Converting to compressed UDZO DMG..."
CANDIDATE="$WORK_DIR/Dropmunk.dmg"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$CANDIDATE" >/dev/null

echo "▸ Verifying Finder metadata and artwork..."
REQUIRE_STYLED_DMG="$REQUIRE_STYLED_DMG" bash "$ROOT/scripts/verify-macos-dmg-hidden-files.sh" "$CANDIDATE"

if [[ -z "$SIGN_IDENTITY" ]]; then
  DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"Developer ID Application: \([^"]*\)".*/Developer ID Application: \1/p' | head -n 1 || true)"
  SIGN_IDENTITY="${DETECTED_ID:-}"
fi

if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  echo "▸ Signing DMG ($SIGN_IDENTITY)..."
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$CANDIDATE" >/dev/null
  codesign --verify --verbose=2 "$CANDIDATE"
fi

mv -f "$CANDIDATE" "$OUTPUT_DMG"
echo "✓ Packaged: $OUTPUT_DMG"
