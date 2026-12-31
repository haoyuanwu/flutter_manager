import { writeFile } from "node:fs/promises";
import { tools } from "./dist/extended_tools.js";

const entries = tools.map(t => {
  const key = t.name.slice("flutter_manager_".length);
  return '  ' + JSON.stringify(key) + ': ' + JSON.stringify(t.inputSchema);
});
if (new Set(tools.map(t => t.name)).size !== tools.length) throw Error("Duplicate MCP tool");
const file = new URL("../codex_skills/flutter-manager-mcp/references/tools.json", import.meta.url);
await writeFile(file, "{\n" + entries.join(",\n") + "\n}\n");
