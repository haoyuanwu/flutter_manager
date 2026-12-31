# Flutter Manager API v3

MCP 调用在表内短名前加 `flutter_manager_`。本机 HTTP 使用 `POST /tools/<短名>` 和 JSON 对象，空参数发 `{}`。通过 [tools.json](tools.json) 或 `python3 scripts/call_flutter_manager.py --describe 名称` 查看精确类型、必填项、枚举和范围。未声明字段会被拒绝，包括嵌套配置。仅支持分页的工具接收 `offset`、`limit`，通常默认 0、50，上限 100，日志解析另见下文。

## 发现能力和跟踪结果

| 工具 | 使用方法 |
| --- | --- |
| `get_capabilities` | 核对 `apiVersion`、平台、命令、分组操作、异步命令、打包能力和限制 |
| `get_mcp_status` | 本地服务状态、监听端口、App 版本、Server 和 Skill 路径、鉴权是否启用 |
| `export_mcp_bundle` | 传现有目录的绝对路径 `parentDirectory`，用 `get_operation` 跟踪。成功后从 `result` 取 `serverPath` 和 `skillPath`。支持在线更新的 App 返回 `source`（`github`、`cache` 或 `bundled`），另可带 `commit` 和 `notice`。仅导出独立目录，不携带凭据或改动客户端。缺少来源时不能确认线上版本。原路径升级见[在线更新](../SKILL.md#在线更新) |
| `cancel_operation` | 用 `operationId` 取消仍在执行的 MCP 构建、项目创建、SDK 下载或蒲公英 / fir.im 上传。创建中的文件保留。继续查询原操作至终态 |
| `get_operation` | 必填 `operationId`。检查 `status`、`progress`、`result` 和 `error` |
| `list_operations` | 当前 App 进程最近 100 个操作。进程重启后旧 ID 失效 |

按 `get_capabilities` 返回的 `commands` 和各组 `actions` 选择工具，查看 `operationCommands` 判断哪些工具会创建任务。以实际响应分流。

- 收到 `accepted: true` 后保存 `operationId`，用 `get_operation` 查询，直到 `status` 为 `success`、`failed` 或 `cancelled`。业务数据在终态的 `result` 中，失败检查 `error`。批量签名还要看 `result.files`，商店双查询要看 `result.errors`。
- 部分只读查询也需等待，包括 `dependencies`、`parse_log`、`inspect_artifact`、`signing_info`、`scan_store_artifacts`、`query_store_versions`、`list_store_drafts`、`get_oppo_task`。写操作串行，期间可读状态，不要切换项目。
- 运行、热更新与 `pub_get` 走控制台跟踪。取消请求返回 `cancelRequested` 时继续查询原 ID。超时、断线或 App 重启后先核实任务和平台状态，不能自动重发有副作用的请求。

## 项目和依赖

| 工具 | 使用方法 |
| --- | --- |
| `list_projects`、`get_current_project` | 前者按 `query`、`type` 和 `tag` 过滤，后者读取当前选择 |
| `select_project`、`get_project_config` | 前者传 `projectPath` 切换项目。后者按路径只读返回 `project`，含渠道、设备、运行和构建选项，凭据仅显示是否配置 |
| `inspect_project`、`inspect_startup_lock` | 前者按绝对路径读取未加入或已管理工程的实际版本、包名、模块和图标。后者查看 Flutter 启动锁持有者，不结束进程 |
| `project_action` | `add` 需 `projectPath` 登记已有目录，`refresh` 刷新，`relocate` 用原 `projectPath` 和 `newPath` 重定位已失效且无任务的目录，`rename` 修改 `alias`，`add_tag` 加 `tag`，`tags` 须包含原标签，`refresh_bugly` 从 Flutter 工程更新 Bugly 的包名与版本 |
| `configure_project` | 仅按要求修改设置，支持 `deviceId`、`runMode`、原生安卓 `runFlavor`、构建参数和下文的分发偏好。不能写密钥、密码、脚本或启用自动上传，也不能改工程版本 |
| `create_project` | 必填 `name`、`parentDirectory`、`directoryName`。只在不存在的新目录创建。可选模板、平台、SDK、示例、语言、版本和依赖。生产依赖先征得确认。SDK 用 `get_environment` 中的目录或 `name` |
| `dependencies`、`search_packages`、`pub_get` | 分别读取依赖、按 `query` 搜索和解析已有 Flutter 依赖。不能编辑已有项目依赖声明 |
| `file_action` | `project_folder`、`build_folder`、`apk_folder`、`vscode`、`android_studio`、`android_project`、`ios_project`、`macos_project`、`windows_project`。`reveal` 需 `filePath` |

常规项目参数省略时采用当前选择，优先明确传入 `projectPath`。独立分发和商店查询遵循下文的账号规则。

## 设备、运行和日志

| 工具 | 使用方法 |
| --- | --- |
| `list_devices`、`list_android_devices` | 前者会选中目标项目，等 `loading` 为假再确定运行设备。后者无参数，只读查询 ADB 设备、授权状态与 `available` |
| `run`、`rerun` | 首次运行由用户选择设备，显式传 `deviceId`。支持单个 `flavor`、`runMode` 和 `openConsole` |
| `hot_reload`、`hot_restart`、`devtools`、`stop` | 指定项目和 `taskId`。前三项只用于 Flutter Debug，DevTools 要求 VM Service 就绪 |
| `list_running_projects` | 无参数。返回有活动命令的项目，可能只在构建。核对 `tasks`、`runTaskId` 及运行模式后再选择运行命令 |
| `get_runtime_status`、`wait_for_runtime_change` | 前者取任务、模式、`cursor` 和 `logLength`，后者传 `afterCursor`、`afterLogLength` 增量读同项目同标签。`timeoutMs` 为 1,000 至 30,000 |
| `list_console_tabs`、`read_console`、`search_console` | 先按项目找 `tabs[].tabId`。读取用 `tailChars`（0 至 20,000）或增量游标。搜索用 `query` 和可选分页。读单个标签时同时指定匹配的 `projectPath` |
| `console_action` | `open` 打开项目控制台，`open_tab` 或 `select` 使用属于该项目的 `tabId` |
| `get_log_history`、`parse_log` | 查询日志文件历史，解析 `filePath` 指定的 .log/.txt 文件。默认处理加密日志，明文传 `isEncrypted: false`。支持 `query` 和分页，每页默认及上限均为 1,000 行 |

运行与构建的区别见[运行命令指南](command-guide.md)。首次选择后复用原设备。设备离线或必要渠道不明确时确认目标。

## 环境和偏好

| 工具 | 使用方法 |
| --- | --- |
| `get_environment`、`get_system_path` | FVM 及 Flutter 实际版本、已装 SDK、缓存、镜像、下载进度、更新状态和系统 PATH |
| `list_releases` | 按 `channel`、`installed`、`query` 过滤缓存中的版本并分页 |
| `sdk_action` | `refresh`、`refresh_releases`、`cache_size`、`install_fvm`、`update_fvm`、`use_local_fvm`、`install`、`set_global`、`open_fvm`、`open_global`、`open_sdk`、`ignore_fvm_update`、`ignore_flutter_update`、`cancel_download` |
| `environment_action` | `diagnose`、`test_all`、`fastest_mirror`、`test_mirror`、`set_mirror`。后两项要求 `mirrorId`。选择最快镜像会切换配置 |
| `get_settings`、`settings` | 读取偏好或设置主题 `themeMode`、控制台开关与 Windows 的 Inno Setup 编译器路径 |

安装用版本列表的 `version`，切换全局 SDK 或打开目录的 `version` 传已安装 SDK 的 `name`。`use_local_fvm` 传 `path`。只能在本次 MCP 下载进入解压前请求取消。`sdk_action` 的 `cancel_download` 直接返回取消请求状态，继续跟踪原安装操作。不要写系统 PATH、清缓存或卸载 SDK。

## 构建、签名与安装

按[构建与打包流程](command-guide.md#构建与打包)复用「开始构建」。查询字段 `lastBuildTarget`、`lastBuildMode`、`selectedFlavors` 对应入参 `target`、`mode`、`flavors`。省略时沿用项目选项，显式传入会写回。`cleanBeforeBuild` 仅接受 false，通常省略。MCP 构建始终跳过清理和自动上传。

| 工具 | 使用方法 |
| --- | --- |
| `build` | `target` 可选 `apk`、`appbundle`、`ios`、`macos`、`windows`。`mode` 可选 `debug`、`profile`、`release`。Android 多渠道传 `flavors` 数组。成功返回 `result.projectPath`，实际文件另查 |
| `build_history` | 只接收可选 `projectPath`。返回 `sessions` 和 `artifacts`，按会话核对命令、状态、退出码和产物 |
| `scan_artifacts` | 可按 `projectPath`、`type`、`platform`、`query` 查询。AAB 构建目标为 `appbundle`，扫描类型为 `aab`。默认合并同内容文件并返回 `copies`，传 `deduplicate: false` 查看全部 |
| `inspect_artifact` | 传 `filePath`，等终态后查 `result.path`、类型、大小、修改时间和 `result.sha256`。历史中的 `fingerprint` 不能当作 SHA-256 |
| `package_macos` | macOS Release 应用生成新 DMG。必传非空 `architectures` 数组，架构值为 `arm64` 或 `x86_64`，遵循目标项目的发布约定。返回 `result.outputPaths` |
| `package_windows` | Windows Release 构建生成新的 Inno Setup 安装包。可传 `innoCompilerPath`，返回 `result.outputPath` |
| `get_apk_info` | 传 APK 的 `filePath`，核对 `appName`、`packageName`、`versionName`、`versionCode`、`channel` 和 `hasVersion` |
| `get_signing_config`、`signing_info` | 前者无参数，查配置与任务。后者传 `filePath` 读 APK 或密钥库公开证书。`useSavedPassphrase` 仅限已配置的同一密钥库 |
| `sign_apk`、`sign_apks` | 用已保存的密钥库签名单个 `filePath` 或批量 `files`，每项可传 `outputName`。可指定输出目录、文件名前后缀。检查每项是否成功，保留原件 |
| `install_apk` | 使用明确的 APK `filePath` 和用户指定的在线安卓 `deviceId` |

Flutter APK 的 `androidTargetPlatform` 是逗号分隔的字符串，可用 `android-arm`、`android-arm64`、`android-x64`。原生 Android 只接受 APK/AAB 的 Debug 或 Release，不能传该架构字段。有渠道时至少选一个已有渠道。运行的 `flavor` 和构建的 `flavors` 分开传。iOS 与 macOS 目标需要 macOS，Windows 目标需要 Windows。

## 分发与上传

先按[分发上传流程](command-guide.md#分发上传)核对用户指定的文件、平台和账号。项目分发使用项目凭据，缺失时 App 会取全局凭据。独立 APK 的账号规则见下表。商店查询使用独立的凭据范围。

| 工具 | 使用方法 |
| --- | --- |
| `get_distribution_accounts` | 无参数。分别读 `pgyer` 和 `fir` 下的 `globalConfigured`、`projects[].projectPath` |
| `upload_pgyer` | 项目 APK/IPA。只接受 `projectPath` 和必填 `filePath`。沿用 `project.pgyer` 的 `installType`、已存安装密码和 `updateDescription` |
| `upload_fir` | 项目 APK/IPA。只接受 `projectPath` 和必填 `filePath`。用 `project.fir` 的 `appName`、`bundleId`、`changelog`。名称缺省取项目显示名，包名缺省取 `project.bugly.bundleId`。版本取 `project.bugly.version`、`buildNo`，为空时分别用 `1.0.0`、`1`。与实际包冲突时先确认 |
| `upload_local_apk` | 必填 `channel`（`pgyer` 或 `fir`）和 APK 的 `filePath`，可传 `notes`。默认全局账号，`accountProjectPath` 指定唯一项目账号。只借凭据，不切项目、不写回链接 |
| `get_upload_status` | 无参数。项目传输看顶层渠道，独立 MCP 上传看 `standalone`，页面本地上传看 `local`。任务结果以原 ID 的 `get_operation` 为准 |
| `cancel_upload` | 传本次蒲公英或 fir.im 上传的 `operationId`。若 `fileSent` 为真，只停止等待，文件可能已被平台接收 |
| `upload_bugly` | 传 `projectPath` 和必填的单个 `flavor`。要求 Flutter Android 已有渠道、当前 APK / Release 设置、已配置的 Bugly 资料和已有符号 |
| `distribution_action` | `app_store_connect`、`google_play`、`pgyer_settings`、`fir_settings` 或 `transporter` 仅打开对应入口。Transporter 可带本地 IPA 或 PKG |

独立 APK 上传到蒲公英时，`installType` 可为 `public`（默认）、`password` 或 `invite`。密码模式要求 `accountProjectPath` 对应的项目已保存安装密码。无法读取版本时，App 会检查 APK 的 AndroidManifest.xml。独立上传到 fir.im 时不传 `installType`，需要 `hasVersion` 为真，应用名称可通过 `appName` 补充，包名和版本取自 APK。

项目上传工具不接收 `notes`、`installType` 或 `accountProjectPath`。用户要保存项目偏好时，`configure_project` 可传嵌套对象 `pgyer`（`installType`、`updateDescription`）、`fir`（`appName`、`bundleId`、`changelog`）、`bugly`（`bundleId`、`version`、`buildNo`）。这些修改会保留到后续任务。

## 六家商店只读查询

支持 `huawei`、`honor`、`oppo`、`vivo`、`xiaomi`、`tencent`。账号类查询省略 `projectPath` 时明确使用通用账号，指定项目时仅查该项目。账号待授权时请用户在 App 里授权，不回退到其他账号。

| 工具 | 使用方法 |
| --- | --- |
| `get_store_profiles` | 查询各渠道配置、待授权状态、官网及是否支持草稿查询 |
| `scan_store_artifacts` | 必填 `projectPath`，按版本和渠道整理发布 APK，保留候选文件中的渠道差异 |
| `get_store_record` | 按 `versionName` 和 `projectPath` 读本地记录。手动 APK 改用 `packageName` 且不传项目 |
| `query_store_versions` | 必填 `store`、`packageName`，可带 `versionCode` 和 `kind`。默认 `both` 查询 `online` 与 `review`，检查 `errors`，不能用线上版本推断审核状态 |
| `store_upload_history` | 按账号和 `store` 读取本地历史，可加 `packageName`、`sha256` 及分页参数 |
| `list_store_drafts` | 仅华为或荣耀，传 `store` 和 `packageName`，返回已有草稿包信息 |
| `get_oppo_task` | 使用 `packageName`、`versionCode` 查询 OPPO 已有任务 |
| `list_browsers`、`open_store_website` | 列出支持的浏览器，使用 `store` 和可选的 `browserPath` 打开官网 |

平台只读查询不发布、不传包、不写草稿。不要自动重试历史上传或提审。仅报告实际返回的版本、状态和失败项。
