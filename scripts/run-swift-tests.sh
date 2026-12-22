#!/usr/bin/env bash
# Run `swift test` and reject unexpected skips or a filter that matches nothing.
# Usage: run-swift-tests.sh [--exactly <count>] [swift test arguments...]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exactly=""
if [[ "${1:-}" == --exactly ]]; then
  exactly="${2:-}"
  [[ "$exactly" =~ ^[1-9][0-9]*$ ]] || { echo "error: --exactly needs a positive count" >&2; exit 2; }
  shift 2
fi
log="$(mktemp)"
trap 'rm -f "$log"' EXIT
swift test "$@" 2>&1 | tee "$log"
node "$here/check-swift-test-log.mjs" "$log" "$exactly"
