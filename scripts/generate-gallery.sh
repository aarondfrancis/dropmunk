#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

command -v ffmpeg >/dev/null || { echo "Install ffmpeg to encode the README demo." >&2; exit 1; }
out="$(mktemp -d "${TMPDIR:-/tmp}/dropmunk-gallery.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT

DROPMUNK_GALLERY_DIR="$out" swift test --filter GalleryTests.testExportGallery
ffmpeg -v error -framerate 20 -i "$out/frames/%d.png" \
  -filter_complex 'split[a][b];[a]palettegen[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle' \
  -loop 0 "$out/dropmunk.gif"

cp "$out"/{choose,destination,drops,appearance}-{light,dark}.png "$out/welcome.png" "$out/dropmunk.gif" store/
