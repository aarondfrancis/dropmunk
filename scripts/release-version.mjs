#!/usr/bin/env node
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const MAX_COMPONENT = 9223372036854775807n; // Swift.Int on supported macOS architectures
const SEMVER = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/;

export function validateVersion(version) {
  const match = typeof version === "string" && SEMVER.exec(version);
  if (!match || match.slice(1, 4).some(part => part.length > 19 || BigInt(part) > MAX_COMPONENT)) {
    throw new Error("Expected a canonical SemVer version with 64-bit components.");
  }
  return version;
}

export function versionForTag(tag) {
  if (typeof tag !== "string" || !/^v\d+\.\d+\.\d+$/.test(tag)) {
    throw new Error("Expected a stable release tag such as v1.2.3.");
  }
  return validateVersion(tag.slice(1));
}

export function isNewerTag(tag, previous) {
  const a = versionForTag(tag).split(".").map(BigInt);
  const b = versionForTag(previous).split(".").map(BigInt);
  for (let i = 0; i < 3; i++) {
    if (a[i] !== b[i]) return a[i] > b[i];
  }
  return false;
}

// Node resolves symlinks in import.meta.url but not in argv.
if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [, , command, value] = process.argv;
  try {
    if (command === "version") validateVersion(value);
    else if (command === "tag") versionForTag(value);
    else if (command === "latest") {
      versionForTag(value);
      const { readFileSync } = await import("node:fs");
      const published = readFileSync(0, "utf8").split(/\r?\n/).filter(Boolean);
      process.stdout.write(String(published.every(previous => isNewerTag(value, previous))) + "\n");
    } else {
      throw new Error("Expected version, tag or latest.");
    }
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
