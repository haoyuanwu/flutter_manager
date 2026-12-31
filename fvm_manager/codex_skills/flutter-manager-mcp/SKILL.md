---
name: flutter-manager-mcp
description: 通过本机 Flutter Manager MCP 管理 Flutter、FVM 和原生 Android 项目。用于接入排障、检查或在线更新 MCP Server 和 Skill、SDK 与设备管理、运行和热重载、控制台诊断、按项目配置构建与打包、签名安装、上传到蒲公英或 fir.im、Bugly 符号上传、商店只读查询和连接 Flutter AI Whisper。Use for Flutter Manager updates, builds, artifact distribution and runtime debugging.
---

# Flutter Manager MCP

## 接入与定位

1. 优先使用当前客户端已加载的 `flutter_manager_*` 工具。连接或能力不明确时，先调用 `flutter_manager_get_capabilities`，核对 `apiVersion` 为 3，再看 `commands`、`actions`、`operationCommands` 和 `packaging`。仅配置接入时只做只读验证。
2. 项目操作先用 `list_projects` 按路径、别名或标签定位。多个候选时先确认。在支持 `projectPath` 的项目工具中传入选定项目的 `path` 绝对路径。独立分发和商店账号另有范围规则。
3. 客户端工具缺失时，先查客户端工具发现功能。如需本机 HTTP 备用方式，按下方脚本查询。客户端和 App 版本不匹配时，说明实际可用能力和需要更新的组件，不能通过旧接口绕过限制。
4. 根据任务选读[命令选择与验证](references/command-guide.md)、[完整接口](references/full-api.md)或 [Flutter AI Whisper](references/flutter-ai-whisper.md)。下文省略 `flutter_manager_` 前缀。工具、分组动作和参数分别核对当前客户端、App 的 `commands` / `actions` 与 [tools.json](references/tools.json)。只传该工具声明的字段，不把查询结果整份传回。

## 在线更新

仅当用户要求检查或更新 Flutter Manager 的 Skill 或 MCP Server 时操作。普通项目任务不联网检查。维护范围限当前客户端已安装的配套文件，不改项目、配置和凭据。更新器使用 Node.js 18+，只访问 GitHub 的 `haoyuanwu/flutter_manager` 仓库 `main`，不需要本机连接 Token。

1. 定位当前客户端实际加载的 Skill 和 stdio 配置中的 Server 绝对路径。`get_mcp_status` 展示的是 App 记录的路径，可能与客户端不同。核对 `get_capabilities` 的 API v3、客户端工具名和参数与本地 [tools.json](references/tools.json) 一致。若多份配置无法确定，先询问。不要输出 Token。
2. 在已安装的 Skill 目录执行下方检查。只更新 Skill 时省略 `--server` 和路径。只更新 Server 时保留 `--server` 并追加 `--only-server`。两条命令必须使用相同范围。

```sh
node scripts/update_flutter_manager.mjs --check --server "<已配置的 flutter-manager-mcp.mjs 绝对路径>"
node scripts/update_flutter_manager.mjs --apply --commit "<检查返回的完整 commit>" --server "<同一绝对路径>"
```

3. 只要求检查时执行第一条即停止，报告 `status`、`commit` 和 `files`。`current` 无需写入。明确要求更新且为 `available` 时才执行第二条。更新器校验同一提交、工具清单和 Server SHA-256，备份将替换的文件后原路径更新。主分支变化需重新检查。网络、校验或兼容性失败时保留原版本，不从其他地址下载，不用旧包覆盖。接口变化时需先升级配套 App。
4. `updated` 后记录 `backup`，重读已安装的指南，按客户端支持的方式刷新 Skill 和受影响的 MCP 服务。使用重新加载后的 `flutter_manager_get_capabilities` 核对 `apiVersion` 为 3、`commands` 和客户端工具名、输入结构与 `references/tools.json` 一致，再调用 `flutter_manager_list_projects` 只读验证。报告提交、变更、备份和验证结果。客户端无法热重载时明确说明需重启客户端或新开会话及待验证项。不要用 HTTP 健康检查代替客户端验证。

旧 Skill 缺少更新器时，用支持在线更新的 App 的 `export_mcp_bundle` 导出到独立目录，按原操作 ID 查询到成功。仅当 `result.source` 为 `github` 且工具清单一致时，在导出的 Skill 目录执行上面两条命令，并都追加 `--skill-dir "<原 Skill 绝对路径>"`。没有可信更新器时先通过新版 App 安装。若重载后出现错误，保留备份并停止项目操作。恢复时按用户要求将备份中对应的 `.bak` 文件放回原路径，再重载并验证。

