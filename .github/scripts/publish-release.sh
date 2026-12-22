#!/usr/bin/env bash
# Publish a draft only if its assets and notes still match what was verified.
# Downloads the assets into the current directory.
set -euo pipefail
: "${RELEASE_TAG:?RELEASE_TAG is required}"
: "${REPOSITORY:?REPOSITORY is required}"
: "${TARGET_SHA:?TARGET_SHA is required}"
: "${EXPECTED_SHA:?EXPECTED_SHA is required}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VERSION="${RELEASE_TAG#v}"
bash "$here/ensure-release-tag.sh" --verify-only
bash "$here/ensure-draft-release.sh"
DMG_FILE="Dropmunk_${VERSION}_universal.dmg"
ARCHIVE_FILE="Dropmunk_${VERSION}_universal.app.tar.gz"
gh release download "$RELEASE_TAG" --repo "$REPOSITORY" \
  --pattern "$DMG_FILE" --pattern "$ARCHIVE_FILE" --pattern latest.json
actual="$(shasum -a 256 "$DMG_FILE" "$ARCHIVE_FILE" latest.json | shasum -a 256 | awk '{print $1}')"
if [[ "$actual" != "$EXPECTED_SHA" ]]; then
  echo "::error::The draft assets differ from the verified release artifacts." >&2
  exit 1
fi
notes="$(gh release view "$RELEASE_TAG" --repo "$REPOSITORY" --json body --jq '.body')"
[[ "$notes" == "$(jq -r '.notes // ""' latest.json)" ]] || {
  echo "::error::The draft release notes have changed. Rebuild before publishing." >&2
  exit 1
}

# Treat an empty repository separately from a failed GitHub API call.
MARK_LATEST="$(gh api "repos/$REPOSITORY/releases?per_page=100" --paginate \
  --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name' \
  | node "$here/../../scripts/release-version.mjs" latest "$RELEASE_TAG")"
bash "$here/ensure-release-tag.sh" --verify-only
bash "$here/ensure-draft-release.sh"
gh release edit "$RELEASE_TAG" \
  --repo "$REPOSITORY" \
  --draft=false \
  --latest="$MARK_LATEST"
echo "Published Dropmunk $RELEASE_TAG (latest=$MARK_LATEST)"
