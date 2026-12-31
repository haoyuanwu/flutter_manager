# 发布约定

- GitHub Release 标题仅使用版本号（例如 `v1.2.6`），不要添加 Flutter Manager 等产品名前缀。

- 按用户确认的版本号构建和发布，代码、Git 标签和安装包版本保持一致。
- 每次 GitHub Release 都附上简短更新说明，使用 `1. 2. 3.` 编号，优先描述用户可见的新增、优化与修复。
- 上传后核实 Release 与附件可下载，在回复中提供发布链接，并再次按编号列出本次更新要点。

## AI 发布流程：优先使用已有脚本

- 开始打包、上传、补传或恢复发布前，先读 `fvm_manager/scripts/RELEASING.md`，核对相关脚本与工作流。不要凭旧会话记忆重新拼装流程。
- 发布入口：`fvm_manager/scripts/release.py`。Windows 和 macOS 都可运行；在 `fvm_manager` 目录执行。版本号必须由用户确认，不把文档示例当作本次版本。
- 检查 Git 差异后只暂存本次发布的文件；脚本不会自动暂存所有改动。测试目录可能被全局 Git 规则忽略，需要显式 `git add -f`。保留无关用户改动。
- 先运行预览，再在同一命令追加 `--publish`。脚本负责更新版本、生成编号说明、中文提交、创建标签，并原子推送 main 与标签；不要再手工重复这些步骤。

```sh
# 以下版本号仅为示例，必须换成用户确认的版本。
python3 scripts/release.py 1.2.12+18 --note "新增功能说明" --note "优化与修复说明"
python3 scripts/release.py 1.2.12+18 --note "新增功能说明" --note "优化与修复说明" --publish
```

### 脚本职责与验证边界

| 入口 | 用途 |
| --- | --- |
| `fvm_manager/scripts/release.py` | 本地版本/Git 检查、预览、中文提交与推送，触发云端发布 |
| `.github/workflows/release-macos.yml` | 云端测试、macOS Release 构建、Apple Silicon DMG 打包、上传、下载校验 |
| `fvm_manager/scripts/package_macos_release.py` | macOS 本地或 CI 打包 DMG；不负责上传。仅在明确需要本地打包时运行 |
| `fvm_manager/scripts/verify_github_release.py` | CI 上传后的 Release 标题、附件及下载 SHA-256 校验 |
| `fvm_manager/scripts/package_windows_release.ps1` | 在 Windows 构建、打包、补传同版本安装包；支持恢复上传，参数见发布文档 |

- 日常发包让脚本/CI 完成既有验证，不在本地重复完整测试、构建、截图、手工签名检查或下载全部附件。
- 上传后核实要求优先由 CI 的 `Verify published release and downloads` 步骤满足；该步骤成功后，不再额外下载并校验一遍。
- 允许读取 Actions 状态、失败日志和最终发布链接。这是确认流程结果，不是另做一套验证；避免短间隔反复查询或播报不变状态。
- 推送成功不等于发布成功。等待工作流及下载校验成功后才报告“发布完成”；失败或仍运行时明确说明实际状态。
- 仅在脚本失败、校验缺失、用户要求或具体风险需要时追加针对性排查，并说明原因。不要无故扩大验证范围，也不要为了加快发布擅自删除已有安全校验。
- 修改代码过程中的必要回归测试不等于发布时重复验证；不要因本约定跳过功能开发所需的测试。

### 失败恢复与平台约束

- 已有提交/标签/Release 时先核实实际状态，按文档恢复，不要重复执行新版本发布入口、强推、移动已发布标签或擅自覆盖附件。
- Windows 一键构建上传与 `-UploadOnly` 恢复优先复用现有 PowerShell 脚本，不重写上传逻辑；只能在 Windows 环境构建 Windows 安装包。
- 后续 macOS 发版只打包并上传 Apple Silicon（arm64）DMG，本机和 GitHub Actions 都不生成或补传 Intel（x86_64）DMG。保留历史 Release 的附件。Windows 安装包仍走原有独立流程。
- macOS 默认通过 GitHub Actions 打包；明确要求本机发布时使用文档中的本机流程。当前签名为临时签名，不宣称已完成 Developer ID 签名或公证。
- 最终回复提供 Release 链接、产物平台和 `1. 2. 3.` 更新要点；如有未完成的平台或步骤，明确列出。

