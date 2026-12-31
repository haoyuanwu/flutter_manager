// Standalone Node.js 18+ updater. This is deliberately not an MCP tool.
// It never accepts a remote URL, reads client secrets or executes downloaded code.
import { createHash } from "node:crypto";
import { existsSync, realpathSync } from "node:fs";
import {
  lstat, mkdir, mkdtemp, readFile, rename, rm, writeFile,
} from "node:fs/promises";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const repository = "haoyuanwu/flutter_manager";
const api = "https://api.github.com/repos/" + repository;
const infoPath = "fvm_manager/mcp_server/update.json";
const serverName = "flutter-manager-mcp.mjs";
const serverPath = "fvm_manager/mcp_server/dist/" + serverName;
const skillPath = "fvm_manager/codex_skills/flutter-manager-mcp/";
const toolsFile = "references/tools.json";
const skillFiles = [
  "SKILL.md", "agents/openai.yaml", "scripts/call_flutter_manager.py",
  "scripts/update_flutter_manager.mjs", "references/command-guide.md",
  "references/full-api.md", toolsFile, "references/flutter-ai-whisper.md",
];
const sha = /^[0-9a-f]{40}$/;
const isSkill = data => /^---\r?\nname:[ \t]+flutter-manager-mcp[ \t]*\r?\n/.test(data.toString());
const digest = data => createHash("sha256").update(data).digest("hex");
const blobId = data => createHash("sha1").update("blob " + data.length + "\0").update(data).digest("hex");

async function download(url, limit) {
  const response = await fetch(url, {
    headers: {
      "user-agent": "Flutter-Manager-MCP",
      accept: url.includes("/git/blobs/") ? "application/vnd.github.raw+json" : "application/json, */*",
    },
    redirect: "error",
    signal: AbortSignal.timeout(8000),
  });
  if (!response.ok || !response.body) throw new Error("GitHub HTTP " + response.status);
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > limit) throw new Error("GitHub response exceeds the permitted size");
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

async function githubSnapshot(get, expectedCommit) {
  const tree = JSON.parse(await get(api + "/git/trees/main?recursive=1", 4 * 1024 * 1024));
  if (!sha.test(tree.sha) || tree.truncated !== false || !Array.isArray(tree.tree)) {
    throw new Error("Invalid or incomplete GitHub main tree");
  }
  if (expectedCommit && tree.sha !== expectedCommit) {
    throw new Error("GitHub main changed. Check again before applying this update.");
  }
  const entries = new Map();
  for (const path of [infoPath, serverPath, ...skillFiles.map(name => skillPath + name)]) {
    const matches = tree.tree.filter(item => item.path === path);
    const item = matches[0];
    const limit = path === infoPath ? 4096 : path === serverPath ? 3 * 1024 * 1024 : 256 * 1024;
    if (matches.length !== 1 || item.type !== "blob" || !["100644", "100755"].includes(item.mode) ||
        !Number.isSafeInteger(item.size) || item.size < 1 || item.size > limit || !sha.test(item.sha)) {
      throw new Error("GitHub main has no compatible update for " + path + ". Keeping the installed version.");
    }
    entries.set(path, item);
  }
  async function read(path) {
    const item = entries.get(path);
    let data;
    try {
      data = await get("https://raw.githubusercontent.com/" + repository + "/" + tree.sha + "/" + path, item.size);
    } catch {
      data = await get(api + "/git/blobs/" + item.sha, item.size);
    }
    if (data.length !== item.size || blobId(data) !== item.sha) throw new Error("Git blob mismatch: " + path);
    return data;
  }
  const info = JSON.parse(await read(infoPath));
  if (info.format !== 1 || info.apiVersion !== 3 || !/^[0-9a-f]{64}$/.test(info.serverSha256)) {
    throw new Error("The update requires a compatible Flutter Manager app and updater.");
  }
  return {commit: tree.sha, info, entries, read};
}

async function regularFile(path) {
  const stat = await lstat(path).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (!stat) return null;
  if (!stat.isFile() || stat.isSymbolicLink()) throw new Error("Not a regular file: " + path);
  return {data: await readFile(path), mode: stat.mode & 0o777};
}

async function checkDirectory(path) {
  const stat = await lstat(path);
  if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error("Unsafe directory: " + path);
}

