#!/usr/bin/env bash
set -euo pipefail
: "${APPLE_ID:?Missing APPLE_ID}"
: "${APPLE_PASSWORD:?Missing APPLE_PASSWORD}"
: "${APPLE_TEAM_ID:?Missing APPLE_TEAM_ID}"
file="${1:?Specify the archive or disk image}"
target="${2:-$file}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# notarytool can exit successfully after Apple rejects a submission, so read the status.
submit_status=0
xcrun notarytool submit "$file" \
  --apple-id "$APPLE_ID" \
  --password "$APPLE_PASSWORD" \
  --team-id "$APPLE_TEAM_ID" \
  --wait --timeout 45m --no-progress \
  --output-format json >"$work/result.json" 2>"$work/errors" || submit_status=$?

field() { plutil -extract "$1" raw -o - "$work/result.json" 2>/dev/null || true; }
status="$(field status)"
id="$(field id)"
[[ "$id" =~ ^[0-9a-fA-F-]{36}$ ]] || id="unknown"
if [[ "$submit_status" != 0 || "$status" != Accepted ]]; then
  # Drop any line that repeats a credential.
  grep -vF -e "$APPLE_ID" -e "$APPLE_PASSWORD" -e "$APPLE_TEAM_ID" "$work/errors" >&2 || true
  [[ "$status" =~ ^[A-Za-z\ ]+$ ]] || status="unknown"
  echo "::error::Apple did not accept $(basename "$file") (status: $status, submission: $id, exit: $submit_status). Inspect it with 'xcrun notarytool log $id'." >&2
  exit 1
fi
echo "Apple accepted $(basename "$file") (submission: $id)."
xcrun stapler staple "$target"
xcrun stapler validate "$target"