## 维护约定

- 可跨会话复用的项目操作流程写进仓库文档与本文件，不只留在聊天中；脚本参数或职责变更时同步更新 `scripts/RELEASING.md`。
- 这里只记录规则和入口，不写令牌、密码、SSH 私钥或一次性任务进度。

## Flutter 版本复用入口

- `fvm_manager/lib/src/domain/models.dart` 中的 `FvmSdkSelection` 按 FVM 目录名定位全局 SDK。`globalFlutterVersion` 用于展示实际版本，Flutter 版本列表用 `installedByRelease` 匹配。切换、删除仍传 `InstalledSdk.name`，打开目录使用 `InstalledSdk.directory`。

## 原生安卓项目复用入口

- 添加项目和拖放共用 `LocalProjectService.inspectProject`。`fvm_manager/lib/src/data/android_gradle_project.dart` 中的 `AndroidGradleProject` 和 `AndroidGradleScript` 只读识别 Groovy 或 Kotlin DSL 的应用模块、版本和 `productFlavors`。版本编辑只替换 `defaultConfig` 中能唯一定位的字面量。
- Kotlin DSL 在 `productFlavors` 中用 `val channels = mapOf(...)` 和 `for ((key, value) in channels)` 调用 `create(key)` 时，`AndroidGradleScript._mapLoopFlavors` 按声明顺序读取字面量键，沿用创建块的 `dimension`。已添加的项目通过「刷新项目信息」重新读取渠道，无需运行 Gradle。
- `FlutterProject.nativeAndroidModule` 为 `null` 时沿用 Flutter 流程，空字符串表示根工程，嵌套模块用冒号分隔。`buildRoot` 和 `buildDirectory` 用于定位产物监听与清理目录。`nativeRunFlavor` 保存单选运行渠道，`selectedFlavors` 保存多选构建渠道。修改模型后在 `fvm_manager` 下运行 `dart run build_runner build` 同步 Freezed 代码。
- 原生安卓的运行与打包渠道相互独立。打包复用 Flutter 的多选标签，按勾选顺序依次构建。已配置渠道时，界面和 `AndroidVariant.selected` 都要求至少选一个，避免空选触发全部渠道。未配置渠道的项目仍执行普通 Gradle 任务。
- 用 `native_android_service.dart` 的 `AndroidVariant` 组装模块任务，`NativeAndroidService` 通过项目自带的 Gradle Wrapper 执行。运行时复用 `ApkInstallService` 查找 ADB 和在线设备，按匹配变体的 `output-metadata.json` 识别 APK 与包名，按进程过滤 Logcat。控制台输出和停止复用 `FlutterCommandService.runExternal` 与 `ProcessRunner`。
- 原生安卓安装成功后，在所选设备的当前用户下用 `cmd package resolve-activity --brief` 查询目标安装包的 MAIN/LAUNCHER 入口。`NativeAndroidService._launcherComponent` 只接受属于该包的唯一组件，通过 `am start -W -n` 显式启动。保留真实类名或别名，不能用安装包名猜测 Activity 的命名空间。

## 产物中心复用入口

