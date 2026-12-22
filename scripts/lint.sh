#!/usr/bin/env bash
# Lint every tracked shell script and workflow. Needs shellcheck and actionlint.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
for tool in shellcheck actionlint; do
  command -v "$tool" >/dev/null || { echo "error: $tool is not installed" >&2; exit 1; }
done
shellcheck -x scripts/*.sh .github/scripts/*.sh
# actionlint 1.7.12 predates the documented `queue` key. It also runs shellcheck on `run` steps.
actionlint -ignore 'unexpected key "queue" for "concurrency" section'
echo "✓ Shell scripts and workflows are clean."
