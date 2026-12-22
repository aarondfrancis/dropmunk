// These tests create and mount small real disk images, without Finder.
import test from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const options = { skip: process.platform !== "darwin", timeout: 180_000 };
const hash = file => createHash("sha256").update(readFileSync(file)).digest("hex");
const mounts = root => spawnSync("hdiutil", ["info"], { encoding: "utf8" }).stdout.split("\n").filter(line => line.includes(root));

function run(command, args, env = {}) {
  const result = spawnSync(command, args, { encoding: "utf8", env: { ...process.env, ...env } });
  return { ...result, output: result.stdout + result.stderr };
}

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "dropmunk image ")));
  t.after(() => {
    // Never delete a folder that still backs or holds a mounted volume.
    assert.deepEqual(mounts(root), []);
    rmSync(root, { recursive: true, force: true });
  });
  const app = join(root, "Dropmunk.app");
  mkdirSync(join(app, "Contents/MacOS"), { recursive: true });
  mkdirSync(join(app, "Contents/Resources"));
  mkdirSync(join(root, "tmp"));
  return { root, app, env: { TMPDIR: join(root, "tmp") } };
}

function plainImage({ root, app }) {
  const source = join(root, "source");
  mkdirSync(join(source, ".background"), { recursive: true });
  writeFileSync(join(source, ".background/dmg-background.tiff"), "fixture");
  writeFileSync(join(source, ".VolumeIcon.icns"), "fixture");
  symlinkSync("/Applications", join(source, "Applications"));
  assert.equal(run("ditto", [app, join(source, "Dropmunk.app")]).status, 0);
  const image = join(root, "fixture.dmg");
  const made = run("hdiutil", ["create", "-srcfolder", source, "-volname", "Dropmunk Fixture", "-fs", "HFS+", "-format", "UDZO", image]);
  assert.equal(made.status, 0, made.output);
  return image;
}

test("an unstyled image is valid, hides its support files and is not accepted as a release", options, t => {
  const f = fixture(t);
  assert.equal(run("cp", ["/usr/bin/true", join(f.app, "Contents/MacOS/OSDrop")]).status, 0);
  writeFileSync(join(f.app, "Contents/Resources/AppIcon.icns"), "fixture");
  const plist = join(f.app, "Contents/Info.plist");
  assert.equal(run("plutil", ["-create", "xml1", plist]).status, 0);
  assert.equal(run("plutil", ["-insert", "CFBundleShortVersionString", "-string", "1.2.3", plist]).status, 0);
  const image = join(f.root, "Dropmunk.dmg");
  const args = ["scripts/package-dmg.sh", "--unstyled", "--app", f.app, "--output", image, "--sign-identity", "-"];
  const packaged = run("bash", args, f.env);
  assert.equal(packaged.status, 0, packaged.output);
  assert.equal(run("hdiutil", ["verify", image]).status, 0);
  assert.equal(run("bash", ["scripts/verify-macos-dmg-hidden-files.sh", image], f.env).status, 0);
  assert.notEqual(run("bash", ["scripts/verify-macos-dmg-hidden-files.sh", image], { ...f.env, REQUIRE_STYLED_DMG: "1" }).status, 0);
  assert.equal(run("bash", args, { ...f.env, REQUIRE_STYLED_DMG: "1" }).status, 2);
  // The Swift interpreter leaves its own folders here. The scripts use mktemp names.
  assert.deepEqual(readdirSync(join(f.root, "tmp")).filter(name => name.startsWith("tmp.")), []);
});

test("post-processing hides support files, keeps the format and is repeatable", options, t => {
  const f = fixture(t);
  const image = plainImage(f);
  const verify = () => run("bash", ["scripts/verify-macos-dmg-hidden-files.sh", image], f.env);
  assert.match(verify().output, /Expected Finder invisible flag/);
  assert.deepEqual(mounts(f.root), []);
  for (let i = 0; i < 2; i++) {
    const result = run(process.execPath, ["scripts/postprocess-macos-dmg.mjs", image], f.env);
    assert.equal(result.status, 0, result.output);
    assert.match(run("hdiutil", ["imageinfo", "-format", image]).stdout, /UDZO/);
    // The artwork and icon are now hidden, so the check stops at the next file. macOS discards
    // a placeholder .DS_Store here. The packaging test above covers hiding that one.
    assert.match(verify().output, /support file is missing: .*\/\.DS_Store/);
  }
  assert.deepEqual(readdirSync(f.root).filter(name => name.startsWith(".os-drop-dmg-")), []);
});

test("an interrupted run detaches its volume and keeps the original image", options, async t => {
  const f = fixture(t);
  const image = plainImage(f);
  const before = hash(image);
  const bin = join(f.root, "bin");
  mkdirSync(bin);
  // Hold the run while its volume is mounted.
  writeFileSync(join(bin, "xcrun"), '#!/bin/bash\ntouch "$MARKER"\nexec sleep 60\n', { mode: 0o700 });
  const marker = join(f.root, "mounted");
  const child = spawn(process.execPath, ["scripts/postprocess-macos-dmg.mjs", image], {
    detached: true, stdio: "ignore",
    env: { ...process.env, ...f.env, PATH: bin + ":" + process.env.PATH, MARKER: marker },
  });
  const exited = once(child, "exit");
  for (let i = 0; i < 600 && !existsSync(marker); i++) await sleep(100);
  assert.ok(existsSync(marker), "the image was never mounted");
  assert.notDeepEqual(mounts(f.root), []);
  // Ctrl-C and a cancelled CI step signal the whole process group.
  process.kill(-child.pid, "SIGINT");
  await exited;
  for (let i = 0; i < 200 && mounts(f.root).length; i++) await sleep(100);
  assert.deepEqual(mounts(f.root), []);
  assert.equal(hash(image), before);
});
