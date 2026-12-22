#!/usr/bin/env bash
# Exercise the shipped resource paths without launching a desktop instance.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Dropmunk.app"

BUILD_DIR="$WORK" SIGN_IDENTITY=- bash "$ROOT/scripts/build-app.sh" "$@"
bash "$ROOT/scripts/package-update.sh" "$APP" "$WORK/update.tar.gz"
OSDROP_TEST_BUNDLE="$APP" OSDROP_TEST_ARCHIVE="$WORK/update.tar.gz" swift test --package-path "$ROOT" -Xswiftc -strict-concurrency=complete \
  -Xswiftc -warnings-as-errors --filter testReleaseArchiveRoundTrip
cd "$WORK"
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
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
test -s "$APP/Contents/Resources/AppIcon.icns"
"$APP/Contents/MacOS/OSDrop" --check-shaders

# Repeat without a precompiled library to exercise the fallback on its own.
if [[ -f "$APP/Contents/Resources/default.metallib" ]]; then
  node "$ROOT/.github/scripts/check-metallib.mjs" "$APP/Contents/Resources/default.metallib"
  mv "$APP/Contents/Resources/default.metallib" "$WORK/unused.metallib"
  codesign --force --deep --sign - "$APP"
  "$APP/Contents/MacOS/OSDrop" --check-shaders
fi