- `fvm_manager/lib/src/data/distribution_service.dart` 的 `DistributionService.scanArtifacts` 使用已有的 `crypto` 按文件类型、大小和 SHA-256 合并相同构建产物。`DistributionArtifact.copies` 保存折叠的副本，单项删除把确认框列出的文件交给 `deleteArtifacts`。手动添加的外部文件只从列表移除。
- 清理整个项目的 `build` 目录（含缓存）复用 `FvmController.clearProjectBuildDirectory` 和 `LocalProjectService.clearBuildDirectory`。产物中心完成操作后重新绑定 `BuildDirectoryWatcher`，刷新列表和构建历史。文件清单和目录路径使用 `presentation/confirm_dialog.dart` 的 `confirmDeletion` 展示。
- 蒲公英和 fir.im 共用 `distribution_page.dart` 的 `_UploadProgress` 和 `confirmDeletion`。在 `FvmController` 中为每次上传创建独立的 `DistributionUpload`，用 Dio 的 `CancelToken` 中断该渠道的请求。确认框绑定原任务，任务结束时关闭。文件发出后只停止等待平台结果，不能撤回已收到的安装包。
- 「工具 → 分发上传」使用 `distribution_upload_page.dart` 和 `local_distribution.dart`。通过 `DistributionService.chooseApk` 单选本地文件，复用 `ApkSigningService.extractApkInfo` 读取应用名称、包名和版本。各平台的 `localUploadProvider` 单独管理账号、任务和下载链接，默认使用全局账号。选项目时只使用该项目对应平台的凭据，不切换项目、不套用项目版本或回写下载地址。
- 全局分发账号在设置和独立工具中共用 `_DistributionAccountSettings`。上传复用 `PgyerService`、`FirService`、`_PgyerInstallTypeField` 和 `_UploadProgress`。本机未能读出包名或版本时，检查 APK 中的 AndroidManifest.xml 后可传蒲公英，fir.im 需先读取完整信息。

## 签名凭据复用入口

- APK 签名和应用签名共用 `fvm_manager/lib/src/data/apk_signing_service.dart` 的 `ApkSigningService.pickJksFile()`。使用 `file_selector` 选择密钥库时不限制扩展名，文件内容由 `apksigner` 或 `keytool` 读取。APK 选择器仍限定 `.apk`。
- `SigningInfoService.extractFromJks` 通过 `ProcessRunner.run(closeStdin: true)` 读取密钥库。未填密码时仅预览公开证书并显示未校验提示，填写密码后通过 `-storepass:env` 传给子进程。错误信息同时检查标准输出和标准错误。

## 发布提审复用入口

