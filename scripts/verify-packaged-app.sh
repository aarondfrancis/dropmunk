#!/usr/bin/env bash
# Exercise the shipped resource paths without launching a desktop instance.
# Usage: verify-packaged-app.sh [--dmg] [build-app.sh arguments...]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK_DMG=0
if [[ "${1:-}" == --dmg ]]; then CHECK_DMG=1; shift; fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Dropmunk.app"

BUILD_DIR="$WORK" SIGN_IDENTITY=- bash "$ROOT/scripts/build-app.sh" "$@"
bash "$ROOT/scripts/package-update.sh" "$APP" "$WORK/update.tar.gz"
OSDROP_TEST_BUNDLE="$APP" OSDROP_TEST_ARCHIVE="$WORK/update.tar.gz" \
  bash "$ROOT/scripts/run-swift-tests.sh" --exactly 1 --package-path "$ROOT" -Xswiftc -strict-concurrency=complete \
  -Xswiftc -warnings-as-errors --filter testReleaseArchiveRoundTrip
cd "$WORK"
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
# No hosted runner has macOS 14, so confirm that each architecture still targets it.
for arch in $(lipo -archs "$APP/Contents/MacOS/OSDrop"); do
  minimum="$(xcrun vtool -arch "$arch" -show-build "$APP/Contents/MacOS/OSDrop" | awk '$1 == "minos" { print $2 }')"
  [[ "$minimum" == 14.0 ]] || { echo "error: $arch requires macOS '$minimum', expected 14.0" >&2; exit 1; }
done
otool -arch all -L "$APP/Contents/MacOS/OSDrop" > "$WORK/libraries"
nm -arch all -u "$APP/Contents/MacOS/OSDrop" > "$WORK/imports"
if plutil -extract NSScreenCaptureUsageDescription raw "$APP/Contents/Info.plist" >/dev/null 2>&1 ||
   grep -F 'ScreenCaptureKit.framework' "$WORK/libraries" ||
   grep -E 'CG(Request|Preflight)ScreenCaptureAccess|CGWindowListCopyWindowInfo|CG(WindowList|Display)CreateImage' "$WORK/imports"; then
  echo "Unexpected screen capture or window polling dependency in Dropmunk." >&2
  exit 1
fi
test -s "$APP/Contents/Resources/MercuryWell.metal"
cmp "$ROOT/Sources/OSDrop/Resources/Dropmunk.png" "$APP/Contents/Resources/Dropmunk.png"
cmp "$ROOT/Sources/OSDrop/Resources/Chomp.wav" "$APP/Contents/Resources/Chomp.wav"
test -s "$APP/Contents/Resources/AppIcon.icns"
"$APP/Contents/MacOS/OSDrop" --check-shaders

# Check the image without Finder, which only the signed release needs.
if [[ "$CHECK_DMG" == 1 ]]; then
  SIGN_IDENTITY=- bash "$ROOT/scripts/package-dmg.sh" --unstyled --app "$APP" --output "$WORK/Dropmunk.dmg"
fi

# Repeat without a precompiled library to exercise the fallback on its own.
if [[ -f "$APP/Contents/Resources/default.metallib" ]]; then
  node "$ROOT/.github/scripts/check-metallib.mjs" "$APP/Contents/Resources/default.metallib"
  mv "$APP/Contents/Resources/default.metallib" "$WORK/unused.metallib"
  codesign --force --deep --sign - "$APP"
  "$APP/Contents/MacOS/OSDrop" --check-shaders
fi
