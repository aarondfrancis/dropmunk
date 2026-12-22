#!/usr/bin/env node
// A strict GitHub CLI stand-in. State lives in $GH_STATE. Unknown arguments fail, and
// --jq runs the caller's real filter through jq, once per page as `gh --paginate` does.
import { execFileSync } from "node:child_process";
import { copyFileSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const stateFile = process.env.GH_STATE;
const state = JSON.parse(readFileSync(stateFile, "utf8"));
const args = process.argv.slice(2);
const save = () => writeFileSync(stateFile, JSON.stringify(state));
function die(message, code = 1) {
  save();
  console.error("fake gh: " + message);
  process.exit(code);
}

// Split "--name value", "--name=value" and bare flags. Reject anything not listed.
function parse(rest, valued, bare = []) {
  const options = {}, positional = [];
  for (let i = 0; i < rest.length; i++) {
    const [name, inline] = rest[i].startsWith("--") ? rest[i].split(/=(.*)/s) : [rest[i]];
    if (valued.includes(name)) (options[name] ??= []).push(inline ?? rest[++i]);
    else if (bare.includes(rest[i])) options[name] = true;
    else if (name.startsWith("-")) die("unexpected option " + rest[i], 2);
    else positional.push(rest[i]);
  }
  return { options, positional };
}
function print(pages, filter) {
  for (const page of pages) {
    const input = JSON.stringify(page);
    process.stdout.write(filter ? execFileSync("jq", ["-r", filter], { input }) : input);
  }
}
function requireRepo(options) {
  if (options["--repo"]?.[0] !== process.env.REPOSITORY) die("wrong or missing --repo", 2);
}

state.calls.push(args);
const failure = (state.failures ?? []).find(text => args.join(" ").includes(text));
if (failure) die("HTTP 500 for " + failure);

if (args[0] === "api") {
  const { options, positional } = parse(args.slice(1), ["--jq", "--method", "-f"], ["--paginate"]);
  const [route] = positional;
  const prefix = `repos/${process.env.REPOSITORY}/`;
  if (positional.length !== 1 || !route.startsWith(prefix)) die("unexpected endpoint " + route, 2);
  const endpoint = route.slice(prefix.length);
  const method = options["--method"]?.[0] ?? (options["-f"] ? "POST" : "GET");
  const fields = Object.fromEntries((options["-f"] ?? []).map(field => field.split(/=(.*)/s)));
  const filter = options["--jq"]?.[0];
  const match = endpoint.match(/^git\/matching-refs\/tags\/(.+)$/);
  const object = endpoint.match(/^git\/tags\/([0-9a-f]{40})$/);
  if (method === "GET" && endpoint === "releases?per_page=100") {
    // Without --paginate only the first page is visible.
    print(options["--paginate"] ? state.releases : state.releases.slice(0, 1), filter);
  } else if (method === "GET" && match) {
    print([state.refs.filter(ref => ref.ref.startsWith("refs/tags/" + match[1]))], filter);
  } else if (method === "GET" && object) {
    const tag = state.tags[object[1]];
    if (!tag) die("HTTP 404");
    print([tag], filter);
  } else if (method === "POST" && endpoint === "git/tags") {
    const sha = "f".repeat(40);
    state.tags[sha] = { sha, tag: fields.tag, object: { type: fields.type, sha: fields.object } };
    print([state.tags[sha]], filter);
  } else if (method === "POST" && endpoint === "git/refs") {
    if (state.race) {
      state.refs.push({ ref: fields.ref, object: state.race });
      die("HTTP 422: Reference already exists");
    }
    if (state.refs.some(ref => ref.ref === fields.ref)) die("HTTP 422: Reference already exists");
    state.refs.push({ ref: fields.ref, object: { type: "tag", sha: fields.sha } });
  } else die(`unexpected request ${method} ${endpoint}`, 2);
} else if (args[0] === "release") {
  const [, command, tag, ...rest] = args;
  const releases = state.releases.flat().filter(release => release.tag_name === tag);
  if (command === "view") {
    const { options } = parse(rest, ["--repo", "--json", "--jq"]);
    requireRepo(options);
    if (options["--json"]?.[0] !== "body" || !releases[0]) die("cannot view release", 2);
    print([{ body: releases[0].body }], options["--jq"]?.[0]);
  } else if (command === "download") {
    const { options } = parse(rest, ["--repo", "--pattern"]);
    requireRepo(options);
    for (const name of options["--pattern"] ?? die("missing --pattern", 2)) copyFileSync(join(state.assets, name), name);
  } else if (command === "edit") {
    const { options } = parse(rest, ["--repo", "--draft", "--latest"]);
    requireRepo(options);
    if (releases.length !== 1) die("cannot edit release", 2);
    releases[0].draft = options["--draft"]?.[0] !== "false";
    releases[0].latest = options["--latest"]?.[0];
  } else die("unexpected release command " + command, 2);
} else die("unexpected command " + args[0], 2);
save();
