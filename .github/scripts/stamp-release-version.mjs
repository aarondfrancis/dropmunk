#!/usr/bin/env node
/**
 * Stamps the release version (from a `vX.Y.Z` tag) into VERSION during CI release builds.
 */
import { writeFileSync } from "node:fs";

import { versionForTag } from "../../scripts/release-version.mjs";

const version = versionForTag(process.argv[2]);
writeFileSync("VERSION", `${version}\n`, "utf8");
console.log(`Stamped version ${version} into VERSION`);
