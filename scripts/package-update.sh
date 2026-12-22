#!/usr/bin/env bash
# Released updaters require OS Drop.app at the root of the tarball.
# Only change the archive member names. The installed app updates in place.
# Pass --release to also require a universal binary and a precompiled shader.
set -euo pipefail
app="${1:?Specify the path to Dropmunk.app}"
archive="${2:?Specify the output archive}"
mode="${3:-}"
[[ -z "$mode" || "$mode" == --release ]] || { echo "Unknown argument: $mode" >&2; exit 2; }
[[ "$(basename "$app")" == "Dropmunk.app" ]] || { echo "Expected Dropmunk.app" >&2; exit 1; }
binary="$app/Contents/MacOS/OSDrop"
[[ -x "$binary" ]] || { echo "error: missing app executable at $binary" >&2; exit 1; }
if [[ "$mode" == --release ]]; then
  archs="$(lipo -archs "$binary")"
  for arch in arm64 x86_64; do
    [[ " $archs " == *" $arch "* ]] || { echo "error: expected $arch in $binary, got '$archs'" >&2; exit 1; }
  done
  node "$(dirname "${BASH_SOURCE[0]}")/../.github/scripts/check-metallib.mjs" "$app/Contents/Resources/default.metallib"
fi
partial="$archive.partial.$$"
trap 'rm -f "$partial"' EXIT
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$partial" -s ',^Dropmunk\.app,OS Drop.app,' -C "$(dirname "$app")" Dropmunk.app
mv -f "$partial" "$archive"
