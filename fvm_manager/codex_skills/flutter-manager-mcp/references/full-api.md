# Flutter Manager API v3

MCP 调用在表内短名前加 `flutter_manager_`。本机 HTTP 使用 `POST /tools/<短名>` 和 JSON 对象，空参数发 `{}`。通过 [tools.json](tools.json) 或 `python3 scripts/call_flutter_manager.py --describe 名称` 查看精确类型、必填项、枚举和范围。未声明字段会被拒绝，包括嵌套配置。默认分页 `offset=0`、`limit=50`，普通列表上限 100。以下按使用场景列出全部工具。

## 发现能力和跟踪结果

| 工具 | 使用方法 |
| --- | --- |
| `get_capabilities` | 核对 `apiVersion`、平台、命令、分组操作、异步命令、打包能力和限制 |
| `get_mcp_status` | 本地服务状态、监听端口、App 版本、Server 和 Skill 路径、鉴权是否启用 |
| `export_mcp_bundle` | 将配套的 Server 与 Skill 导出到已有绝对目录 `parentDirectory` 下的独立子目录。不含连接凭据，不改客户端配置，已有不同文件保留 |
| `cancel_operation` | 用 `operationId` 取消仍在执行的 MCP 构建、项目创建、SDK 下载或蒲公英 / fir.im 上传。创建中的文件保留。继续查询原操作至终态 |
| `get_operation` | 必填 `operationId`。检查 `status`、`progress`、`result` 和 `error` |
| `list_operations` | 当前 App 进程最近 100 个操作。进程重启后旧 ID 失效 |

当 `accepted` 为 true 时，保存 ID 并持续查询，直到 `success`、`failed` 或 `cancelled`。不要把受理当成完成。批量签名和商店双查询还需检查各项结果。只读任务可以与写操作并行。写操作串行，执行时不要切换项目。运行命令另走控制台跟踪。超时、断线或 App 重启后先核实任务和平台状态，不能自动重发有副作用的请求。

## 项目和依赖

| 工具 | 使用方法 |
| --- | --- |
| `list_projects`、`get_current_project` | 前者按 `query`、`type` 和 `tag` 过滤，后者读取当前选择 |
| `select_project`、`get_project_config` | 选择项目需 `projectPath`。配置含渠道、设备、运行和构建选项，凭据仅显示是否配置 |
| `inspect_project`、`inspect_startup_lock` | 前者按绝对路径读取未加入或已管理工程的实际版本、包名、模块和图标。后者查看 Flutter 启动锁持有者，不结束进程 |
| `project_action` | `add` 登记已有目录，`refresh` 刷新，`relocate` 用 `newPath` 重定位失效目录，`rename` 修改 `alias`，`add_tag` 加 `tag`，`tags` 须包含原标签，`refresh_bugly` 更新项目元数据 |
| `configure_project` | 支持 `deviceId`、`runMode`、原生安卓 `runFlavor`、构建参数和普通分发偏好。可配置 `pgyer.installType/updateDescription`、`fir.appName/bundleId/changelog`、`bugly.bundleId/version/buildNo`。不能写密钥、密码、脚本或启用自动上传 |
| `create_project` | 必填 `name`、`parentDirectory`、`directoryName`。只在不存在的新目录创建。可选模板、平台、SDK、示例、语言、版本和依赖。生产依赖先征得确认。SDK 用 `get_environment` 中的目录或 `name` |
| `dependencies`、`search_packages`、`pub_get` | 分别读取依赖、按 `query` 搜索和解析已有 Flutter 依赖。不能编辑已有项目依赖声明 |
| `file_action` | `project_folder`、`build_folder`、`apk_folder`、`vscode`、`android_studio`、`android_project`、`ios_project`、`macos_project`、`windows_project`。`reveal` 需 `filePath` |

常规项目参数省略时采用当前选择，优先明确传入 `projectPath`。独立分发和商店查询遵循下文的账号规则。

## 设备、运行和日志

| 工具 | 使用方法 |
| --- | --- |
| `list_devices`、`list_android_devices` | 前者切换到目标项目并列出运行设备，后者查询 ADB 的设备与授权状态 |
| `run`、`rerun` | 首次运行由用户选择设备，显式传 `deviceId`。支持单个 `flavor`、`runMode` 和 `openConsole` |
| `hot_reload`、`hot_restart`、`devtools`、`stop` | 指定项目和 `taskId`。前三项只用于 Flutter Debug，DevTools 要求 VM Service 就绪 |
| `list_running_projects`、`get_runtime_status`、`wait_for_runtime_change` | 获取任务、运行模式及游标，按 `afterCursor`、`afterLogLength` 增量读取，等待 1,000 至 30,000 毫秒 |
| `list_console_tabs`、`read_console`、`search_console` | 查标签和设备，按 `tabId` 读日志或用 `query` 搜索上下文。`tailChars` 范围 0 至 20,000 |
| `console_action` | `open` 打开项目控制台，`open_tab` 或 `select` 使用属于该项目的 `tabId` |
| `get_log_history`、`parse_log` | 查询日志文件历史，解析 `filePath` 指定的 .log/.txt 文件。默认处理加密日志，明文传 `isEncrypted: false`。支持 `query` 和分页，每页最多 1,000 行 |