## 运行和验证

- 先查 `get_runtime_status` 或 `list_running_projects`，已有合适会话时复用。首次运行先用 `list_devices` 展示设备，让用户选择，即使只有一台也不代选。用户已明确指定的设备可直接使用，后续保持同一设备，不重复询问。设备离线时先说明情况，不能自行换设备。运行传 `deviceId`，必要时传 `runMode` 和单个 `flavor`。
- Flutter Debug 普通 Dart 改动优先 `hot_reload`。初始化或状态需要重置时用 `hot_restart`。原生改动、插件注册与启动参数变化用 `rerun`。原生 Android 不支持 Dart 热更新和 Pub。多任务用 `taskId` 指定，查看日志用对应 `tabId`。
- 用 `get_runtime_status` 返回的 `cursor`、`logLength` 调 `wait_for_runtime_change`，分别传 `afterCursor`、`afterLogLength`。保持项目和标签不变，每次更新游标。超时只说明本次未观察到变化。热重载、启动、实际页面验收分别说明。
- 仅在用户要求时运行、打包、签名、安装、上传或停止任务。不要为了验证接入重启现有进程。需要新增生产依赖时先向用户确认。

## 构建与分发

- 要求打包时先读[构建与打包](references/command-guide.md#构建与打包)。`build` 复用项目「构建与打包 → 开始构建」。先查 `get_project_config`，沿用页面选项时只传 `projectPath`。显式选项会写回项目。MCP 跳过清理和自动上传。跟踪操作、构建控制台、历史和本次实际产物。
- 要求上传时先读[分发上传](references/command-guide.md#分发上传)。构建产物中心的 APK/IPA 用 `upload_pgyer` 或 `upload_fir`。独立 APK 用 `upload_local_apk`。先核对文件、渠道和账号，按原操作 ID 跟踪到终态。Bugly 符号另用 `upload_bugly`。
- 只要求构建就停在产物核验。只要求上传已有包就复用指定文件。明确要求构建并分发时，构建成功并确认本次产物后再上传。单纯查看进度、排障或询问流程只做查询。

## 任务与权限

- 收到 `accepted: true` 保存 `operationId`，轮询 `get_operation` 到 `success`、`failed` 或 `cancelled`。检查 `result`、`error` 和分项错误。一次只提交一个写操作。用户要求取消时，支持的任务可用 `cancel_operation` 和原 ID 取消，仍需核实终态。断线时查 `list_operations` 和平台状态，切勿自动重发上传。
- 商店只读。可以查询线上版本、审核状态、草稿和历史，不上传商店包，不提交、发布、撤回或修改草稿。蒲公英、fir.im 和 Bugly 仅按用户明确要求使用已保存的账号。
- MCP 项目操作禁止删除、清理、覆盖已有文件、写入或重置凭据、执行自定义脚本。不得通过旧工具、终端或 HTTP 规避。密钥、密码、Token 和带认证的 VM Service URL 不写入 Skill、记录或答复。凭据未配置或待授权时，由用户在 App 内处理。

## 本机 HTTP 备用方式

在 Skill 目录下用 Python 3.9+。脚本默认连接 `127.0.0.1:17891`，复用有效配置中的 `FLUTTER_MANAGER_HOST`、`FLUTTER_MANAGER_PORT`、`FLUTTER_MANAGER_TOKEN`。不要把 Token 放入命令行。401 先复核当前配置和请求环境。HTTP 可用只证明本机接口可达，客户端接入要用其实际加载的工具验证。

```sh
python3 scripts/call_flutter_manager.py --list-tools
python3 scripts/call_flutter_manager.py --describe query_store_versions
python3 scripts/call_flutter_manager.py get_capabilities
python3 scripts/call_flutter_manager.py list_projects --args-json '{"type":"flutter"}'
python3 scripts/call_flutter_manager.py dependencies --project "/path/to/project" --wait
```

`--list-tools` 和 `--describe` 可离线使用。复杂参数使用 `--args-file` 读取 UTF-8 JSON 对象。`--wait` 对指定工具发一次请求，拿到操作 ID 后只轮询该操作，默认最多 600 秒，可用 `--wait-seconds` 调整。超时后用 `get_operation --operation-id ID --wait` 继续查询，避免重发原命令。
