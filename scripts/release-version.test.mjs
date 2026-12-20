import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { isNewerTag, validateVersion, versionForTag } from "./release-version.mjs";
import { buildUpdateManifest } from "./generate-update-manifest.mjs";

test("the build accepts canonical SemVer and tags require stable versions", () => {
  const fixtures = JSON.parse(readFileSync(new URL("../Tests/OSDropCoreTests/Fixtures/release-versions.json", import.meta.url)));
  for (const version of fixtures.valid) {
    assert.equal(validateVersion(version), version);
  }
  for (const invalid of fixtures.invalid) {
    assert.throws(() => validateVersion(invalid));
    assert.throws(() => versionForTag("v" + invalid));
  }
  assert.equal(versionForTag("v1.2.3"), "1.2.3");
  assert.throws(() => versionForTag("v1.2.3-beta"));
  assert.throws(() => versionForTag("1.2.3"));
});

test("publishing only marks a strictly newer stable release as latest", () => {
  assert.equal(isNewerTag("v1.9007199254740993.0", "v1.9007199254740992.0"), true);
  const compare = input => spawnSync(process.execPath, ["scripts/release-version.mjs", "latest", "v2.1.0"], { input, encoding: "utf8" });
  for (const [list, expected] of [["", "true"], ["v1.0.0\nv2.0.9\n", "true"], ["v2.1.0\n", "false"], ["v1.0.0\nv2.1.1", "false"]]) {
    const result = compare(list);
    assert.equal(result.status, 0);
    assert.equal(result.stdout.trim(), expected);
  }
  assert.notEqual(compare("unexpected-tag").status, 0);
});

test("manifest limits match the Swift updater", () => {
  const options = { version: "0.2.0", url: "https://example.org/update", sha256: "0".repeat(64) };
  assert.throws(() => buildUpdateManifest({ ...options, version: "0.1.9223372036854775808" }));
  assert.throws(() => buildUpdateManifest({ ...options, notes: "x".repeat(1024 * 1024) }));
  assert.throws(() => buildUpdateManifest({ ...options, url: "https://example.org/update#fragment" }));
});
