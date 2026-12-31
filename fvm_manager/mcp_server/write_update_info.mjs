import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";

// Only the executable and its API contract require bundling. The guides are
// pinned to the same Git tree by the updater and can be published on their own.
async function digest(path) {
  const bytes = await readFile(new URL(path, import.meta.url));
  return createHash("sha256").update(bytes).digest("hex");
}

const info = {
  format: 1,
  apiVersion: 3,
  toolsSha256: await digest("../codex_skills/flutter-manager-mcp/references/tools.json"),
  serverSha256: await digest("./dist/flutter-manager-mcp.mjs"),
};
await writeFile(new URL("./update.json", import.meta.url), JSON.stringify(info, null, 2) + "\n");
