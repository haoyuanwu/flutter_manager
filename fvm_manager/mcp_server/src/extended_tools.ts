import type { Tool } from "@modelcontextprotocol/sdk/types.js";

// Shared by tools/list, the App's HTTP boundary and the portable Skill.
// Keep the schema vocabulary in sync with McpCatalog.validate.
type Fields = Record<string, object>;
const str = { type: "string" };
const flag = { type: "boolean" };
const choice = (...values: string[]) => ({ ...str, enum: values });
const int = (minimum: number, maximum?: number) => ({ type: "integer", minimum, maximum });
const array = (items: object) => ({ type: "array", items });
function object(properties: Fields, required: string[] = []) {
  return { type: "object" as const, properties, required, additionalProperties: false };
}
function tool(name: string, description: string, properties: Fields = {}, required: string[] = [], readOnly = false): Tool {
  return {
    name: "flutter_manager_" + name,
    description,
    inputSchema: object(properties, required),
    annotations: { readOnlyHint: readOnly },
  };
}
const read = (name: string, description: string, properties?: Fields, required?: string[]) =>
  tool(name, description, properties, required, true);

const projectPath = { ...str, description: "Absolute managed project path. Defaults to the selection unless specified." };
const project = { projectPath };
const page = { offset: int(0), limit: int(1, 100) };
const file = { filePath: str };
const task = { ...project, taskId: str };
const consoleTab = { ...project, tabId: str };
const cursor = { afterCursor: int(0), afterLogLength: int(0) };
const tail = { ...consoleTab, tailChars: int(0, 20000) };
const account = {
  projectPath: { ...str, description: "Explicit managed project credential scope. Omit for the shared account, regardless of UI selection." },
};
const store = choice("huawei", "honor", "oppo", "vivo", "xiaomi", "tencent");
const packageName = str;
const versionCode = int(1);
const operation = { operationId: str };
const runMode = choice("debug", "release");
const runOptions = {
  ...project,
  deviceId: { ...str, description: "Required on first run. Use the device the user chose, even if only one is connected." },
  flavor: { ...str, description: "One run flavor. Native Android keeps build flavors separate." },
  runMode,
  openConsole: flag,
};

const buildOptions = {
  ...project,
  target: choice("apk", "appbundle", "ios", "macos", "windows"),
  mode: choice("debug", "profile", "release"),
  flavors: array(str),
  androidTargetPlatform: str,
  cleanBeforeBuild: { type: "boolean", enum: [false], description: "Cleanup is unavailable. Only false is accepted." },
};
const signing = { outputDirectory: str, outputNamePrefix: str, outputNameSuffix: str };
const installType = choice("public", "password", "invite");

