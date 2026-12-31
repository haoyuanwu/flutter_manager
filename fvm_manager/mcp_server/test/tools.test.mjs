import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import http from "node:http";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { tools as compiled } from "../dist/extended_tools.js";

const catalog = JSON.parse(await readFile(
  new URL("../../codex_skills/flutter-manager-mcp/references/tools.json", import.meta.url), "utf8"));
const guide = await readFile(new URL("../../codex_skills/flutter-manager-mcp/references/full-api.md", import.meta.url), "utf8");

async function fixture(t) {
  const requests = [];
  const caps = { ok: true, apiVersion: 3, commands: Object.keys(catalog) };
  const bridge = http.createServer(async (req, res) => {
    let body = "";
    for await (const part of req) body += part;
    requests.push({ path: req.url, authorization: req.headers.authorization, args: JSON.parse(body) });
    res.setHeader("Content-Type", "application/json");
    const reply = req.url === "/tools/get_capabilities" ? caps :
      req.url === "/tools/get_log_history" ? {ok: false, error: "App rejected request"} :
      {ok: true, accepted: true, operationId: "mcp-1", status: "running"};
    res.end(JSON.stringify(reply));
  });
  await new Promise(resolve => bridge.listen(0, "127.0.0.1", resolve));
  const client = new Client({name: "api-test", version: "1"}, {capabilities: {}});
  t.after(async () => {
    await client.close();
    await new Promise(resolve => bridge.close(resolve));
  });
  await client.connect(new StdioClientTransport({
    command: process.execPath,
    args: [fileURLToPath(new URL("../dist/flutter-manager-mcp.mjs", import.meta.url))],
    env: {...process.env, FLUTTER_MANAGER_HOST: "127.0.0.1", FLUTTER_MANAGER_PORT: String(bridge.address().port), FLUTTER_MANAGER_TOKEN: "test-token"},
  }));
  const call = (tool, args = {}) => client.callTool({name:"flutter_manager_" + tool, arguments:args});
  return {requests, client, call, caps};
}

test("bundle, TypeScript output, App asset and Skill agree on every schema", async t => {
  const {client} = await fixture(t);
  const {tools} = await client.listTools();
  assert.equal(new Set(tools.map(t => t.name)).size, tools.length);
  assert.deepEqual(tools, compiled.map(t => JSON.parse(JSON.stringify(t))));
  assert.equal(tools.length, Object.keys(catalog).length);
  for (const tool of tools) {
    const name = tool.name.slice("flutter_manager_".length);
    assert.equal(tool.name, "flutter_manager_" + name);
    assert.deepEqual(tool.inputSchema, catalog[name]);
    assert.equal(tool.inputSchema.additionalProperties, false);
    assert.ok(guide.includes("`" + name + "`"), name);
  }
  for (const name of ["query_store_versions", "get_store_profiles", "dependencies", "get_environment",
      "parse_log", "list_store_drafts", "scan_store_artifacts", "get_oppo_task"]) {
    assert.equal(tools.find(t => t.name === "flutter_manager_" + name).annotations.readOnlyHint, true);
  }
});

test("Skill examples pass through the stdio server with the documented arguments", async t => {
  const guide = await readFile(new URL("../../codex_skills/flutter-manager-mcp/references/command-guide.md", import.meta.url), "utf8");
  const {call, requests} = await fixture(t);
  const examples = guide.matchAll(/\|\s*`(\w+)`\s*\|\s*`(\{[^`\n]*\})`\s*\|/g);
  const covered = new Set();
  for (const [, name, json] of examples) {
    const args = JSON.parse(json);
    await call(name, args);
    assert.equal(requests.at(-1).path, "/tools/" + name);
    assert.deepEqual(requests.at(-1).args, args, name);
    covered.add(name);
  }
  for (const name of ["build", "upload_pgyer", "upload_fir", "upload_local_apk", "get_operation", "cancel_upload"]) {
    assert.ok(covered.has(name), "Missing callable Skill example for " + name);
  }
});

test("authenticated bridge forwards approved read, build, runtime and distribution arguments", async t => {
  const {call, requests} = await fixture(t);
  for (const [name, args] of [
    ["build", {projectPath:"/demo", target:"apk", mode:"release", flavors:["prod"], cleanBeforeBuild:false}],
    ["upload_fir", {projectPath:"/demo", filePath:"/demo/app.apk"}],
    ["get_store_profiles", {}],
    ["query_store_versions", {store:"huawei", packageName:"test.demo", versionCode:3, kind:"online"}],
    ["configure_project", {deviceId:null, runMode:"debug", fir:{appName:"demo"}}],
    ["run", {deviceId:"phone", runMode:"release", openConsole:false}],
    ["hot_reload", {projectPath:"/demo", taskId:"run::demo"}],
    ["sign_apks", {files:[{filePath:"/tmp/demo.apk", outputName:"demo"}]}],
    ["upload_local_apk", {channel:"fir", filePath:"/demo/app.apk", accountProjectPath:"/demo"}],
    ["cancel_upload", {operationId:"mcp-1"}],
    ["search_console", {query:"error", tabId:"run::demo"}],
  ]) {
    const result = await call(name, args);
    assert.equal(JSON.parse(result.content[0].text).status, "running");
    assert.deepEqual(requests.at(-1), {path:"/tools/" + name, authorization:"Bearer test-token", args});
  }
  assert.ok(requests.every(r => r.authorization === "Bearer test-token"));
});

test("retired operations, credentials and invalid nested inputs never reach the bridge", async t => {
  const {call, requests} = await fixture(t);
  for (const [name, args] of [
    ["clean"], ["custom_workflow"], ["update_version"], ["submit_store"], ["nonexistent"],
    ["build", {cleanBeforeBuild:true}], ["project_action", {action:"remove"}],
    ["sdk_action", {action:"clear_unused_cache"}], ["console_action", {action:"clear"}],
    ["settings", {globalFirApiToken:"new"}], ["configure_project", {pgyer:{apiKey:"new"}}],
    ["configure_project", {bugly:{jarPath:"/tmp/script.jar"}}],
    ["dependencies", {removals:["example"]}], ["sign_apk", {filePath:"a.apk", replaceSource:true}],
    ["sign_apks", {files:[{filePath:"a.apk", password:"hidden"}]}],
    ["query_store_versions", {store:"oppo"}], ["list_store_drafts", {store:"vivo", packageName:"test.app"}],
    ["read_console", {tailChars:20001}], ["run", {mode:"release"}],
  ]) await assert.rejects(call(name, args), undefined, name);
  assert.deepEqual(requests, []);
});

test("API errors and a downgraded Manager cannot masquerade as successful operations", async t => {
  const {call, requests, caps} = await fixture(t);
  await assert.rejects(call("get_log_history"), /App rejected request/);
  caps.apiVersion = 2;
  await assert.rejects(call("build"), /API v3/);
  caps.apiVersion = 3;
  caps.commands = [];
  await assert.rejects(call("run", {deviceId:"phone"}), /API v3/);
  assert.deepEqual(requests.map(r => r.path), ["/tools/get_log_history", "/tools/get_capabilities", "/tools/get_capabilities"]);
});
