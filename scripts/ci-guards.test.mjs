import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { ALLOWED_SKIPS } from "./check-swift-test-log.mjs";

const macOnly = { skip: process.platform !== "darwin" };

function fixture(t, tools = {}) {
  const root = mkdtempSync(join(tmpdir(), "dropmunk ci "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  for (const [name, body] of Object.entries(tools)) {
    writeFileSync(join(root, "bin", name), "#!/bin/bash\n" + body, { mode: 0o700 });
  }
  const run = (command, args, env = {}, cwd) => spawnSync(command, args, {
    cwd, encoding: "utf8",
    env: { ...process.env, PATH: join(root, "bin") + ":" + process.env.PATH, FIXTURE: root, ...env },
  });
  return { root, run };
}
const swift = 'printf "%s\\n" "$*" >> "$FIXTURE/swift-args"\ncat "$FIXTURE/log" >&2\nexit "${SWIFT_STATUS:-0}"\n';
const passed = name => `Test Case '-[${name}]' started.\nTest Case '-[${name}]' passed (0.010 seconds).\n`;
const skipped = (name, reason) => `/repo/Tests/File.swift:9: -[${name}] : Test skipped - ${reason}\nTest Case '-[${name}]' skipped (0.001 seconds).\n`;

test("verify.sh fails on an unlisted skip, names the test and keeps strict checks", t => {
  const { root, run } = fixture(t, { swift });
  writeFileSync(join(root, "log"), passed("OSDropTests.A testOne") + skipped("OSDropTests.BrandTests testShader", "Requires Metal"));
  const result = run("bash", ["scripts/verify.sh"]);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Unexpected skipped test: OSDropTests\.BrandTests testShader \(Requires Metal\)/);
  assert.equal(readFileSync(join(root, "swift-args"), "utf8"),
    "test -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors\n");
});

test("the test runner allows only the listed skips, for their listed reason", t => {
  const { root, run } = fixture(t, { swift });
  const check = (log, args = [], env) => {
    writeFileSync(join(root, "log"), log);
    return run("bash", ["scripts/run-swift-tests.sh", ...args], env).status;
  };
  const listed = [...ALLOWED_SKIPS];
  assert.equal(listed.length, 2);
  const allowed = passed("M.A testOne") + listed.map(entry => skipped(...entry)).join("");
  assert.equal(check(allowed), 0);
  assert.notEqual(check(passed("M.A testOne") + skipped(listed[0][0], "Requires Metal")), 0);
  assert.notEqual(check(skipped(...listed[0])), 0, "a run where everything was skipped");
  assert.notEqual(check(""), 0, "a run with no tests");
  assert.notEqual(check(allowed, [], { SWIFT_STATUS: "1" }), 0, "a failing run");
  assert.equal(check(passed("M.A testOne"), ["--exactly", "1"]), 0);
  assert.notEqual(check(passed("M.A testOne") + passed("M.A testTwo"), ["--exactly", "1"]), 0);
  assert.notEqual(check("", ["--exactly", "1"]), 0);
});

test("verify-packaged-app.sh fails when its filter matches nothing", t => {
  const { root, run } = fixture(t, { swift, codesign: 'touch "$FIXTURE/continued"\nexit 1\n' });
  mkdirSync(join(root, "scripts"));
  for (const name of ["verify-packaged-app.sh", "run-swift-tests.sh", "check-swift-test-log.mjs"]) {
    copyFileSync(join("scripts", name), join(root, "scripts", name));
  }
  for (const name of ["build-app.sh", "package-update.sh"]) writeFileSync(join(root, "scripts", name), "");
  writeFileSync(join(root, "log"), "Executed 0 tests, with 0 failures (0 unexpected) in 0.000 seconds\n");
  const script = join(root, "scripts/verify-packaged-app.sh");
  const empty = run("bash", [script]);
  assert.notEqual(empty.status, 0);
  assert.match(empty.stderr, /Expected exactly 1 executed test\(s\), found 0/);
  assert.equal(existsSync(join(root, "continued")), false);
  // With one executed test it moves on to the signature check.
  writeFileSync(join(root, "log"), passed("OSDropCoreTests.U testReleaseArchiveRoundTrip"));
  run("bash", [script]);
  assert.equal(existsSync(join(root, "continued")), true);
});

const secrets = { APPLE_ID: "person@example.com", APPLE_PASSWORD: "fixture-password", APPLE_TEAM_ID: "TEAMFIXTURE" };
const xcrun = `printf '%s\\n' "$*" >> "$FIXTURE/xcrun"
if [[ "$1" == notarytool ]]; then
  echo "debug $APPLE_ID $APPLE_PASSWORD $APPLE_TEAM_ID" >&2
  echo "Apple service message" >&2
  printf '%s' "$NOTARY_OUTPUT"
  exit "\${NOTARY_STATUS:-0}"
fi
`;
function assertNoSecrets(result) {
  for (const secret of Object.values(secrets)) {
    assert.equal((result.stdout + result.stderr).includes(secret), false, "credential in output");
  }
}

test("notarization staples only accepted submissions and hides credentials", macOnly, t => {
  const { root, run } = fixture(t, { xcrun });
  const id = "2efe2717-52ef-43a5-96dc-0797e4ca1041";
  const notarize = (output, status = "0") => {
    rmSync(join(root, "xcrun"), { force: true });
    const result = run("bash", [".github/scripts/notarize.sh", "app.zip", "Dropmunk.app"], { ...secrets, NOTARY_OUTPUT: output, NOTARY_STATUS: status });
    assertNoSecrets(result);
    return { ...result, stapled: readFileSync(join(root, "xcrun"), "utf8").includes("stapler staple Dropmunk.app") };
  };
  const accepted = notarize(JSON.stringify({ id, status: "Accepted" }));
  assert.equal(accepted.status, 0, accepted.stderr);
  assert.ok(accepted.stapled);
  for (const [output, status, message] of [
    [JSON.stringify({ id, status: "Invalid" }), "0", new RegExp("status: Invalid, submission: " + id)],
    [JSON.stringify({ id, status: "In Progress" }), "124", /exit: 124/],
    ["not json", "0", /status: unknown/],
    ["", "0", /status: unknown/],
    [JSON.stringify({ id, status: "Accepted" }), "1", /exit: 1/],
  ]) {
    const result = notarize(output, status);
    assert.notEqual(result.status, 0, output);
    assert.match(result.stderr, message);
    assert.match(result.stderr, /Apple service message/);
    assert.equal(result.stapled, false);
  }
});

test("the notarization preflight explains failures and hides credentials", t => {
  const { run } = fixture(t, { xcrun });
  const check = env => {
    const result = run("bash", [".github/scripts/check-apple-notarization.sh"], { ...secrets, NOTARY_OUTPUT: "", ...env });
    assertNoSecrets(result);
    return result;
  };
  assert.equal(check({}).status, 0);
  const agreement = check({ NOTARY_STATUS: "69", NOTARY_OUTPUT: "A required agreement is missing or has expired." });
  assert.equal(agreement.status, 69);
  assert.match(agreement.stderr, /developer agreement/);
  const timeout = check({ NOTARY_STATUS: "124", NOTARY_OUTPUT: "timed out" });
  assert.equal(timeout.status, 124);
  assert.match(timeout.stderr, /preflight failed/);
  const missing = check({ APPLE_PASSWORD: "" });
  assert.equal(missing.status, 1);
  assert.match(missing.stderr, /APPLE_PASSWORD/);
});

function metallib({ major = 14, minor = 0, size = 64, magic = "MTLB" } = {}) {
  const bytes = Buffer.alloc(64);
  bytes.write(magic, "ascii");
  bytes.writeUInt16LE(major, 12);
  bytes.writeUInt16LE(minor, 14);
  bytes.writeBigUInt64LE(BigInt(size), 16);
  return bytes;
}

test("the shader check rejects missing, truncated and too-new libraries", t => {
  const { root, run } = fixture(t);
  const file = join(root, "default.metallib");
  const check = bytes => {
    if (bytes) writeFileSync(file, bytes); else rmSync(file, { force: true });
    return run(process.execPath, [".github/scripts/check-metallib.mjs", file]).status;
  };
  assert.equal(check(metallib()), 0);
  for (const bad of [
    null, Buffer.alloc(0), metallib().subarray(0, 14), metallib().subarray(0, 40), metallib({ magic: "NOPE" }),
    metallib({ minor: 1 }), metallib({ major: 15 }),
  ]) assert.notEqual(check(bad), 0);
});

test("a release archive needs a complete app and replaces the old one only on success", macOnly, t => {
  const { root, run } = fixture(t, { lipo: 'echo "$ARCHS"\n' });
  const app = join(root, "Dropmunk.app");
  const output = join(root, "out");
  const archive = join(output, "update.tar.gz");
  const shader = join(app, "Contents/Resources/default.metallib");
  mkdirSync(output);
  writeFileSync(archive, "previous");
  const pack = (args = ["--release"], archs = "x86_64 arm64") => run("bash", ["scripts/package-update.sh", app, archive, ...args], { ARCHS: archs }).status;
  const unchanged = () => {
    assert.deepEqual(readdirSync(output), ["update.tar.gz"]);
    assert.equal(readFileSync(archive, "utf8"), "previous");
  };
  assert.notEqual(pack([]), 0, "missing app");
  unchanged();
  for (const folder of ["MacOS", "Resources"]) mkdirSync(join(app, "Contents", folder), { recursive: true });
  assert.notEqual(pack([]), 0, "missing executable");
  writeFileSync(join(app, "Contents/MacOS/OSDrop"), "binary", { mode: 0o755 });
  assert.notEqual(pack(), 0, "missing shader");
  writeFileSync(shader, metallib().subarray(0, 40));
  assert.notEqual(pack(), 0, "truncated shader");
  writeFileSync(shader, metallib());
  assert.notEqual(pack(undefined, "arm64"), 0, "missing architecture");
  assert.notEqual(pack(["--typo"]), 0);
  unchanged();
  assert.equal(pack(), 0);
  assert.deepEqual(readdirSync(output), ["update.tar.gz"]);
  const names = run("tar", ["-tzf", archive]).stdout.trim().split("\n");
  assert.ok(names.includes("OS Drop.app/Contents/MacOS/OSDrop"));
  assert.ok(names.every(name => name.startsWith("OS Drop.app/")), names.join());
});

test("version stamping is repeatable and leaves VERSION alone on bad input", t => {
  const { root, run } = fixture(t);
  const stamp = tag => run(process.execPath, [resolve(".github/scripts/stamp-release-version.mjs"), tag], {}, root).status;
  const version = () => readFileSync(join(root, "VERSION"), "utf8");
  writeFileSync(join(root, "VERSION"), "0.1.0\n");
  for (const bad of ["v1.2.3-beta.1", "v1.2", "1.2.3", "v01.2.3", "v1.2.3\n", ""]) {
    assert.notEqual(stamp(bad), 0, JSON.stringify(bad));
    assert.equal(version(), "0.1.0\n");
  }
  for (let i = 0; i < 2; i++) {
    assert.equal(stamp("v1.2.3"), 0);
    assert.equal(version(), "1.2.3\n");
  }
});
