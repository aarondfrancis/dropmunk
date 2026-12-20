#!/usr/bin/env bash
# Keep signing state local to this runner and restore its original search list,
# even if certificate import or a later signing step fails.
set -euo pipefail
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
umask 077
keychain="$RUNNER_TEMP/os-drop-signing.keychain-db"
certificate="$RUNNER_TEMP/os-drop-signing.p12"
snapshot="$RUNNER_TEMP/os-drop-keychains.txt"

apply_search_list() {
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ ^[[:space:]]*\"(.*)\"[[:space:]]*$ ]]; then
      echo "::error::Unexpected keychain list format." >&2
      return 1
    fi
    set -- "$@" "${BASH_REMATCH[1]}"
  done < "$snapshot"
  security list-keychains -d user -s "$@"
}

case "${1:-}" in
  import)
    : "${APPLE_CERTIFICATE:?Missing APPLE_CERTIFICATE}"
    : "${APPLE_CERTIFICATE_PASSWORD:?Missing APPLE_CERTIFICATE_PASSWORD}"
    : "${APPLE_SIGNING_IDENTITY:?Missing APPLE_SIGNING_IDENTITY}"
    security list-keychains -d user > "$snapshot.tmp"
    mv "$snapshot.tmp" "$snapshot"
    trap 'rm -f "$certificate"' EXIT
    password="$(openssl rand -hex 24)"
    printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > "$certificate"
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings -lut 21600 "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    security import "$certificate" -P "$APPLE_CERTIFICATE_PASSWORD" \
      -t cert -f pkcs12 -k "$keychain" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
    apply_search_list "$keychain"
    if ! security find-identity -v -p codesigning "$keychain" | grep -F -- "$APPLE_SIGNING_IDENTITY" >/dev/null; then
      echo "::error::The signing certificate did not provide the requested Developer ID identity." >&2
      exit 1
    fi
    ;;
  cleanup)
    status=0
    rm -f "$certificate" "$snapshot.tmp" || status=1
    if [[ -e "$keychain" ]]; then
      security delete-keychain "$keychain" || status=1
    fi
    if [[ -f "$snapshot" ]]; then
      if apply_search_list; then rm -f "$snapshot"; else status=1; fi
    fi
    exit "$status"
    ;;
  *) echo "Usage: $0 import|cleanup" >&2; exit 2 ;;
esac