运行与构建的区别见[运行命令指南](command-guide.md)。首次选择后复用原设备。设备离线或必要渠道不明确时确认目标。

## 环境和偏好

| 工具 | 使用方法 |
| --- | --- |
| `get_environment`、`get_system_path` | FVM 及 Flutter 实际版本、已装 SDK、缓存、镜像、下载进度、更新状态和系统 PATH |
| `list_releases` | 按 `channel`、`installed`、`query` 过滤缓存中的版本并分页 |
| `sdk_action` | `refresh`、`refresh_releases`、`cache_size`、`install_fvm`、`update_fvm`、`use_local_fvm`、`install`、`set_global`、`open_fvm`、`open_global`、`open_sdk`、`ignore_fvm_update`、`ignore_flutter_update`、`cancel_download` |
| `environment_action` | `diagnose`、`test_all`、`fastest_mirror`、`test_mirror`、`set_mirror`。后两项要求 `mirrorId`。选择最快镜像会切换配置 |
| `get_settings`、`settings` | 读取偏好或设置主题 `themeMode`、控制台开关与 Windows 的 Inno Setup 编译器路径 |

安装用版本列表的 `version`，切换全局 SDK 或打开目录的 `version` 传已安装 SDK 的 `name`。`use_local_fvm` 传 `path`。只能在本次 MCP 下载进入解压前请求取消。不要写系统 PATH、清缓存或卸载 SDK。

## 构建、签名、安装和分发

| 工具 | 使用方法 |
| --- | --- |
| `build` | `target` 可选 apk、appbundle、ios、macos、windows。`mode` 可选 debug、profile、release。按需传 `flavors` 及 `androidTargetPlatform`。原生安卓仅 Debug / Release，配置了渠道时至少选一个 |
| `inspect_artifact` | 按 `filePath` 读取指定安装包的类型、大小、修改时间和 SHA-256，核对分发文件或筛选上传历史 |
| `scan_artifacts`、`build_history` | 按 `type`、`platform` 和 `query` 筛选。默认合并相同文件并返回 `copies`，传 `deduplicate: false` 查看全部文件。用历史核对本次产物 |
| `package_macos`、`package_windows` | 需要对应主机和已存在的 Release 构建。前者用 `architectures` 指定架构，后者使用 Inno Setup。只创建新输出 |
| `get_apk_info`、`get_signing_config`、`signing_info` | 读取 APK 元数据、签名配置状态或 APK / 密钥库公开证书。`useSavedPassphrase` 仅限已配置的相同密钥库路径 |
| `sign_apk`、`sign_apks` | 用已保存的密钥库签名单个 `filePath` 或批量 `files`，每项可传 `outputName`。可指定输出目录、文件名前后缀。检查每项是否成功，保留原件 |
| `install_apk` | 使用明确的 APK `filePath` 和用户指定的在线安卓 `deviceId` |
| `get_distribution_accounts`、`get_upload_status` | 查看各渠道账号可用性、项目和独立上传的进度、文件是否已发出及下载链接 |
| `upload_pgyer`、`upload_fir`、`upload_bugly` | 用户明确要求时，前两项按指定项目设置分发具体 APK/IPA，后者按 `flavor` 上传已有符号文件 |
| `upload_local_apk` | 必填 `channel` 为 pgyer 或 fir，以及 APK 的 `filePath`。默认全局账号，显式 `accountProjectPath` 只借用该项目渠道账号，不切换项目或回写链接。蒲公英密码模式要求已有安装密码 |
| `cancel_upload` | 必填本次 MCP 上传的 `operationId`。若 `fileSent` 为真，仅停止等待，文件可能已被平台接收 |
| `distribution_action` | `app_store_connect`、`google_play`、`pgyer_settings`、`fir_settings` 或 `transporter` 仅打开对应入口。Transporter 可带本地 IPA 或 PKG |

构建选项可沿用保存值。MCP 构建跳过清理和自动符号上传，`cleanBeforeBuild` 仅接受 false。Flutter、Gradle 等工具仍会更新自身的生成目录和缓存。必须等本次构建成功，再按文件名、版本和路径核对产物。生成安装包、签名、安装和向外部分发分别需要用户意图。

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
