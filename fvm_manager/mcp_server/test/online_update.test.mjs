import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {cp, lstat, mkdir, mkdtemp, readFile, readdir, rm, symlink, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath} from "node:url";
import {test} from "node:test";
import {update} from "../../codex_skills/flutter-manager-mcp/scripts/update_flutter_manager.mjs";

const skill = fileURLToPath(new URL("../../codex_skills/flutter-manager-mcp/", import.meta.url));
const server = new URL("../dist/flutter-manager-mcp.mjs", import.meta.url);
const info = new URL("../update.json", import.meta.url);
const commit = "a".repeat(40);
const prefix = "fvm_manager/codex_skills/flutter-manager-mcp/";
const serverPath = "fvm_manager/mcp_server/dist/flutter-manager-mcp.mjs";
const infoPath = "fvm_manager/mcp_server/update.json";
const sha256 = data => createHash("sha256").update(data).digest("hex");
const gitHash = data => createHash("sha1").update("blob " + data.length + "\0").update(data).digest("hex");

async function fixture(t) {
  const directory = await mkdtemp(join(tmpdir(), "manager update "));
  t.after(() => rm(directory, {recursive:true, force:true}));
  const root = join(directory, "flutter-manager-mcp");
  const executable = join(directory, "flutter-manager-mcp.mjs");
  await cp(skill, root, {recursive:true});
  await cp(server, executable);
  const files = new Map([[serverPath, await readFile(server)], [infoPath, await readFile(info)]]);
  const collect = async (relative = "") => {
    for (const entry of await readdir(join(skill, relative), {withFileTypes:true})) {
      const path = relative + entry.name;
      if (entry.isDirectory()) await collect(path + "/");
      else files.set(prefix + path, await readFile(join(skill, path)));
    }
  };
  await collect();
  const requested = [];
  const entries = () => [...files].map(([path, bytes]) => ({
    type:"blob", path, size:bytes.length, mode:"100644", sha:gitHash(bytes),
  }));
  async function get(url, limit) {
    requested.push(url);
    const api = "https://api.github.com/repos/haoyuanwu/flutter_manager/git/";
    if (url === api + "trees/main?recursive=1") {
      return Buffer.from(JSON.stringify({sha:commit, truncated:false, tree:entries()}));
    }
    const base = "https://raw.githubusercontent.com/haoyuanwu/flutter_manager/" + commit + "/";
    const path = url.startsWith(base) ? url.slice(base.length) :
      entries().find(item => url === api + "blobs/" + item.sha)?.path;
    assert.ok(files.has(path), "unknown or unpinned request: " + url);
    assert.equal(limit, files.get(path).length);
    return files.get(path);
  }
  const check = ["--check", "--skill-dir",root,"--server",executable];
  const apply = ["--apply","--commit",commit,...check.slice(1)];
  return {directory,root,executable,files,get,requested,check,apply};
}

test("the main update manifest binds the bundled Server to the exact local tools", async () => {
  const value = JSON.parse(await readFile(info));
  assert.deepEqual(value, {
    format:1, apiVersion:3, serverSha256:sha256(await readFile(server)),
    toolsSha256:sha256(await readFile(join(skill, "references/tools.json"))),
  });
});

test("a trusted export can upgrade an old Skill with no updater; every registered file is covered", async t => {
  const f = await fixture(t);
  const assets = await readFile(new URL("../../pubspec.yaml", import.meta.url), "utf8");
  const registered = [...assets.matchAll(/^\s*- codex_skills\/flutter-manager-mcp\/(\S+)/gm)]
    .map(match => match[1]).sort();
  const actual = [...f.files.keys()].filter(key => key.startsWith(prefix)).map(key => key.slice(prefix.length)).sort();
  assert.deepEqual(registered, actual);
  const updatable = registered.filter(name => name !== "references/tools.json");
  for (const name of updatable) {
    if (name === "SKILL.md") await writeFile(join(f.root,name), "---\nname: flutter-manager-mcp\n---\nold");
    else await rm(join(f.root,name));
  }
  const result = await update(f.apply.slice(0,-2),f.get);
  assert.deepEqual(result.files.sort(),updatable);
  for (const name of registered) assert.deepEqual(await readFile(join(f.root,name)), f.files.get(prefix+name));
  assert.equal((await update(f.check,f.get)).status, "current");
});