// Backup names never contain a second discoverable SKILL.md. Only files from
// the fixed allowlist are replaced, preserving client-specific or personal files.
async function replaceFiles(changes, backupParent) {
  const backup = await mkdtemp(join(backupParent, ".flutter-manager-backup-"));
  const staged = [];
  const replaced = [];
  try {
    for (const change of changes) {
      const {path, previous, bytes, name} = change;
      await checkDirectory(dirname(path));
      if (previous) {
        const file = join(backup, name + ".bak");
        await mkdir(dirname(file), {recursive: true});
        await writeFile(file, previous.data, {flag: "wx", mode: previous.mode});
      }
      const dir = await mkdtemp(join(dirname(path), ".mcp-stage-"));
      staged.push({dir, change});
      await writeFile(join(dir, "new"), bytes, {flag: "wx", mode: previous?.mode ?? 0o644});
    }
    for (const {dir, change} of staged) {
      const {path, previous} = change;
      await checkDirectory(dirname(path));
      const current = await regularFile(path);
      if (previous ? !current?.data.equals(previous.data) : current) {
        throw new Error("File changed while preparing the update: " + path);
      }
      await rename(join(dir, "new"), path);
      replaced.push({dir, change});
    }
  } catch (error) {
    const failed = [];
    for (const {dir, change: {path, previous, bytes}} of replaced.reverse()) {
      try {
        await checkDirectory(dirname(path));
        const current = await regularFile(path);
        if (!current?.data.equals(bytes)) {
          failed.push(path);
          continue;
        }
        if (previous) {
          await writeFile(join(dir, "original"), previous.data, {flag: "wx", mode: previous.mode});
          await rename(join(dir, "original"), path);
        } else {
          await rm(path);
        }
      } catch {
        failed.push(path);
      }
    }
    throw new Error(error.message + ". Backup: " + backup +
      (failed.length ? ". Restore from backup: " + failed.join(", ") : ""));
  } finally {
    for (const {dir} of staged) await rm(dir, {recursive: true, force: true}).catch(() => {});
  }
  return backup;
}

export async function update(args, get = download) {
  const {values} = parseArgs({args, options: {
    check: {type: "boolean"}, apply: {type: "boolean"},
    server: {type: "string"}, "only-server": {type: "boolean"},
    "skill-dir": {type: "string"}, commit: {type: "string"},
  }});
  if (Boolean(values.check) === Boolean(values.apply) ||
      (values.apply && !sha.test(values.commit ?? "")) || (values["only-server"] && !values.server)) {
    throw new Error("Use --check or --apply --commit <full SHA>, optionally --server <absolute path> [--only-server].");
  }
  const directory = values["skill-dir"] ?? fileURLToPath(new URL("../", import.meta.url));
  const server = values.server;
  const skill = resolve(directory);
  if (!isAbsolute(directory) || basename(skill) !== "flutter-manager-mcp") {
    throw new Error("Expected an absolute path to the installed flutter-manager-mcp skill.");
  }
  if (server !== undefined && (!isAbsolute(server) || basename(server) !== serverName)) {
    throw new Error("Specify the existing absolute flutter-manager-mcp.mjs path from the client configuration.");
  }
  await checkDirectory(skill);
  for (const folder of ["agents", "references", "scripts"]) await checkDirectory(join(skill, folder));
  const tools = await regularFile(join(skill, toolsFile));
  const entry = await regularFile(join(skill, "SKILL.md"));
  if (!tools || !entry || !isSkill(entry.data)) {
    throw new Error("Install the matching Flutter Manager skill before updating.");
  }
  const snapshot = await githubSnapshot(get, values.commit);
  if (snapshot.info.toolsSha256 !== digest(tools.data) ||
      snapshot.entries.get(skillPath + toolsFile).sha !== blobId(tools.data)) {
    throw new Error("Tool schemas differ. Update the Flutter Manager app and install its matching bundle first.");
  }
  const requested = values["only-server"] ? [] : skillFiles.map(name =>
    ({name, path: join(skill, name), remote: skillPath + name}));
  if (server) {
    await checkDirectory(dirname(server));
    requested.push({name: serverName, path: server, remote: serverPath});
  }
  const changes = [];
  for (const item of requested) {
    const previous = await regularFile(item.path);
    if (!previous && item.remote === serverPath) throw new Error("Configured MCP Server file not found.");
    if (previous && blobId(previous.data) === snapshot.entries.get(item.remote).sha) {
      if (item.remote === serverPath && digest(previous.data) !== snapshot.info.serverSha256) {
        throw new Error("Server SHA-256 mismatch");
      }
      continue;
    }
    changes.push({...item, previous});
  }
  const result = {
    source: "github", commit: snapshot.commit,
    status: changes.length ? "available" : "current",
    files: changes.map(change => change.name),
  };
  if (values.check || !changes.length) return result;
  await Promise.all(changes.map(async change => {
    change.bytes = await snapshot.read(change.remote);
    if (change.name === "SKILL.md" && !isSkill(change.bytes)) {
      throw new Error("Invalid Flutter Manager SKILL.md");
    }
    if (change.remote === serverPath && digest(change.bytes) !== snapshot.info.serverSha256) {
      throw new Error("Server SHA-256 mismatch");
    }
  }));
  const backup = await replaceFiles(changes, values["only-server"] ? dirname(server) : dirname(skill));
  return {...result, status: "updated", backup, reloadRequired: true};
}

if (process.argv[1] && existsSync(process.argv[1]) &&
    realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  update(process.argv.slice(2))
    .then(result => console.log(JSON.stringify(result)))
    .catch(error => {
      console.error(error.message);
      process.exitCode = 1;
    });
}
