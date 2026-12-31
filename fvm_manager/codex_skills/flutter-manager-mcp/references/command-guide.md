# 项目运行、构建与分发指南

按用户目标选择入口。查看项目或配置用 `list_projects`、`get_project_config`，查看已有包用 `build_history`、`scan_artifacts`。查状态无需启动任务。需要出包时看[构建与打包](#构建与打包)，需要发包时看[分发上传](#分发上传)。构建和分发无需选择运行设备。

检查或更新客户端 MCP Server、Skill 时按[在线更新](../SKILL.md#在线更新)操作。仅重载对应客户端组件，不调用项目的 `hot_reload`、`hot_restart` 或 `rerun`。无需选择设备、构建或上传。

## 运行与调试

先明确项目、设备和要验证的结果。只做接入配置、查日志或改文档时无需启动项目。运行前先看 `list_running_projects`、`get_runtime_status` 和 `list_console_tabs`。首次运行请用户选择 `list_devices` 返回的设备，即使只有一台也不自行选择。用户明确指定后复用该设备，优先真机，不能自动改用模拟器。

### 按改动选择命令

| 情况 | 命令 | 验证重点 |
| --- | --- | --- |
| Flutter Debug 会话中的布局、文案、颜色或普通 Dart 方法 | `hot_reload` | 保留运行时状态。回调改动需要再次触发 |
| `main()`、`initState()`、静态初始化、热重载被明确拒绝 | `hot_restart` | 会重置 Dart 内存状态。先说明影响 |
| Swift、Kotlin、原生桥接、插件注册、Manifest、Gradle、Podfile、渠道或运行模式 | `rerun` | 在同一设备重新编译和运行，确认新会话启动 |
| 已确认的依赖改动或 pubspec 资源声明变化 | `pub_get` 成功后按需 `rerun` | 分别检查依赖解析、构建和资源加载 |
| 没有对应会话且用户要求运行 | `run` | 明确 `deviceId`。运行模式用 `runMode`，支持 `debug` 或 `release` |
| 原生 Android 工程 | `run` 或 `rerun` | 选择在线安卓设备，核对 Gradle 变体、安装、启动及 Logcat |

Flutter 热更新只用于 Debug 会话。Flutter Release 和原生 Android 均不接受热更新。参考 [Flutter 热重载机制](https://docs.flutter.dev/tools/hot-reload)。运行用单个 `flavor`，原生安卓的 `configure_project.runFlavor` 和打包多选 `flavors` 相互独立。不能把 `mode` 作为运行参数，也不能添加未声明的启动参数。

### 识别目标和结果

1. `list_devices` 会选中目标项目。若 `loading` 为真，待设备就绪后再次读取，沿用用户已选的设备 ID。不同设备可以同时运行。`run` 不替换已在运行的任务，`rerun` 会停止该设备的原任务。
2. `hot_reload`、`hot_restart`、`devtools` 和 `stop` 用 `tasks[].id` 作为 `taskId`。任务多时必须指定。DevTools 需要已就绪的 Flutter Debug VM Service。不要把 VM 地址里的认证信息发给用户。
3. 启动后用 `get_runtime_status` 核对 `runTaskId`、`runMode`、任务、VM Service 和日志。查单个控制台用 `tabId`。想看最新 4,000 个字符可传 `tailChars: 4000`，仅查状态传 0。`search_console` 按关键词取上下文。
4. 在发送热更新前记录当前 `cursor` 和 `logLength`。通过 `wait_for_runtime_change` 传回 `afterCursor`、`afterLogLength` 和 `timeoutMs`，建议 10 至 15 秒。`logTruncated` 为真时根据 `logStart` 和 `logLength` 重新定位。不要反复读全量日志。
5. 看到实际启动输出、VM 就绪或重载完成后再报告。命令已发送、任务仍运行、热重载完成、页面验收是不同阶段。遇到编译错误或任务提前退出时报告对应错误。直接在终端运行不会触发 Manager 的控制台窗口。检查 `openConsole` 与 `get_settings`，按需 `console_action` 打开对应标签。

## 构建与打包

`build` 与项目「构建与打包 → 开始构建」共用 `buildManagedProject`，沿用构建控制台、历史和完成通知。Flutter 走项目的 Flutter 构建流程，原生 Android 走项目的 Gradle Wrapper。优先使用这个入口，不另拼终端命令。

1. 用 `list_projects` 确定项目，传绝对路径给 `get_project_config`。看 `project` 下的 `lastBuildTarget`、`lastBuildMode`、`selectedFlavors` 和 `androidTargetPlatform`，核对项目支持的平台、`androidFlavors` 和 `isNativeAndroid`。要核对磁盘版本时用 `inspect_project`。
2. 用户说「按项目配置打包」时，调用 `build` 只传 `projectPath`。仅补用户指定的 `target`、`mode`、`flavors` 或 `androidTargetPlatform`。这些参数会更新项目选项，不能擅自填默认值、传空数组清空渠道或先调用 `configure_project`。原生 Android 有渠道却未选时先请用户选择。多渠道按所选顺序一次提交。
3. 保存返回的 `operationId`，用 `get_operation` 跟踪到终态。同时用 `list_console_tabs` 找同一项目本次的 `kind=build` 标签，按 `projectPath` 和 `tabId` 调 `read_console`，用 `afterCursor` 和 `afterLogLength` 增量读取。必要时用 `search_console` 定位失败的渠道或命令。用户要求取消构建时用原 ID 调 `cancel_operation`，再核对终态。
4. 查 `build_history`，按项目、启动时间、实际命令、目标、模式和渠道定位本次 `sessions` 记录。用会话 `id` 对应产物的 `buildSessionId`，不要拿 MCP 的 `operationId` 代替。用 `scan_artifacts` 核对路径、类型和修改时间，必要时看 `copies` 或传 `deduplicate: false`。APK 用 `get_apk_info` 查包名、版本和渠道，文件指纹用 `inspect_artifact` 查 SHA-256。
5. 分别报告构建结果和已确认的产物路径。历史缺失时核对控制台和实际文件。失败、取消、只有旧包或无法确认文件归属时，说明缺口，不把旧包当成本次结果分发。

**与按钮的差异**　MCP 使用 `viaMcp: true`，跳过构建前 Clean 和自动上传 Bugly。即使页面勾选清理，也无需传 `cleanBeforeBuild: false`，以免修改保存的开关。Flutter APK/AAB 的版本化副本写入独立的 `mcp_*` 子目录，保留以前的导出。Flutter 与 Gradle 仍会更新常规构建目录。页面的「执行自定义工作流」是独立入口，MCP 未开放。

**桌面安装包**　先检查 `get_capabilities` 返回的 `packaging` 和项目支持的平台。用已有的 Release 构建在 macOS 上调用 `package_macos` 生成 DMG，或在 Windows 上调用 `package_windows` 生成 Inno Setup 安装包。需要先构建时用对应目标的 `build`，成功后再发起打包。两种安装包分别核对 `result.outputPaths` 或 `result.outputPath`。

## 分发上传

1. 明确要上传的文件、目标平台和账号。用户指定已有文件时直接核对。要求「打包后上传」时只选已核实的本次产物。多个渠道或文件无法唯一对应时先确认。用 `inspect_artifact` 核对文件，APK 再用 `get_apk_info`。项目分发只接受 APK/IPA。若要求分发 iOS 包，`build` 的 `ios` 目标只执行 `build ios`，仍需实际导出的 IPA。
2. 用 `get_distribution_accounts` 查看对应渠道的 `globalConfigured` 和 `projects`。指定的账号不可用时停止并说明，不自行换账号。项目分发另查 `get_project_config` 核对平台配置。只有用户要求保存偏好时才用 `configure_project`，等待完成后重读配置。不要传密码或密钥。
3. 根据下表选择工具。提交前查看 `get_upload_status` 是否有对应传输进行中，已有同一任务时跟踪原请求。缺少可用的安装包或平台不支持指定格式时说明原因，不自行重打、改包或换渠道。

| 对应入口 | MCP 工具 | 账号和资料来源 |
| --- | --- | --- |
| 构建产物中心 → 分发上传 → 蒲公英 | `upload_pgyer` | 用项目的安装方式和更新说明。密码安装需已保存密码 |
| 构建产物中心 → 分发上传 → fir.im | `upload_fir` | 用项目名称、包名、版本和更新日志，先核对与实际包一致。字段来源见[接口说明](full-api.md#分发与上传) |
| 工具 → 分发上传 → 本地 APK | `upload_local_apk` | 默认全局账号。指定 `accountProjectPath` 时只借该项目对应渠道的凭据，缺失即失败。不切换项目、不套用项目版本、不回写项目链接 |

项目上传只传 `projectPath`、`filePath`，优先使用该渠道的项目凭据，未配置时 App 会使用全局凭据。成功后可回写项目短链接。用户限定仅用项目账号时，必须先核实该项目出现在对应渠道的账号列表里。独立上传的 `accountProjectPath` 不能用 `projectPath` 代替。

Bugly 上传符号文件，独立于安装包分发。仅在用户要求时，对 Flutter Android 的 Release APK 渠道调用 `upload_bugly`，传 `projectPath` 和单个 `flavor`，用 `get_operation` 查结果。此操作不返回安装包下载链接，也不支持 `cancel_upload`。

### 跟踪和取消蒲公英或 fir.im 上传

- 同时要求上传多个平台或包时，逐个提交，分别记录文件、渠道和 `operationId`。使用 `get_operation` 跟踪原任务。上传成功以终态及本次 `result` 为准。
- 用无参数的 `get_upload_status` 辅助看 `active`、`filePath`、`phase`、`progress`、`fileSent`。项目上传看顶层 `pgyer` 或 `fir`，MCP 独立上传看 `standalone.pgyer` 或 `standalone.fir`。`local` 属于 App 页面。进度满、文件已发出或旧的 `url` 都不能证明本次任务成功。
- 成功后返回对应平台、文件、已核实的版本和本次 `result.downloadUrl`。链接为空或只有平台首页时说明未取得有效下载地址，不拼接链接。失败时报告具体阶段和错误。断线先查 `list_operations`、原 ID 和平台状态，不能自动重传。
- 只在用户要求取消时，用原上传的 `operationId` 调 `cancel_upload`，再查原任务至终态。若 `fileSent` 为真，只停止等待平台处理，无法撤回已发出的文件。不要取消同渠道的新请求。

## 最小调用示例

每行是独立的工具和参数示例。路径、文件和 ID 取自实际查询结果，只调用符合用户要求的行。

| 需求 | 工具短名 | 参数 |
| --- | --- | --- |
| 按项目配置构建 | `build` | `{"projectPath":"/work/demo"}` |
| 明确要求按两个已有渠道构建 Release APK | `build` | `{"projectPath":"/work/demo","target":"apk","mode":"release","flavors":["prod","beta"]}` |
| 查一个构建或上传任务 | `get_operation` | `{"operationId":"mcp-123-1"}` |
| 查 AAB 产物 | `scan_artifacts` | `{"projectPath":"/work/demo","type":"aab"}` |
| 为现有 macOS Release 应用生成 Apple Silicon DMG | `package_macos` | `{"projectPath":"/work/demo","architectures":["arm64"]}` |
| 项目 APK 上传蒲公英 | `upload_pgyer` | `{"projectPath":"/work/demo","filePath":"/work/demo/build/app.apk"}` |
| 项目 IPA 上传 fir.im | `upload_fir` | `{"projectPath":"/work/demo","filePath":"/work/demo/build/app.ipa"}` |
| 独立 APK 用全局 fir.im 账号 | `upload_local_apk` | `{"channel":"fir","filePath":"/packages/app.apk"}` |
| 独立 APK 借用项目的蒲公英账号，使用已保存密码 | `upload_local_apk` | `{"channel":"pgyer","filePath":"/packages/app.apk","accountProjectPath":"/work/demo","installType":"password"}` |
| 取消指定的分发上传 | `cancel_upload` | `{"operationId":"mcp-123-2"}` |
