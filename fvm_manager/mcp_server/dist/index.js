import { tools } from "./extended_tools.js";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { AjvJsonSchemaValidator } from "@modelcontextprotocol/sdk/validation/ajv";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
const port = Number(process.env.FLUTTER_MANAGER_PORT ?? "17891");
const host = process.env.FLUTTER_MANAGER_HOST ?? "127.0.0.1";
const token = process.env.FLUTTER_MANAGER_TOKEN ?? "";
if (!["127.0.0.1", "localhost"].includes(host) || !Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error("Flutter Manager requires a valid localhost port");
}
const baseUrl = `http://${host}:${port}`;
const validator = new AjvJsonSchemaValidator();
const handlers = new Map(tools.map(tool => [tool.name, {
        route: tool.name.slice("flutter_manager_".length),
        readOnly: tool.annotations?.readOnlyHint === true,
        validate: validator.getValidator(tool.inputSchema),
    }]));
const server = new Server({ name: "flutter-manager-mcp", version: "0.1.0" }, { capabilities: { tools: {} } });
async function callApp(route, args) {
    const response = await fetch(`${baseUrl}/tools/${route}`, {
        method: "POST",
        redirect: "error",
        headers: {
            "content-type": "application/json",
            ...(token ? { authorization: `Bearer ${token}` } : {}),
        },
        body: JSON.stringify(args),
    });
    const data = await response.json();
    if (!response.ok || data?.ok !== true) {
        throw new Error(String(data?.error ?? `Flutter Manager HTTP ${response.status}`));
    }
    return data;
}
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools }));
server.setRequestHandler(CallToolRequestSchema, async (request) => {
    const handler = handlers.get(request.params.name);
    if (!handler)
        throw new Error(`Unknown tool: ${request.params.name}`);
    const args = request.params.arguments ?? {};
    const check = handler.validate(args);
    if (!check.valid)
        throw new Error(`Invalid tool arguments: ${check.errorMessage}`);
    if (!handler.readOnly) {
        // The desktop app can restart independently of this stdio process. Older
        // builds can ignore arguments and still run a saved cleanup or upload.
        const caps = await callApp("get_capabilities", {});
        if (caps.apiVersion !== 3 || !Array.isArray(caps.commands) || !caps.commands.includes(handler.route)) {
            throw new Error("Flutter Manager API v3 required for this operation. Update the App and reconnect.");
        }
    }
    const data = await callApp(handler.route, args);
    return { content: [{ type: "text", text: JSON.stringify(data, null, 2) }] };
});
await server.connect(new StdioServerTransport());