test("check does not write, apply preserves paths, old files, unrelated content and is idempotent", async t => {
  const f = await fixture(t);
  const entry = join(f.root,"SKILL.md");
  const old = Buffer.from("---\nname: flutter-manager-mcp\n---\nlocal edition");
  await writeFile(entry,old);
  await writeFile(f.executable,"old server");
  await writeFile(join(f.root,"personal.md"),"keep");
  const before = await readdir(f.directory);
  const check = await update(f.check, f.get);
  assert.equal(check.status,"available");
  assert.deepEqual(new Set(check.files),new Set(["SKILL.md","flutter-manager-mcp.mjs"]));
  assert.deepEqual(await readdir(f.directory),before);
  assert.deepEqual(await readFile(entry),old);
  const result = await update(f.apply, f.get);
  assert.equal(result.reloadRequired,true);
  assert.deepEqual(await readFile(entry),f.files.get(prefix+"SKILL.md"));
  assert.deepEqual(await readFile(f.executable),f.files.get(serverPath));
  assert.deepEqual(await readFile(join(result.backup,"SKILL.md.bak")),old);
  assert.equal(await readFile(join(result.backup,"flutter-manager-mcp.mjs.bak"),"utf8"),"old server");
  assert.equal(await readFile(join(f.root,"personal.md"),"utf8"),"keep");
  assert.equal((await update(f.apply,f.get)).status,"current");
  assert.equal(f.requested.some(url=>url.endsWith("command-guide.md")),false);
});

test("component updates are independent, fallback uses only the pinned Git object", async t => {
  const f = await fixture(t);
  const guide = join(f.root,"references/command-guide.md");
  await writeFile(guide, "old guide");
  await writeFile(f.executable,"old server");
  await update(f.apply.concat("--only-server"), f.get);
  assert.equal(await readFile(guide,"utf8"),"old guide");
  await writeFile(f.executable,"new custom server");
  await update(f.apply.slice(0,-2), (url,limit) => {
    if (url.includes("raw.githubusercontent.com")) throw new Error("network blocked");
    return f.get(url,limit);
  });
  assert.deepEqual(await readFile(guide), f.files.get(prefix+"references/command-guide.md"));
  assert.equal(await readFile(f.executable,"utf8"),"new custom server");
  assert.ok(f.requested.some(url=>url.includes("/git/blobs/")));
});

test("moved main, incompatible metadata, damaged files and changed schema never alter the installation", async t => {
  const f = await fixture(t);
  const guide = join(f.root,"references/command-guide.md");
  await writeFile(guide,"old guide");
  await writeFile(f.executable,"old server");
  const before = await readdir(f.directory);
  await assert.rejects(update(f.apply.map(x=>x===commit?"b".repeat(40):x),f.get),/changed/);
  await assert.rejects(update(f.apply,(url,limit)=>url.endsWith("command-guide.md")?Buffer.from("bad"):f.get(url,limit)),/mismatch/);
  const manifest = JSON.parse(f.files.get(infoPath));
  const entry = f.files.get(prefix + "SKILL.md");
  f.files.set(prefix + "SKILL.md", Buffer.from("---\nname: wrong-skill\n---\n"));
  await assert.rejects(update(f.apply,f.get),/Invalid Flutter Manager SKILL/);
  f.files.set(prefix + "SKILL.md", entry);
  f.files.set(infoPath, Buffer.from(JSON.stringify({...manifest,apiVersion:4})));
  await assert.rejects(update(f.apply,f.get),/compatible/);
  f.files.set(infoPath, Buffer.from(JSON.stringify({...manifest,serverSha256:"0".repeat(64)})));
  await assert.rejects(update(f.apply,f.get),/SHA-256/);
  f.files.set(infoPath, Buffer.from(JSON.stringify(manifest)));
  f.files.set(prefix+"references/tools.json",Buffer.from("{}"));
  await assert.rejects(update(f.apply,f.get),/schemas differ/);
  f.files.delete(infoPath);
  await assert.rejects(update(f.apply,f.get),/no compatible update/);
  assert.equal(await readFile(f.executable,"utf8"),"old server");
  assert.equal(await readFile(guide,"utf8"),"old guide");
  assert.deepEqual(await readdir(f.directory),before);
});

test("a local edit during download rolls back earlier replacements", async t => {
  const f = await fixture(t);
  const guide = join(f.root,"references/command-guide.md");
  await writeFile(guide, "old guide");
  await writeFile(f.executable,"old server");
  await assert.rejects(update(f.apply,async (url,limit) => {
    if (url.endsWith(serverPath)) await writeFile(f.executable,"concurrent edit");
    return f.get(url,limit);
  }),/File changed/);
  assert.equal(await readFile(f.executable,"utf8"),"concurrent edit");
  assert.equal(await readFile(guide,"utf8"),"old guide");
});

test("unsafe targets and a symlinked skill directory are rejected before network access", async t => {
  const f = await fixture(t);
  await assert.rejects(update(f.check.slice(0,-1).concat("other.mjs"),f.get),/absolute/);
  await assert.rejects(update(["--apply"],f.get),/commit/);
  const other = join(f.directory,"other");
  await mkdir(other);
  await rm(join(f.root,"agents"),{recursive:true});
  await symlink(other,join(f.root,"agents"),process.platform === "win32" ? "junction" : "dir");
  assert.equal((await lstat(join(f.root,"agents"))).isSymbolicLink(), true);
  await assert.rejects(update(f.apply,f.get),/Unsafe directory/);
  assert.equal(f.requested.length,0);
});
