#!/usr/bin/env node
import { existsSync, lstatSync, mkdtempSync, readdirSync, renameSync, rmSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { execFileSync } from "node:child_process";

const script = fileURLToPath(import.meta.url);

function run(command, args, options = {}) {
  return execFileSync(command, args, {
    encoding: "utf8",
    ...options,
  });
}

function runLogged(command, args) {
  execFileSync(command, args, {
    stdio: "inherit",
  });
}

function collectDmgPaths(inputPath, output) {
  if (!existsSync(inputPath)) {
    return;
  }

  const stats = lstatSync(inputPath);
  if (stats.isFile()) {
    if (inputPath.endsWith(".dmg")) {
      output.add(path.resolve(inputPath));
    }
    return;
  }

  if (!stats.isDirectory()) {
    return;
  }

  for (const name of readdirSync(inputPath)) {
    collectDmgPaths(path.join(inputPath, name), output);
  }
}

function readDmgFormat(dmgPath) {
  const info = run("hdiutil", ["imageinfo", "-plist", dmgPath]);
  return run("plutil", ["-extract", "Format", "raw", "-o", "-", "-"], { input: info }).trim();
}

function markInvisible(targetPath) {
  if (!existsSync(targetPath)) {
    return;
  }

  if (lstatSync(targetPath).isSymbolicLink()) throw new Error("Expected a regular DMG support file");
  runLogged("xcrun", ["SetFile", "-a", "V", targetPath]);

  try {
    runLogged("chflags", ["hidden", targetPath]);
  } catch {
    // SetFile carries the important Finder invisibility bit; chflags is best-effort.
  }
}

function markInvisibleRecursive(targetPath) {
  if (!existsSync(targetPath)) {
    return;
  }

  markInvisible(targetPath);
  if (!lstatSync(targetPath).isDirectory()) {
    return;
  }

  for (const entry of readdirSync(targetPath, { withFileTypes: true })) {
    markInvisibleRecursive(path.join(targetPath, entry.name));
  }
}

function postprocessDmg(dmgPath) {
  const originalFormat = readDmgFormat(dmgPath);
  const tempDir = mkdtempSync(path.join(path.dirname(dmgPath), ".os-drop-dmg-"));
  const working = path.join(tempDir, "working.dmg");
  const fixed = path.join(tempDir, "fixed.dmg");
  let detached = true;
  try {
    console.log(`Post-processing DMG metadata: ${dmgPath}`);
    runLogged("hdiutil", ["convert", dmgPath, "-format", "UDRW", "-ov", "-o", working]);
    detached = false;
    runLogged("bash", [
      path.join(path.dirname(script), "dmg-mount.sh"), working, "write", process.execPath, script, "--mounted",
    ]);
    detached = true;
    runLogged("hdiutil", ["convert", working, "-format", originalFormat, "-ov", "-o", fixed]);
    renameSync(fixed, dmgPath);
  } finally {
    if (detached) rmSync(tempDir, { recursive: true, force: true });
    else console.error(`Mount step failed. Preserving the working image at ${working}`);
  }
}

if (process.platform !== "darwin") {
  console.log("Skipping DMG post-processing on non-macOS host.");
  process.exit(0);
}

const requestedPaths = process.argv.slice(2);
if (requestedPaths[0] === "--mounted") {
  const mountPoint = requestedPaths[1];
  if (!mountPoint || !existsSync(path.join(mountPoint, "Dropmunk.app"))) {
    throw new Error("Expected a mounted Dropmunk disk image");
  }
  markInvisibleRecursive(path.join(mountPoint, ".background"));
  markInvisible(path.join(mountPoint, ".VolumeIcon.icns"));
  markInvisible(path.join(mountPoint, ".DS_Store"));
  process.exit(0);
}
const buildDir = path.resolve(path.dirname(script), "..", process.env.BUILD_DIR || "build");
const searchRoots = requestedPaths.length > 0 ? requestedPaths : [buildDir];
const dmgPaths = new Set();

for (const searchRoot of searchRoots) {
  collectDmgPaths(searchRoot, dmgPaths);
}

if (dmgPaths.size === 0) {
  console.log("No DMG files found to post-process.");
  process.exit(0);
}

for (const dmgPath of [...dmgPaths].sort()) {
  postprocessDmg(dmgPath);
}
