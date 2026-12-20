#!/usr/bin/env bash
set -euo pipefail

DMG_PATH="${1:?usage: verify-macos-dmg-hidden-files.sh <path-to-dmg>}"

if [[ ! -f "$DMG_PATH" ]]; then
  echo "DMG not found: $DMG_PATH" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/dmg-mount.sh
source "$ROOT/scripts/dmg-mount.sh"
trap 'detach_dmg || exit 72' EXIT
attach_dmg "$DMG_PATH" read
MOUNT_POINT="$DMG_MOUNT_POINT"
[[ "$(readlink "$MOUNT_POINT/Applications")" == "/Applications" ]] || {
  echo "Missing Applications shortcut" >&2
  exit 1
}

for target in \
  "$MOUNT_POINT/.background" \
  "$MOUNT_POINT/.background/dmg-background.tiff" \
  "$MOUNT_POINT/.VolumeIcon.icns" \
  "$MOUNT_POINT/.DS_Store"; do
  if [[ ! -e "$target" ]]; then
    echo "Expected DMG support file is missing: $target" >&2
    exit 1
  fi

  attrs="$(xcrun GetFileInfo -a "$target")"
  if [[ "$attrs" != *V* ]]; then
    echo "Expected Finder invisible flag on $target, got attrs=$attrs" >&2
    exit 1
  fi
done

if [[ "${REQUIRE_STYLED_DMG:-0}" == "1" ]]; then
  node "$ROOT/scripts/verify-dmg-layout.mjs" "$MOUNT_POINT/.DS_Store"
fi

TIFF_INFO="$(tiffutil -info "$MOUNT_POINT/.background/dmg-background.tiff")"
if ! grep -Fq "Image Width: 660 Image Length: 400" <<<"$TIFF_INFO" \
  || ! grep -Fq "Resolution: 72, 72" <<<"$TIFF_INFO" \
  || ! grep -Fq "Image Width: 1320 Image Length: 800" <<<"$TIFF_INFO" \
  || ! grep -Fq "Resolution: 144, 144" <<<"$TIFF_INFO"; then
  echo "Expected 660x400@72dpi + 1320x800@144dpi Retina TIFF in $MOUNT_POINT/.background/dmg-background.tiff" >&2
  echo "$TIFF_INFO" >&2
  exit 1
fi
