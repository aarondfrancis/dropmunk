#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Finder stores each position as the first two big-endian words of the
// named item's Iloc blob. The root's icvp blob is an icon-view binary plist.
function blob(store, name, type) {
  const count = Buffer.alloc(4);
  count.writeUInt32BE(name.length);
  const key = Buffer.concat([count, Buffer.from(name, "utf16le").swap16(), Buffer.from(type + "blob")]);
  const index = store.indexOf(key);
  if (index < 0) throw new Error(`Missing Finder ${type} record for ${name}`);
  const start = index + key.length;
  const length = store.readUInt32BE(start);
  if (length > store.length - start - 4) throw new Error("Incomplete Finder layout record");
  return store.subarray(start + 4, start + 4 + length);
}

export function verifyLayout(store) {
  for (const [name, x] of [["Dropmunk.app", 180], ["Applications", 480]]) {
    const position = blob(store, name, "Iloc");
    if (position.readUInt32BE(0) !== x || position.readUInt32BE(4) !== 182) {
      throw new Error(`Unexpected Finder position for ${name}`);
    }
  }
  const options = blob(store, ".", "icvp");
  const field = key => execFileSync("plutil", ["-extract", key, "raw", "-o", "-", "-"],
    { input: options, encoding: "utf8" }).trim();
  if (Number(field("iconSize")) !== 128 || Number(field("backgroundType")) !== 2 ||
      !Buffer.from(field("backgroundImageAlias"), "base64").includes("dmg-background.tiff")) {
    throw new Error("Unexpected Finder background or icon size");
  }
}

// Node resolves symlinks in import.meta.url but not in argv.
if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  verifyLayout(readFileSync(process.argv[2]));
  console.log("Verified Finder icon placement and background.");
}
