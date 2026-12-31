---
name: flutter-manager-mcp
description: 通过本机 Flutter Manager MCP 管理 Flutter、FVM 和原生 Android 项目。适用于在 Codex、MiMo 等客户端接入或排查 Flutter Manager，查询项目、设备、SDK、控制台与商店状态，运行、热重载、构建、签名、安装和分发，以及连接 Flutter AI Whisper。Use for Flutter Manager project and device operations, builds, distribution, and read-only store queries.
---

# Flutter Manager MCP

## 接入与定位

1. 优先使用当前客户端已加载的 `flutter_manager_*` 工具。连接或能力不明确时，先调用 `flutter_manager_get_capabilities`，核对 `apiVersion` 为 3，再看 `commands`、`actions`、`operationCommands` 和 `packaging`。仅配置接入时只做只读验证。
2. 用 `list_projects` 按路径、别名或标签定位项目。多个候选时先确认。后续传返回的绝对路径 `projectPath`，避免依赖窗口当前选择。独立分发和商店账号另有范围规则。
3. 客户端工具缺失时，先查客户端工具发现功能。如需本机 HTTP 备用方式，按下方脚本查询。客户端和 App 版本不匹配时，说明实际可用能力并更新配套 Server 和 Skill，不能通过旧接口绕过限制。
4. 根据任务选读[运行命令指南](references/command-guide.md)、[完整接口与工作流](references/full-api.md)或 [Flutter AI Whisper](references/flutter-ai-whisper.md)。参数以 [tools.json](references/tools.json) 中对应工具的结构为准。下文使用省略 `flutter_manager_` 的短名。

## 运行和验证

- 先查 `get_runtime_status` 或 `list_running_projects`，已有合适会话时复用。首次运行先用 `list_devices` 展示设备，让用户选择，即使只有一台也不代选。用户已明确指定的设备可直接使用，后续保持同一设备，不重复询问。设备离线时先说明情况，不能自行换设备。运行传 `deviceId`，必要时传 `runMode` 和单个 `flavor`。
- Flutter Debug 普通 Dart 改动优先 `hot_reload`。初始化或状态需要重置时用 `hot_restart`。原生改动、插件注册与启动参数变化用 `rerun`。原生 Android 不支持 Dart 热更新和 Pub。多任务用 `taskId` 指定，查看日志用对应 `tabId`。
- 用 `get_runtime_status` 返回的 `cursor`、`logLength` 调 `wait_for_runtime_change`，分别传 `afterCursor`、`afterLogLength`。保持项目和标签不变，每次更新游标。超时只说明本次未观察到变化。热重载、启动、实际页面验收分别说明。
- 仅在用户要求时运行、打包、签名、安装、上传或停止任务。不要为了验证接入重启现有进程。需要新增生产依赖时先向用户确认。

## 任务与权限

- 收到 `accepted: true` 保存 `operationId`，轮询 `get_operation` 到 `success`、`failed` 或 `cancelled`。检查 `result`、`error` 和分项错误。一次只提交一个写操作。用户要求取消时，支持的任务可用 `cancel_operation` 和原 ID 取消，仍需核实终态。断线时查 `list_operations` 和平台状态，切勿自动重发上传。
- 商店只读。可以查询线上版本、审核状态、草稿和历史，不上传商店包，不提交、发布、撤回或修改草稿。蒲公英、fir.im 和 Bugly 仅按用户明确要求使用已保存的账号。
- 禁止删除、清理、覆盖已有文件、写入或重置凭据、执行自定义脚本。不得通过旧工具、终端或 HTTP 规避。密钥、密码、Token 和带认证的 VM Service URL 不写入 Skill、记录或答复。凭据未配置或待授权时，由用户在 App 内处理。

## 本机 HTTP 备用方式

在 Skill 目录下用 Python 3.9+。脚本默认连接 `127.0.0.1:17891`，复用有效配置中的 `FLUTTER_MANAGER_HOST`、`FLUTTER_MANAGER_PORT`、`FLUTTER_MANAGER_TOKEN`。不要把 Token 放入命令行。401 先复核当前配置和请求环境。HTTP 可用只证明本机接口可达，客户端接入要用其实际加载的工具验证。

```sh
python3 scripts/call_flutter_manager.py --list-tools
python3 scripts/call_flutter_manager.py --describe query_store_versions
python3 scripts/call_flutter_manager.py get_capabilities
python3 scripts/call_flutter_manager.py list_projects --args-json '{"type":"flutter"}'
python3 scripts/call_flutter_manager.py dependencies --project "/path/to/project" --wait
```

`--list-tools` 和 `--describe` 可离线使用。复杂参数使用 `--args-file` 读取 UTF-8 JSON 对象。`--wait` 只轮询已有操作，默认最多 600 秒，可用 `--wait-seconds` 调整。超时后用 `get_operation --operation-id ID --wait` 继续查询。
