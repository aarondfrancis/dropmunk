import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const target = "0123456789abcdef0123456789abcdef01234567";
const other = "a".repeat(40);
const tagObject = "b".repeat(40);
const tagName = "v1.2.3";
const ref = (object, name = tagName) => ({ ref: "refs/tags/" + name, object });
const commit = sha => ({ type: "commit", sha });
const annotated = object => ({ refs: [ref({ type: "tag", sha: tagObject })], tags: { [tagObject]: { object } } });
const release = (tag_name, draft, extra) => ({ tag_name, draft, prerelease: false, body: "Notes", ...extra });

function fixture(t, initial = {}) {
  const root = mkdtempSync(join(tmpdir(), "dropmunk release "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  mkdirSync(join(root, "work"));
  symlinkSync(resolve("scripts/test-support/fake-gh.mjs"), join(root, "bin/gh"));
  const file = join(root, "state.json");
  writeFileSync(file, JSON.stringify({ releases: [[]], refs: [], tags: {}, calls: [], ...initial }));
  return {
    root,
    state: () => JSON.parse(readFileSync(file, "utf8")),
    run(script, args = [], env = {}) {
      return spawnSync("bash", [resolve(".github/scripts", script), ...args], {
        cwd: join(root, "work"), encoding: "utf8",
        env: {
          ...process.env, PATH: join(root, "bin") + ":" + process.env.PATH, GH_STATE: file,
          REPOSITORY: "fixture/os-drop", RELEASE_TAG: tagName, TARGET_SHA: target, ...env,
        },
      });
    },
  };
}
const writes = state => state.calls.filter(call => call.includes("--method") || ["edit", "create", "upload", "delete"].includes(call[1]));

test("a missing tag is created as an annotated tag at the release commit", t => {
  // matching-refs also returns longer names, which must not count as this tag.
  const f = fixture(t, { refs: [ref(commit(other), tagName + "0")] });
  assert.notEqual(f.run("ensure-release-tag.sh", ["--verify-only"]).status, 0);
  assert.deepEqual(writes(f.state()), []);
  const result = f.run("ensure-release-tag.sh");
  assert.equal(result.status, 0, result.stderr);
  const state = f.state();
  const created = state.refs.find(item => item.ref === "refs/tags/" + tagName);
  assert.equal(created.object.type, "tag");
  assert.equal(state.tags[created.object.sha].tag, tagName);
  assert.deepEqual(state.tags[created.object.sha].object, commit(target));
  assert.equal(f.run("ensure-release-tag.sh", ["--verify-only"]).status, 0);
});

for (const [name, state, accepted] of [
  ["lightweight tag at the release commit", { refs: [ref(commit(target))] }, true],
  ["annotated tag at the release commit", annotated(commit(target)), true],
  ["lightweight tag at another commit", { refs: [ref(commit(other))] }, false],
  ["annotated tag at another commit", annotated(commit(other)), false],
  ["annotated tag of a tree", annotated({ type: "tree", sha: target }), false],
  ["tag object that cannot be read", { refs: [ref({ type: "tag", sha: tagObject })] }, false],
]) {
  test(`an existing ${name} is ${accepted ? "accepted" : "rejected"} and never changed`, t => {
    const f = fixture(t, state);
    for (const args of [[], ["--verify-only"]]) {
      const result = f.run("ensure-release-tag.sh", args);
      assert.equal(result.status === 0, accepted, result.stderr);
    }
    assert.deepEqual(writes(f.state()), []);
    assert.deepEqual(f.state().refs, state.refs);
  });
}

test("losing a tag creation race is safe only when the winner used the same commit", t => {
  const same = fixture(t, { race: commit(target) });
  const result = same.run("ensure-release-tag.sh");
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /creation race/);
  const wrong = fixture(t, { race: commit(other) });
  assert.notEqual(wrong.run("ensure-release-tag.sh").status, 0);
  assert.deepEqual(wrong.state().refs, [ref(commit(other))]);
});

test("tag lookup errors never lead to a new tag", t => {
  const f = fixture(t, { failures: ["matching-refs"] });
  assert.notEqual(f.run("ensure-release-tag.sh").status, 0);
  assert.deepEqual(writes(f.state()), []);
  const failedCreate = fixture(t, { failures: ["git/tags --method"] });
  assert.notEqual(failedCreate.run("ensure-release-tag.sh").status, 0);
  assert.deepEqual(failedCreate.state().refs, []);
});

for (const [name, releases, status, allowMissing] of [
  ["no release", [[release("v1.2.30", true)]], 1, "missing"],
  ["one draft on a later page", [[release("v1.2.2", false)], [release(tagName, true)]], 0, "draft"],
  ["duplicate drafts", [[release(tagName, true)], [release(tagName, true)]], 1, null],
  ["a published release", [[release(tagName, false)]], 1, null],
  ["a draft beside a published release", [[release(tagName, true), release(tagName, false)]], 1, null],
  ["an invalid draft field", [[release(tagName, null)]], 1, null],
]) {
  test(`draft guard with ${name}`, t => {
    const f = fixture(t, { releases });
    assert.equal(f.run("ensure-draft-release.sh").status, status);
    const optional = f.run("ensure-draft-release.sh", ["--allow-missing"]);
    assert.equal(optional.status === 0, allowMissing !== null, optional.stderr);
    if (allowMissing) assert.equal(optional.stdout.trim().split("\n").at(-1), allowMissing);
    assert.deepEqual(writes(f.state()), []);
  });
}

test("the draft guard refuses to guess after an API error", t => {
  const f = fixture(t, { failures: ["releases?per_page"] });
  const result = f.run("ensure-draft-release.sh", ["--allow-missing"]);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Cannot determine release state/);
});

