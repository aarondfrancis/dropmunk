#!/usr/bin/env bash
set -euo pipefail

DMG_PATH="${1:?usage: verify-macos-dmg-hidden-files.sh <path-to-dmg>}"

if [[ ! -f "$DMG_PATH" ]]; then
  echo "DMG not found: $DMG_PATH" >&2
  exit 1
fi

MOUNT_POINT="$(mktemp -d)"
MOUNT_DEV=""
REQUIRE_STYLED_DMG="${REQUIRE_STYLED_DMG:-0}"

cleanup() {
  local detached=1
  if [[ -n "$MOUNT_DEV" || -d "${MOUNT_POINT:-}" ]]; then
    local target="${MOUNT_DEV:-$MOUNT_POINT}"
    if [[ -n "$MOUNT_DEV" ]] || mount | grep -Fq " on $MOUNT_POINT "; then
      if ! hdiutil detach "$target" -quiet 2>/dev/null; then
        sleep 1
        if ! hdiutil detach "$target" -force -quiet 2>/dev/null; then
          echo "warning: could not detach '$target'" >&2
          detached=0
        fi
      fi
    fi
  fi
  if [[ "$detached" == "1" && -d "${MOUNT_POINT:-}" ]]; then
    rm -rf "$MOUNT_POINT"
  fi
}

trap cleanup EXIT

ATTACH_OUT="$(hdiutil attach "$DMG_PATH" -readonly -nobrowse -mountpoint "$MOUNT_POINT")"
MOUNT_DEV="$(echo "$ATTACH_OUT" | awk '$1 ~ /^\/dev\/disk/ {print $1; exit}')"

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

if [[ "$REQUIRE_STYLED_DMG" == "1" && ! -s "$MOUNT_POINT/.DS_Store" ]]; then
  echo "Expected non-empty Finder layout in $MOUNT_POINT/.DS_Store" >&2
  exit 1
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