export const tools: Tool[] = [
  read("get_capabilities", "List App commands, allowed actions, platform and API version."),
  read("get_operation", "Read progress or terminal result of an accepted operation.", operation, ["operationId"]),
  tool("cancel_operation", "Cancel an active MCP build, project creation, SDK download or Pgyer/fir.im upload by operationId. Check get_operation until terminal. Preserves generated files.", operation, ["operationId"]),
  read("list_operations", "List recent operations in this App process, including failures and cancellations."),
  read("get_mcp_status", "Read local listener status, App version, server and Skill paths. No authentication values."),
  tool("export_mcp_bundle", "Prepare the bundled stdio server and matching Skill together in an existing directory. No credentials or client configuration, no file replacement.", { parentDirectory: str }, ["parentDirectory"]),
  read("get_settings", "Read appearance, console options, installer path, signing preferences and distribution readiness."),
  read("get_environment", "Read FVM, global and actual Flutter versions, installations, cache, mirrors, updates and download progress."),
  read("get_system_path", "Read the system PATH entries used by the environment guide."),
  read("list_releases", "Filter Flutter releases by channel, version substring and installation status. Page size defaults to 50.",
    { ...page, channel: choice("stable", "beta", "dev"), query: str, installed: flag }),
  read("list_projects", "List managed Flutter and native Android projects, including devices, tags, SDKs and flavors. Use inspect_project for the on-disk version.",
    { query: str, tag: str, type: choice("flutter", "android") }),
  read("get_current_project", "Read the currently selected project."),
  read("get_project_config", "Read saved project options and session run mode. Credential values are unavailable.", project),
  read("inspect_project", "Inspect an existing Flutter or native Gradle directory without adding or selecting it. Read version, package id, module and icon.",
    { projectPath: str }, ["projectPath"]),
  read("inspect_startup_lock", "Inspect owners of a managed Flutter SDK startup lock without stopping any process.", project),
  read("search_packages", "Search pub packages and read version, description and download counts.", { query: str }, ["query"]),
  read("list_android_devices", "List ADB devices, model and authorization/online state."),
  read("list_console_tabs", "List console tabs, device, mode and log lengths. Omit projectPath for all tabs.", project),
  read("read_console", "Read an individual tab or combined project log and active task IDs. Supports cursor-based deltas.", { ...tail, ...cursor }),
  read("search_console", "Find case-insensitive text with surrounding context, optionally within one tab.", { ...consoleTab, query: str, ...page }, ["query"]),
  read("get_runtime_status", "Read run state, device tasks, VM service, cursor and a log tail.", tail),
  read("list_running_projects", "List projects with active commands."),
  read("wait_for_runtime_change", "Wait for a change and return incremental log and task state for the same project and tab.",
    { ...tail, ...cursor, timeoutMs: int(1000, 30000) }),
  read("get_log_history", "List paths in the App's log viewer history."),
  read("parse_log", "Parse a selected .log or .txt file, optionally decrypt, search and page through entries. Poll get_operation.",
    { ...file, isEncrypted: flag, query: str, offset: int(0), limit: int(1, 1000) }, ["filePath"]),
  read("scan_artifacts", "List build artifacts including duplicate copies, or request every file with deduplicate=false.",
    { ...project, deduplicate: flag, query: str, type: choice("apk","aab","ipa","hap","dmg","pkg","msix","exe","zip"), platform: str }),
  read("inspect_artifact", "Read a local distribution package's metadata and SHA-256. Poll get_operation.", file, ["filePath"]),
  read("build_history", "Read recorded sessions and artifacts for this project.", project),
  read("get_apk_info", "Inspect a local APK's name, package, version, channels, size and availability of metadata.", file, ["filePath"]),
  read("get_signing_config", "Read signing paths, alias, naming preferences and task state. Passwords and their history are excluded."),
  read("get_distribution_accounts", "List availability of global and project accounts for Pgyer and fir.im."),
  read("get_upload_status", "Read transfer progress, file receipt phase and download URLs for project and standalone uploads."),
  read("get_store_profiles", "Read the six stores' configuration or pending authorization status silently. No account fallback.", account),
  read("scan_store_artifacts", "Scan all project release APKs by version and store without deduplication. Poll get_operation.", project, ["projectPath"]),
  read("get_store_record", "Read local notes and receipts for a project and version. For a manual APK omit projectPath and pass packageName.",
    { projectPath: str, versionName: str, packageName }, ["versionName"]),
  read("query_store_versions", "Query one store's live online and/or review status. Default both. Poll get_operation. Check errors for partial results.",
    { ...account, store, packageName, versionCode, kind: choice("online", "review", "both") }, ["store", "packageName"]),
  read("store_upload_history", "Read the account's local APK history. Optional package and SHA-256 filters. No upload handles.",
    { ...account, store, packageName, sha256: str, ...page }, ["store"]),
  read("list_store_drafts", "Read Huawei or Honor draft package metadata. Poll get_operation.",
    { ...account, store: choice("huawei","honor"), packageName }, ["store", "packageName"]),
  read("get_oppo_task", "Refresh an existing OPPO publishing task by package and version code. Poll get_operation.",
    { ...account, packageName, versionCode }, ["packageName", "versionCode"]),
  read("list_browsers", "List installed browsers supported by the store website menu."),
  tool("distribution_action", "Open App Store Connect, Play Console, Pgyer/fir.im account pages or Transporter without submitting. Transporter accepts an optional IPA or PKG.", {
    action: choice("app_store_connect", "google_play", "pgyer_settings", "fir_settings", "transporter"), ...file,
  }, ["action"]),
  tool("open_store_website", "Open a store's official site with the default or a listed browser.",
    { store, browserPath: str }, ["store"]),
  tool("select_project", "Select a managed project.", project, ["projectPath"]),
  tool("list_devices", "Select the given project and list compatible devices, selection and loading state.", project),
  tool("run", "Run Flutter or native Android on the user-selected device. Verify with get_runtime_status.", runOptions),
  tool("rerun", "Restart the run for the target project and device, preserving other sessions.", runOptions),
  tool("hot_reload", "Send a hot reload to an active Flutter Debug task.", task),
  tool("hot_restart", "Restart Dart state in an active Flutter Debug task.", task),
  tool("stop", "Stop one specific project task. Specify taskId when several are running.", task),
  tool("pub_get", "Run flutter pub get for a Flutter project.", project),
  tool("devtools", "Open DevTools for a running Flutter Debug task with a VM service.", task),
  tool("install_apk", "Install an explicit APK on the user's chosen online Android device.",
    { ...file, deviceId: str }, ["filePath", "deviceId"]),
  tool("upload_pgyer", "Distribute an explicit APK/IPA using saved project settings only on user request. Poll get_operation.",
    { ...project, ...file }, ["filePath"]),
  tool("upload_fir", "Distribute an explicit APK/IPA to fir.im using project settings only on user request. Poll get_operation.",
    { ...project, ...file }, ["filePath"]),
  tool("upload_bugly", "Send existing Bugly symbols for a named flavor on user request.", { ...project, flavor: str }, ["flavor"]),
  tool("cancel_upload", "Cancel only the identified MCP transfer. After file receipt this only stops waiting for the result.", operation, ["operationId"]),
  tool("file_action", "Open a project, build folder, IDE or reveal a file.",
    { ...project, ...file, action: choice("project_folder","build_folder","apk_folder","vscode","android_studio","android_project","ios_project","macos_project","windows_project","reveal") }, ["action"]),
  tool("environment_action", "Run diagnostics, test or select an App mirror.", {
    action: choice("set_mirror","test_mirror","test_all","fastest_mirror","diagnose"), mirrorId: str,
  }, ["action"]),
  tool("build", "Build Flutter or native Android using explicit or saved options. Skips cleanup and automatic symbol uploads. Poll get_operation.", buildOptions),
  tool("configure_project", "Configure ordinary build, run and distribution preferences. Native Android uses runFlavor independently of flavors. Poll get_operation.", {
    ...buildOptions, deviceId: { type: ["string", "null"] }, runMode, runFlavor: str,
    pgyer: object({ installType, updateDescription: str }),
    fir: object({ appName: str, bundleId: str, changelog: str }),
    bugly: object({ bundleId: str, version: str, buildNo: str }),
  }),
  tool("project_action", "Register an existing project, refresh metadata, relocate a missing project, rename, tag or refresh Bugly metadata.", {
    ...project, action: choice("add", "refresh", "relocate", "rename", "tags", "add_tag", "refresh_bugly"),
    newPath: str, alias: str, tag: str, tags: array(str),
  }, ["action"]),
  tool("sdk_action", "Manage Flutter SDK installations, FVM location, update notices and SDK directories. Use the installed SDK directory name for set_global and open_sdk.", {
    action: choice("refresh", "refresh_releases", "install_fvm", "update_fvm", "use_local_fvm", "install", "set_global", "cache_size", "open_fvm", "open_global", "open_sdk", "ignore_fvm_update", "ignore_flutter_update", "cancel_download"),
    version: str, path: str,
  }, ["action"]),
  tool("create_project", "Create and register a Flutter project in a new directory. Only installed SDK paths are accepted. Obtain approval for production dependencies. Poll get_operation.", {
    name: str, parentDirectory: str, directoryName: str, organization: str,
    alias: str, description: str, version: str, buildNumber: str, pinSdk: flag,
    sdkDirectory: str, sdkVersion: str, pubGet: flag, offline: flag,
    platforms: array(choice("android","ios","web","macos","windows","linux","darwin")),
    template: choice("app","module","package","plugin","packageFfi","pluginFfi"),
    androidLanguage: choice("java","kotlin"), starter: choice("standard","empty","sample"), sampleId: str,
    dependencies: array(object({ name: str, constraint: str, development: flag }, ["name","constraint"])),
  }, ["name","parentDirectory","directoryName"]),
  read("dependencies", "Read a Flutter project's dependency names, sections and constraints. Poll get_operation.", project),
  tool("console_action", "Open the project console or open/select a tab that belongs to the project.",
    { ...consoleTab, action: choice("open","open_tab","select") }, ["action"]),
  tool("settings", "Update ordinary App console and appearance preferences. Poll get_operation.", {
    autoOpenConsoleWindow: flag, showMainWindowConsole: flag, showConsoleQuickCommands: flag, buildOpensConsoleWindow: flag,
    themeMode: choice("system","light","dark"), innoCompilerPath: str,
  }),
  tool("package_macos", "Generate new DMGs from an existing macOS Release app without replacing files. Poll get_operation.",
    { ...project, architectures: array(choice("arm64","x86_64")) }, ["architectures"]),
  tool("package_windows", "Generate a new Inno Setup installer from a Windows Release build in its own directory. Poll get_operation.",
    { ...project, innoCompilerPath: str }),
  read("signing_info", "Read public certificate fingerprints and validity from APK or keystore. The saved passphrase can only be used with the matching saved keystore. Poll get_operation.",
    { ...file, useSavedPassphrase: flag }, ["filePath"]),
  tool("sign_apk", "Sign a local APK to a new output using saved signing credentials. Keep the original. Poll get_operation.",
    { ...file, ...signing, outputName: str }, ["filePath"]),
  tool("sign_apks", "Batch sign explicit APKs using saved credentials. Each output gets a unique name. Poll get_operation and inspect each result.",
    { ...signing, files: array(object({ ...file, outputName: str }, ["filePath"])) }, ["files"]),
  tool("upload_local_apk", "On explicit user request, distribute a standalone APK using a global or named project account. Never selects or updates a project. Password mode requires a saved project install password. Poll get_operation.", {
    ...file, channel: choice("pgyer","fir"), accountProjectPath: str, appName: str, notes: str, installType,
  }, ["filePath","channel"]),
];
