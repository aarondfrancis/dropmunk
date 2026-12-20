#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "▸ Running Swift tests..."
swift test

echo "▸ Checking strict concurrency..."
swift build -Xswiftc -strict-concurrency=complete

echo "▸ Running release script tests..."
node --test scripts/*.test.mjs

echo "▸ Running installer tests..."
sh scripts/install-app.test.sh

echo "▸ Checking release build..."
swift build -c release

echo "✓ All OS Drop checks passed."
