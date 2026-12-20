#!/usr/bin/env bash
# Exercise the shipped resource paths without launching a desktop instance.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/OS Drop.app"

BUILD_DIR="$WORK" SIGN_IDENTITY=- bash "$ROOT/scripts/build-app.sh" "$@"
OSDROP_TEST_BUNDLE="$APP" swift test --package-path "$ROOT" -Xswiftc -strict-concurrency=complete \
  -Xswiftc -warnings-as-errors --filter testReleaseArchiveRoundTrip
cd "$WORK"
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
test -s "$APP/Contents/Resources/MercuryWell.metal"
"$APP/Contents/MacOS/OSDrop" --check-shaders

# Repeat without a precompiled library to exercise the fallback on its own.
if [[ -f "$APP/Contents/Resources/default.metallib" ]]; then
  node "$ROOT/.github/scripts/check-metallib.mjs" "$APP/Contents/Resources/default.metallib"
  mv "$APP/Contents/Resources/default.metallib" "$WORK/unused.metallib"
  codesign --force --deep --sign - "$APP"
  "$APP/Contents/MacOS/OSDrop" --check-shaders
fi
