#!/usr/bin/env bash
set -euo pipefail
: "${APPLE_ID:?Missing APPLE_ID}"
: "${APPLE_PASSWORD:?Missing APPLE_PASSWORD}"
: "${APPLE_TEAM_ID:?Missing APPLE_TEAM_ID}"
file="${1:?Specify the archive or disk image}"
target="${2:-$file}"
xcrun notarytool submit "$file" \
  --apple-id "$APPLE_ID" \
  --password "$APPLE_PASSWORD" \
  --team-id "$APPLE_TEAM_ID" \
  --wait
xcrun stapler staple "$target"
xcrun stapler validate "$target"
