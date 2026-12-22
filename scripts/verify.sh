#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "▸ Running Swift tests with strict concurrency checks..."
bash scripts/run-swift-tests.sh -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors

echo "▸ Running release script tests..."
node --test scripts/*.test.mjs
bash scripts/release-workflow.test.sh

echo "▸ Running installer tests..."
sh scripts/install-app.test.sh

echo "▸ Checking an isolated release bundle and both shader paths..."
bash scripts/verify-packaged-app.sh

echo "✓ All Dropmunk checks passed."