- `fvm_manager/lib/src/data/store_review_service.dart` 管理提审记录、共享描述和文件校验。渠道接口集中在 `store_review_channels.dart`，复用 Dio、crypto、encrypt 与 archive。
- 荣耀草稿选择和提审前核对共用 `_Honor._boundApk`，所有 APK 条目须给出相同且有效的 SHA-256。`_confirmDraft` 只重查版本和文件详情，旧版审核通过记录不能证明新包冲突。未确认时用 `HonorDraftUnconfirmed` 保留上传结果，不自动重传、重新绑定或提审。接口见[荣耀 API 传包服务指引](https://developer.honor.com/cn/doc/guides/101359)。
- OPPO 截图处理见 `fvm_manager/lib/src/data/oppo_screenshots.dart`。系统命令通过同目录的 `ProcessRunner` 执行，macOS 使用 sips，Windows 使用 PowerShell 和 System.Drawing。
- OPPO 普通包提审使用独立的软件版权证明 `copyright_url`。选定图片时通过文件上传接口取得地址，否则复用官网已有字段。不要用电子证书 PDF 覆盖图片。发布请求受理后只查询 `app/task-state`，不要自动重发 `app/upd`。线上版本缓存只保存已验证的版本号，展示前重新核对状态 111。
- 设置和发布页共用 `_StoreCredentialDialog`，文件选择复用 `file_selector` 的 `openFile`。项目凭证由 `StoreReviewCredentials` 保存。
- macOS 商店凭证复用 `store_review_credentials.dart` 的 `StoreReviewKeychain`。每个项目和通用配置分别使用一条 `.profile-v2` 记录。读取和自动合并默认禁止系统交互，钥匙串操作串行执行并恢复原交互设置。仅在合并记录不存在时静默检查旧凭证，全部可读后再合并。保留旧数据，明确移除某个商店时一并移除它的旧记录。Windows 继续按商店使用 DPAPI。
- 设置和发布提审共用 `_storeCredentialProfile` 和 `_AuthorizeStoreButton`。用 `StoreCredentialProfile.hasSavedEntries` 区分待授权和未配置，项目待授权时保留当前选包和项目。只有用户点击授权才通过 `StoreReviewCredentials.authorize` 读取一条指定记录，取消后保留已授权商店，不排队或自动重试。
- 小米和 vivo 的测试账号、附件格式校验复用 `fvm_manager/lib/src/data/store_review_materials.dart`。可选提交资料追加到凭证末尾，旧配置由 `ReviewStore.expandCredentials` 补齐。未选附件时省略对应字段。
- vivo 文件直传使用 `app.upload.apk.app` 的流水号，确认提审后调用 `app.sync.update.app`。检查 `code` 和 `subCode`。审核用 `app.query.details`，线上版本优先用独立账号和密钥调用 `get-online-version`，参见 [vivo 商店更新](https://dev.vivo.com.cn/documentCenter/doc/240) 的安卓厂商通用技术文档第 1.4 节。仅有传包凭证时，详情需同时满足审核通过和已上架。历史版本明确标注上次确认。
- 小米 `/dev/push` 同时上传和提审，`/dev/query` 的 `onlineVersionCode` 为 0 表示未上架，不能用 `updateVersion` 推断审核状态。各渠道的本机提交记录、传包任务和小米最新推送信息在 APK 区域展示，不填充审核版本。

## Flutter Manager MCP 与 Skill 复用入口

- 在 `fvm_manager/mcp_server/src/extended_tools.ts` 维护工具定义，沿用现有 `@modelcontextprotocol/sdk` 的 Ajv 校验器。`npm run build` 同步生成 `dist/*.js` 和 `codex_skills/flutter-manager-mcp/references/tools.json`，再运行 `npm run bundle`、`npm test`。不要手改生成文件。
- App 通过 `lib/src/presentation/mcp_catalog.dart` 校验同一份清单，`McpControlServer` 仅提供本机鉴权通道。`providers.dart` 分派命令，`mcp_operations.dart` 跟踪任务，`mcp_queries.dart`、`mcp_store_queries.dart`、`mcp_distribution.dart` 复用现有业务服务。商店查询只调用 `StoreReviewCredentials.readOnly`，不触发授权或迁移。
- 保持商店只读，不开放删除、清理、覆盖文件、写入凭据和自定义脚本。首次运行让用户选择设备。MCP 构建跳过自动清理和自动上传，产物使用 `DistributionService.publishBuildArtifacts(preserveOutputs: true)`。上传取消必须绑定到原操作及原请求。
- `McpAiSetupService.skillFiles` 与 `pubspec.yaml` 同步登记内置 Skill 文件。`prepare` 使用已有 `crypto` 校验配套资源并导出到独立目录。工具变动同步 `SKILL.md`、`references/full-api.md` 和对应测试。回归命令见 `fvm_manager/mcp_server/README.md`。
- 一键接入、手动安装和导出共用 `lib/src/data/mcp_online_update.dart` 的 `McpOnlineUpdate`，复用 Dio 和 crypto 按 GitHub main 的同一提交校验文件、API 和清单。`npm run bundle` 同步生成 `mcp_server/update.json`。仅改已登记的指南时直接更新 main 即可。新增文件还要同步 Skill 中 `scripts/update_flutter_manager.mjs` 的固定列表。AI 按需更新先检查、锁定提交再备份和原路径替换，随后重载客户端并验证；不要为此新增项目写入工具。
- Skill 的操作步骤维护在 `references/command-guide.md`。构建对照 `buildManagedProject(viaMcp: true)`，项目分发对照 `uploadToPgyer`、`uploadToFir`，独立 APK 分发对照 `mcp_distribution.dart`。修改示例后运行 `mcp_server/test/tools.test.mjs`，通过本机模拟接口核对工具名和实际转发的 JSON 参数。
