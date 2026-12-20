#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
APP_BUNDLE="$BUILD_DIR/OS Drop.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

UNIVERSAL="${UNIVERSAL:-0}"
for arg in "$@"; do
  case "$arg" in
    --universal) UNIVERSAL=1 ;;
    *)
      echo "Unknown argument: $arg" >&2
      echo "Usage: build-app.sh [--universal]" >&2
      exit 2
      ;;
  esac
done

APP_VERSION="${APP_VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
APP_BUILD_NUMBER="${APP_BUILD_NUMBER:-$APP_VERSION}"
if [[ ! "$APP_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)([+-].+)?$ ]]; then
  echo "error: invalid APP_VERSION '$APP_VERSION'" >&2
  exit 1
fi

cd "$ROOT"

if [[ "$UNIVERSAL" == "1" ]]; then
  echo "▸ Building OSDrop $APP_VERSION (release, universal arm64 + x86_64)..."
  swift build -c release --arch arm64 --arch x86_64
  BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
else
  echo "▸ Building OSDrop $APP_VERSION (release, native arch)..."
  swift build -c release
  BIN_DIR="$(swift build -c release --show-bin-path)"
fi

BIN_PATH="$BIN_DIR/OSDrop"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "error: built binary not found at $BIN_PATH" >&2
  exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/OSDrop"
chmod +x "$MACOS_DIR/OSDrop"

# Copy SwiftPM resource bundle if generated
SPM_BUNDLE="$BIN_DIR/OSDrop_OSDrop.bundle"
if [[ -d "$SPM_BUNDLE" ]]; then
  cp -R "$SPM_BUNDLE" "$RES_DIR/"
fi

# Precompile MercuryWell.metal into default.metallib targeting LSMinimumSystemVersion (macOS 14.0)
METAL_SRC="$ROOT/Sources/OSDrop/Resources/MercuryWell.metal"
if xcrun -f metal >/dev/null 2>&1 && xcrun -f metallib >/dev/null 2>&1; then
  echo "▸ Precompiling Metal shader library (macOS 14.0 target)..."
  AIR_FILE="$BUILD_DIR/MercuryWell.air"
  xcrun -sdk macosx metal -mmacosx-version-min=14.0 -O2 -c "$METAL_SRC" -o "$AIR_FILE"
  xcrun -sdk macosx metallib "$AIR_FILE" -o "$RES_DIR/default.metallib"
  rm -f "$AIR_FILE"
else
  echo "▸ Note: xcrun metal unavailable; runtime Metal shader compilation will be used."
fi

# Also keep raw shader in Resources as fallback
cp "$METAL_SRC" "$RES_DIR/MercuryWell.metal"

# Generate bespoke Mercury Well macOS .icns app icon
if command -v iconutil >/dev/null 2>&1; then
  echo "▸ Generating OS Drop app icon..."
  ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
  rm -rf "$ICONSET_DIR"
  swift "$ROOT/scripts/generate-icon.swift" "$ICONSET_DIR"
  iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"
  rm -rf "$ICONSET_DIR"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>OS Drop</string>
    <key>CFBundleExecutable</key>
    <string>OSDrop</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.aarondfrancis.osdrop</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OS Drop</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>OS Drop captures a one-shot snapshot of the desktop behind the drop zone so the liquid refraction matches your wallpaper and windows without continuous recording.</string>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${SIGN_IDENTITY:-${APPLE_SIGNING_IDENTITY:-}}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"Developer ID Application: \([^"]*\)".*/Developer ID Application: \1/p' | head -n 1 || true)"
  SIGN_IDENTITY="${DETECTED_ID:--}"
fi

echo "▸ Signing OS Drop.app ($SIGN_IDENTITY)..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null
else
  codesign --force --deep --options runtime --timestamp \
    --entitlements "$ROOT/Entitlements.plist" \
    --sign "$SIGN_IDENTITY" \
    "$APP_BUNDLE" >/dev/null
fi

codesign --verify --deep --strict "$APP_BUNDLE"

if [[ "$UNIVERSAL" == "1" ]]; then
  ARCHS="$(lipo -archs "$MACOS_DIR/OSDrop")"
  echo "▸ Universal architectures: $ARCHS"
  for arch in arm64 x86_64; do
    if [[ " $ARCHS " != *" $arch "* ]]; then
      echo "error: expected universal binary with $arch, got '$ARCHS'" >&2
      exit 1
    fi
  done
fi

echo "✓ Built: $APP_BUNDLE (v$APP_VERSION)"
echo "  Launch with: open \"$APP_BUNDLE\""
