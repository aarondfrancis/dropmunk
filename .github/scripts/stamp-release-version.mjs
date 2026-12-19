#!/usr/bin/env node
/**
 * Stamps the release version (from a `vX.Y.Z` tag) into VERSION during CI release builds.
 */
import { writeFileSync } from "node:fs";

const rawTag = process.argv[2];
if (!rawTag || !/^v?\d+\.\d+\.\d+$/.test(rawTag)) {
  console.error("Usage: stamp-release-version.mjs <vX.Y.Z>");
  process.exit(2);
}

const version = rawTag.replace(/^v/, "");
writeFileSync("VERSION", `${version}\n`, "utf8");
console.log(`Stamped version ${version} into VERSION`);
