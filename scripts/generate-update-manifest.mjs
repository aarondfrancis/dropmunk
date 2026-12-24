#!/usr/bin/env node
/**
 * Generates and validates `latest.json` for Dropmunk's GitHub Releases auto-updater.
 *
 * Usage:
 *   node scripts/generate-update-manifest.mjs \
 *     --version 0.2.1 \
 *     --archive path/to/Dropmunk_0.2.1_universal.app.tar.gz \
 *     --url https://github.com/aarondfrancis/dropmunk/releases/download/v0.2.1/Dropmunk_0.2.1_universal.app.tar.gz \
 *     --dmg-url https://github.com/aarondfrancis/dropmunk/releases/download/v0.2.1/Dropmunk_0.2.1_universal.dmg \
 *     --notes "Release notes" \
 *     --output path/to/latest.json
 */
import { createHash } from "node:crypto";
import { closeSync, openSync, readSync, realpathSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { validateVersion } from "./release-version.mjs";

const SHA256_PATTERN = /^[0-9a-f]{64}$/;

export function sha256File(filePath) {
  const hash = createHash("sha256");
  const fd = openSync(filePath, "r");
  const buffer = Buffer.alloc(1024 * 1024);
  try {
    let bytes;
    while ((bytes = readSync(fd, buffer, 0, buffer.length, null)) > 0) {
      hash.update(buffer.subarray(0, bytes));
    }
  } finally {
    closeSync(fd);
  }
  return hash.digest("hex");
}

function assertHttpsUrl(value, label) {
  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error(`${label} is not a valid URL: ${value}`);
  }
  if (parsed.protocol !== "https:" || parsed.username || parsed.password || parsed.hash) {
    throw new Error(`${label} must use https: ${value}`);
  }
}

export function buildUpdateManifest({ version, url, sha256, dmgUrl, notes, pubDate }) {
  validateVersion(version);
  assertHttpsUrl(url, "url");
  if (dmgUrl !== undefined && dmgUrl !== "") {
    assertHttpsUrl(dmgUrl, "dmgUrl");
  }
  const normalizedSha = typeof sha256 === "string" ? sha256.trim().toLowerCase() : "";
  if (!SHA256_PATTERN.test(normalizedSha)) {
    throw new Error(`Invalid SHA-256 checksum: ${sha256}`);
  }

  const manifest = {
    version,
    pubDate: pubDate ?? new Date().toISOString(),
    url,
    sha256: normalizedSha,
  };
  if (dmgUrl) {
    manifest.dmgUrl = dmgUrl;
  }
  if (notes !== undefined && notes !== "") {
    manifest.notes = notes;
  }
  if (Buffer.byteLength(JSON.stringify(manifest, null, 2)) + 1 > 1024 * 1024) {
    throw new Error("The manifest exceeds the updater’s 1 MiB limit.");
  }
  return manifest;
}

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i];
    if (!key.startsWith("--")) {
      throw new Error(`Unexpected positional argument: ${key}`);
    }
    const value = argv[i + 1];
    if (value === undefined) {
      throw new Error(`Missing value for ${key}`);
    }
    args[key.slice(2)] = value;
    i += 1;
  }
  return args;
}

// Node resolves symlinks in import.meta.url but not in argv.
if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const args = parseArgs(process.argv.slice(2));
  if (!args.version || !args.archive || !args.url || !args.output) {
    console.error(
      "Usage: generate-update-manifest.mjs --version <semver> --archive <path> --url <https-url> --output <path> [--dmg-url <https-url>] [--notes <text>] [--pub-date <rfc3339>]",
    );
    process.exit(2);
  }

  const sha256 = sha256File(args.archive);
  const manifest = buildUpdateManifest({
    version: args.version,
    url: args.url,
    sha256,
    dmgUrl: args["dmg-url"],
    notes: args.notes,
    pubDate: args["pub-date"],
  });
  writeFileSync(args.output, `${JSON.stringify(manifest, null, 2)}\n`, "utf8");
  console.log(`Wrote update manifest to ${args.output} (v${manifest.version}, sha256=${manifest.sha256})`);
}
