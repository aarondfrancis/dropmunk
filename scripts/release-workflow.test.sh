#!/usr/bin/env bash
# Exercise signing setup and release notes with isolated command mocks.
set -euo pipefail
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export RUNNER_TEMP="$root/temp directory"
export PATH="$root:$PATH"
export APPLE_CERTIFICATE="Zml4dHVyZQ==" APPLE_CERTIFICATE_PASSWORD="fixture" APPLE_SIGNING_IDENTITY="Fixture Identity"
mkdir "$RUNNER_TEMP"
cat > "$root/security" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  list-keychains)
    if [[ "$#" == 3 ]]; then
      printf '    "/test/First Keychain"\n    "/test/Second"\n'
    else
      shift 4
      printf '%s\n' "$@" > "$RUNNER_TEMP/list"
    fi
    ;;
  create-keychain) touch "$4" ;;
  import)
    [[ " $* " != *" -A "* && " $* " == *" -T /usr/bin/codesign "* ]]
    exit "${IMPORT_RESULT:-0}"
    ;;
  find-identity) echo "${FOUND_IDENTITY-Fixture Identity}" ;;
  delete-keychain) rm "$2" ;;
  set-keychain-settings|unlock-keychain|set-key-partition-list) ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$root/security"
[[ "$(command -v security)" == "$root/security" ]]
helper=".github/scripts/signing-keychain.sh"
for import_result in 1 0; do
  status=0
  IMPORT_RESULT="$import_result" bash "$helper" import || status=$?
  [[ "$status" == "$import_result" ]]
  [[ ! -f "$RUNNER_TEMP/os-drop-signing.p12" ]]
  [[ -f "$RUNNER_TEMP/os-drop-signing.keychain-db" ]]
  if [[ "$status" == 0 ]]; then
    [[ "$(head -n 1 "$RUNNER_TEMP/list")" == "$RUNNER_TEMP/os-drop-signing.keychain-db" ]]
  fi
  bash "$helper" cleanup
  [[ ! -f "$RUNNER_TEMP/os-drop-signing.keychain-db" ]]
  diff -u <(printf '/test/First Keychain\n/test/Second\n') "$RUNNER_TEMP/list"
done

# A certificate for another identity must stop the release, and cleanup must still work.
if FOUND_IDENTITY="Someone Else" bash "$helper" import 2>"$root/error"; then exit 1; fi
grep -q "did not provide the requested Developer ID identity" "$root/error"
bash "$helper" cleanup
[[ ! -f "$RUNNER_TEMP/os-drop-signing.keychain-db" ]]

# Read/write a draft fixture only. In particular, an EOF line is ordinary text.
cat > "$root/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  api) printf '%s' "$DRAFT_STATE" ;;
  release)
    printf '%s\n' "$2" >> "$RUNNER_TEMP/changes"
    while [[ "$#" -gt 0 ]]; do
      case "$1" in
        --title) printf '%s' "$2" > "$RUNNER_TEMP/title" ;;
        --notes-file) cp "$2" "$RUNNER_TEMP/body.md"; exit 0 ;;
        --generate-notes) echo 'Generated notes' > "$RUNNER_TEMP/body.md"; exit 0 ;;
      esac
      shift
    done
    exit 2
    ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$root/gh"
[[ "$(command -v gh)" == "$root/gh" ]]
export REPOSITORY=fixture/os-drop RELEASE_TAG=v1.2.3 TARGET_SHA=0123456789abcdef0123456789abcdef01234567
draft=".github/scripts/prepare-draft-release.sh"
DRAFT_STATE="" CUSTOM_NOTES="" bash "$draft"
[[ "$(cat "$RUNNER_TEMP/title")" == "Dropmunk $RELEASE_TAG" ]]
[[ "$(cat "$RUNNER_TEMP/body.md")" == "Generated notes" ]]
notes=$'Multiline\nEOF\n- One\n- Two\n'
DRAFT_STATE=true CUSTOM_NOTES="$notes" bash "$draft"
DRAFT_STATE=true CUSTOM_NOTES="" bash "$draft"
diff -u <(printf '%s' "$notes") "$RUNNER_TEMP/body.md"
if DRAFT_STATE=false CUSTOM_NOTES="replaced" bash "$draft" 2>"$root/error"; then exit 1; fi
grep -q "already published" "$root/error"
if DRAFT_STATE="" RELEASE_TAG=v01.2.3 bash "$draft" 2>"$root/error"; then exit 1; fi
grep -q "canonical SemVer" "$root/error"
diff -u <(printf 'create\nedit\n') "$RUNNER_TEMP/changes"
echo "release-workflow.test.sh passed"
