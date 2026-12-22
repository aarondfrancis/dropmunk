#!/usr/bin/env node
// SwiftPM exits successfully when tests are skipped or a filter matches nothing.
// Read the XCTest log and fail on either. Used by run-swift-tests.sh.
import { readFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

// GitHub's runners have one display. Every other skip hides lost coverage.
export const ALLOWED_SKIPS = new Map([
  ["OSDropTests.MultiDisplayTests testTwoDisplaysHaveIndependentWellsAndKeepTheirIdentityWhenReordered", "Requires two displays"],
  ["OSDropTests.MultiDisplayTests testFileWatchingFollowsTheDragBetweenDisplaysAndStopsOnCancellation", "Requires two displays"],
]);

export function checkLog(log, exactly) {
  const results = [...log.matchAll(/Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \(/g)];
  const reasons = new Map([...log.matchAll(/-\[([^\]]+)\] : Test skipped(?: - (.*))?/g)].map(match => [match[1], (match[2] ?? "").trim()]));
  const errors = [];
  for (const [, name, result] of results) {
    if (result !== "skipped") continue;
    const reason = reasons.get(name) || "no reason given";
    if (exactly !== undefined || ALLOWED_SKIPS.get(name) !== reason) errors.push(`Unexpected skipped test: ${name} (${reason})`);
  }
  const executed = results.filter(([, , result]) => result !== "skipped").length;
  if (exactly !== undefined && executed !== exactly) {
    errors.push(`Expected exactly ${exactly} executed test(s), found ${executed}. Check the test filter.`);
  } else if (executed === 0) {
    errors.push("No Swift tests were executed.");
  }
  return errors;
}

// Resolve symlinks, or a run through one would check nothing and pass.
if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [, , file, count] = process.argv;
  const errors = checkLog(readFileSync(file, "utf8"), count ? Number(count) : undefined);
  for (const error of errors) console.error(`error: ${error}`);
  if (errors.length) process.exitCode = 1;
}
