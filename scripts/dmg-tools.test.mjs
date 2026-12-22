import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { verifyLayout } from "./verify-dmg-layout.mjs";

const macOnly = { skip: process.platform !== "darwin" };

function word(value) {
  const bytes = Buffer.alloc(4);
  bytes.writeUInt32BE(value);
  return bytes;
}

function record(name, type, data) {
  return Buffer.concat([
    word(name.length), Buffer.from(name, "utf16le").swap16(),
    Buffer.from(type + "blob"), word(data.length), data,
  ]);
}

test("release layout requires both Finder positions and the background alias", macOnly, () => {
  function layout(x = 180, image = "dmg-background.tiff") {
    const opts = Buffer.from(`<plist version="1.0"><dict>
      <key>iconSize</key><integer>128</integer><key>backgroundType</key><integer>2</integer>
      <key>backgroundImageAlias</key><data>${Buffer.from(image).toString("base64")}</data>
    </dict></plist>`);
    return Buffer.concat([
      record("Dropmunk.app", "Iloc", Buffer.concat([word(x), word(182)])),
      record("Applications", "Iloc", Buffer.concat([word(480), word(182)])),
      record(".", "icvp", opts),
    ]);
  }
  verifyLayout(layout());
  assert.throws(() => verifyLayout(Buffer.alloc(6148)), /Missing Finder/);
  assert.throws(() => verifyLayout(layout(181)), /Unexpected Finder position/);
  assert.throws(() => verifyLayout(layout(180, "old.tiff")), /Unexpected Finder background/);
  assert.throws(() => verifyLayout(layout().subarray(0, -1)), /Incomplete Finder/);
});

function mountFixture(t, failDetach) {
  const root = mkdtempSync(join(tmpdir(), "os drop dmg "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const image = join(root, "fixture.dmg");
  writeFileSync(image, "");
  // Simulate a truncated attach result. The same image is already open
  // elsewhere, and the correct disk lists a partition before its device.
  writeFileSync(join(root, "hdiutil"), `#!/bin/bash
set -eu
case "$1" in
  attach)
    shift 2
    until [[ "$1" == -mountpoint ]]; do shift; done
    mkdir "$2/Dropmunk.app"
    printf '%s' "$2" > "$TMPDIR/path"
    echo truncated ;;
  info)
    point="$(cat "$TMPDIR/path")"
    echo '{"images":[{"image-path":"'"$IMAGE"'","system-entities":[{"dev-entry":"/dev/disk910","mount-point":"'"$TMPDIR"'"}]},
      {"image-path":"'"$IMAGE"'","system-entities":[{"dev-entry":"/dev/disk911s1","mount-point":"'"$point"'"},{"dev-entry":"/dev/disk911"}]}]}' ;;
  detach)
    echo "$*" >> "$TMPDIR/detach"
    [[ "$2" == /dev/disk911 && "$FAIL" == 0 ]] || exit 1
    rmdir "$(cat "$TMPDIR/path")/Dropmunk.app" ;;
  *) exit 2 ;;
esac
`, { mode: 0o700 });
  const result = spawnSync("bash", ["scripts/dmg-mount.sh", image, "read", "test", "-d"], {
    encoding: "utf8",
    env: { ...process.env, TMPDIR: root, PATH: root + ":" + process.env.PATH, IMAGE: image, FAIL: failDetach ? "1" : "0" },
  });
  const point = readFileSync(join(root, "path"), "utf8");
  const attempts = readFileSync(join(root, "detach"), "utf8").trim().split("\n");
  return { result, point, attempts };
}

test("a truncated attach result recovers only the requested mount", macOnly, t => {
  const { result, point, attempts } = mountFixture(t, false);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(attempts, ["detach /dev/disk911 -quiet"]);
  assert.equal(existsSync(point), false);
});

test("a busy disk gets one forced retry and keeps its mount on failure", macOnly, t => {
  const { result, point, attempts } = mountFixture(t, true);
  assert.equal(result.status, 72);
  assert.deepEqual(attempts, ["detach /dev/disk911 -quiet", "detach /dev/disk911 -force -quiet"]);
  assert.match(result.stderr, /could not detach \/dev\/disk911/);
  assert.ok(existsSync(join(point, "Dropmunk.app")));
});