function publishFixture(t, { published = [], ...initial } = {}) {
  const f = fixture(t, {
    refs: [ref(commit(target))],
    releases: [[release(tagName, true, { body: "Line one\nLine two" })], published.map(name => release(name, false))],
    ...initial,
  });
  const assets = join(f.root, "assets");
  mkdirSync(assets);
  const files = {
    "Dropmunk_1.2.3_universal.dmg": "disk image", "Dropmunk_1.2.3_universal.app.tar.gz": "archive",
    "latest.json": JSON.stringify({ notes: "Line one\nLine two" }),
  };
  const sha = text => createHash("sha256").update(text).digest("hex");
  for (const [name, text] of Object.entries(files)) writeFileSync(join(assets, name), text);
  const digest = sha(Object.entries(files).map(([name, text]) => `${sha(text)}  ${name}\n`).join(""));
  const file = join(f.root, "state.json");
  const update = change => writeFileSync(file, JSON.stringify({ ...f.state(), ...change }));
  update({ assets });
  return { ...f, assets, update, publish: () => f.run("publish-release.sh", [], { EXPECTED_SHA: digest }) };
}
const draftOf = f => f.state().releases.flat().find(item => item.tag_name === tagName);

test("a verified draft is published and only the newest version becomes latest", t => {
  for (const [published, latest] of [[[], "true"], [["v1.2.2"], "true"], [["v1.3.0"], "false"]]) {
    const f = publishFixture(t, { published });
    const result = f.publish();
    assert.equal(result.status, 0, result.stderr);
    assert.equal(draftOf(f).draft, false);
    assert.equal(draftOf(f).latest, latest);
  }
});

for (const [name, change] of [
  ["a changed disk image", f => writeFileSync(join(f.assets, "Dropmunk_1.2.3_universal.dmg"), "replaced")],
  ["a changed archive", f => writeFileSync(join(f.assets, "Dropmunk_1.2.3_universal.app.tar.gz"), "replaced")],
  ["a changed manifest", f => writeFileSync(join(f.assets, "latest.json"), JSON.stringify({ notes: "Line one\nLine two", url: "x" }))],
  ["a missing asset", f => rmSync(join(f.assets, "latest.json"))],
  ["changed notes", f => f.update({ releases: [[release(tagName, true, { body: "Edited" })]] })],
  ["a moved tag", f => f.update({ refs: [ref(commit(other))] })],
  ["a failed release lookup", f => f.update({ failures: ["prerelease == false"] })],
]) {
  test(`publishing stops after ${name}`, t => {
    const f = publishFixture(t);
    change(f);
    assert.notEqual(f.publish().status, 0);
    assert.equal(draftOf(f).draft, true);
    assert.deepEqual(writes(f.state()), []);
  });
}
