#!/usr/bin/env bash
set -euo pipefail
: "${TARGET_SHA:?Missing TARGET_SHA}"
CUSTOM_NOTES="${CUSTOM_NOTES:-}"
state="$(bash .github/scripts/ensure-draft-release.sh --allow-missing)"
notes=(--generate-notes)
if [[ -n "$CUSTOM_NOTES" ]]; then
  printf '%s' "$CUSTOM_NOTES" > "$RUNNER_TEMP/notes.md"
  notes=(--notes-file "$RUNNER_TEMP/notes.md")
fi
if [[ "$state" == "missing" ]]; then
  gh release create "$RELEASE_TAG" \
    --repo "$REPOSITORY" --target "$TARGET_SHA" --verify-tag \
    --title "Dropmunk $RELEASE_TAG" "${notes[@]}" --draft
elif [[ -n "$CUSTOM_NOTES" ]]; then
  gh release edit "$RELEASE_TAG" --repo "$REPOSITORY" "${notes[@]}"
fi
