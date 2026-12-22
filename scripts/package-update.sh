#!/usr/bin/env bash
# Released updaters require OS Drop.app at the root of the tarball.
# Only change the archive member names. The installed app updates in place.
set -euo pipefail
app="${1:?Specify the path to Dropmunk.app}"
archive="${2:?Specify the output archive}"
[[ "$(basename "$app")" == "Dropmunk.app" ]] || { echo "Expected Dropmunk.app" >&2; exit 1; }
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$archive" -s ',^Dropmunk\.app,OS Drop.app,' -C "$(dirname "$app")" Dropmunk.app
