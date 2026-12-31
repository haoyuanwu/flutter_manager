# Flutter Manager

> 把 Flutter 开发里那些「不难、但特别容易打断思路」的小事，收进一个桌面工具。

**Flutter Manager** 是一个面向 **macOS / Windows** 的 Flutter 开发桌面管理工具。它把 FVM 多版本 SDK、项目运行调试、构建产物、控制台日志、APK 安装与第三方分发，放进同一个界面。

维护多个 Flutter 项目时，真正消耗注意力的往往不是写业务代码，而是反复确认环境：

- 这个项目用哪个 Flutter 版本？本机装了没有？
- 设备到底连上没有？
- 刚才那段报错，属于运行任务还是构建任务？
- 拿到测试包之后，该装到哪台手机、往哪里传？

这些步骤单独看都很小，项目一多就变成了每天的固定开销。Flutter Manager 想先把这些重复确认省掉。

<p align="center">
  <img src="docs/images/v1.3-overview.png" alt="Flutter Manager 新版概览" width="960" />
</p>


---

## 下载

前往 [下载最新正式版](https://github.com/haoyuanwu/flutter_manager/releases/latest)，在附件中选择对应安装包。此入口会随新版本发布自动更新。

| 平台 | 芯片 / 架构 | 安装包文件标识 |
|------|-------------|----------------|
| **Windows** | x64 | `*-windows-x64-setup.exe` |
| **macOS** | Apple Silicon（苹果芯片） | `*-arm64.dmg` |
| **macOS** | Intel（英特尔芯片） | `*-x86_64.dmg` |

历史版本请前往 [全部 Releases](https://github.com/haoyuanwu/flutter_manager/releases)。

---

## 功能一览

| 模块 | 做什么 |
|------|--------|
| **环境概览** | 一眼看清 FVM、全局 Flutter 版本、已安装 SDK 与缓存 |
| **SDK / FVM** | 下载、解压、设置全局版本；项目独立版本；镜像切换 |
| **项目管理** | 添加 Flutter 和原生安卓项目，修改版本、选择设备运行、多选渠道构建 |
| **控制台** | 多任务标签、日志搜索、Flutter 热重载和热重启、Gradle 输出与应用 Logcat |
| **产物中心** | 查找、删除和清理构建产物，一键上传蒲公英 / fir.im |
| **分发上传** | 选择本地 APK，分别用全局账号或项目账号上传到蒲公英和 fir.im |
| **APK 安装** | 不打开源码，三步把 APK 装到在线 Android 设备 |
| **签名与工具** | APK 签名、应用签名信息、Bugly 符号表上传 |
| **MCP（可选）** | 通过本机 AI 客户端管理 SDK 和项目、查运行日志、构建与分发、查商店进度 |

---

## 界面速览

### 概览：先看清当前环境

<p align="center">
  <img src="docs/images/v1.3-overview.png" alt="概览页" width="960" />
</p>

集中展示 FVM 版本、全局 Flutter 版本、已安装 SDK 与缓存，并提供打开目录、切换全局版本等入口。  
「全局版本」和「项目版本」分开表达——旧项目可能有依赖约束，新项目可能需要另一套 SDK。

> 以下为新版界面截图，业务 App Logo、本机路径和分发凭据已遮挡。截图中的 SDK 版本与历史安装包仅用于展示界面。

### Flutter 版本：管理全局与项目 SDK

<p align="center">
  <img src="docs/images/v1.3-flutter-versions.png" alt="Flutter 版本与安装状态" width="960" />
</p>

按 Stable、Beta、Dev 渠道查看版本，下载与管理 SDK，设置全局版本，并为不同项目选择独立 Flutter 环境。

### 项目管理：把一次开发流程串起来

<p align="center">
  <img src="docs/images/v1.3-projects.png" alt="项目管理，业务 App Logo 已遮挡" width="960" />
</p>

**Flutter 项目**

1. 添加本地 Flutter 项目，确认项目使用的 SDK  
2. 选择目标设备，运行项目  
3. 修改代码后热重载，必要时热重启或重新运行  
4. 按目标平台和构建选项生成产物，再到产物中心查看与分发  

**原生安卓项目**

1. 点击「添加项目」或拖入含 Gradle Wrapper 的工程根目录。检测到 Android 应用模块后，项目列表会显示「原生安卓」。
2. 在「打包版本」中编辑 `versionName` 和 `versionCode`，保存到应用模块的 `build.gradle` 或 `build.gradle.kts`。只修改 `defaultConfig` 中直接填写的值。由变量、脚本计算或渠道单独覆盖的版本请在工程中维护。
3. 选择已授权的 Android 设备。有多个渠道时选择一个运行渠道，点击「运行应用」。控制台先显示 Gradle 构建和安装输出，再显示当前应用进程的 Logcat。点击「停止运行」可结束应用和日志监听。
4. 在「构建与打包」中选择 APK 或 AAB、Debug 或 Release。已配置 `productFlavors` 的项目至少勾选一个打包渠道，多选时按勾选顺序依次构建。打包和运行的渠道选择相互独立。没有配置渠道的项目直接构建所选模式。Release 签名沿用工程配置。
5. 在产物中心查看、分发或删除应用模块 `build/outputs/apk` 和 `build/outputs/bundle` 中的安装包。「清理产物」会清空该模块整个 `build` 目录，包含构建缓存。

项目列表支持读取项目 Logo，收起后通过图标直接切换。运行模式支持 Debug / Release，默认 Debug。项目目录被移动后支持重新定位，也可删除失效记录。

<p align="center">
  <img src="docs/images/02-workflow.png" alt="功能流程示意" width="720" />
</p>

*功能流程示意，非产品界面截图。*

### 控制台：让每段输出都有归属

- 多任务 / 多项目 **标签隔离**，主窗口只显示当前选中标签  
- 搜索显示命中总数，回车逐条定位；滚动按真实文字布局计算  
- 关闭运行中的标签会先停止对应命令  
- 重新运行 / 热重启会清掉本轮旧输出，减少「这是刚才的报错还是现在的」困惑  

### 产物与分发：构建结束，接着交付

<p align="center">
  <img src="docs/images/v1.3-artifacts.png" alt="新版产物中心与分发" width="960" />
</p>

配置好凭据后，在产物中心选中安装包，上传到 **蒲公英** 或 **fir.im**。上传时可以按渠道点击「取消上传」，确认后可重新上传。文件发出后，点击「停止等待」只会停止查询结果，无法撤回平台已收到的安装包。

只有本地 APK 时，打开「工具 → 分发上传」，点击「选择 APK 文件」。两个平台默认使用全局账号，可在「分发平台配置」里直接填写，也可以分别选择已配置的项目账号。核对安装方式和应用信息后，点击对应平台的上传按钮。上传成功后可复制链接或打开下载页。选择项目账号不会切换项目或覆盖项目的下载地址。

APK 签名、应用签名信息、Bugly 符号表上传也有独立入口。

点击产物行右侧的删除图标，可核对并删除该产物及内容相同的副本。手动添加的外部文件只从列表移除。**清理产物**会删除当前项目的整个 `build` 目录，包括所有构建产物和缓存，不受搜索和筛选条件影响。

支持从项目已生成的 APK 列表选择签名包；签名成功后可选择保留或覆盖源文件，并记住处理方式。macOS 批量构建成功后可发送本地通知，点击通知打开产物目录。

> 可上传的文件格式以目标平台规则为准。截图中选中的是本地 DMG，仅用于展示入口。

### 发布提审与钥匙串授权

macOS 查版本时会先静默读取商店凭证。看到「待授权」时，可在「发布提审」或「设置 → 发布提审凭证」点击「授权读取凭证」。每个项目和通用配置分别授权。取消后不会自动重试，也不会切换到其他账号。

旧版凭证可按商店逐个授权，已授权的商店可以先查版本。全部可读后会自动合并，原记录保留。电脑登录密码只在 macOS 系统弹窗中输入，Flutter Manager 不保存它。

### APK 安装：拿到包之后不必先开源码

**选择 APK → 选择在线 Android 设备 → 点击安装。**

通过 ADB 获取设备，多设备时明确指定目标；离线 / 未授权设备会有提示。  
需要本机安装 Android SDK Platform-Tools，并为设备开启、授权 USB 调试。

---

## 可选：MCP 接入

Flutter Manager MCP v3 通过本机接口提供项目管理、运行、构建、签名、分发和商店只读查询。客户端可通过 `flutter_manager_get_capabilities` 获取当前支持的工具、操作和平台限制。

<p align="center">
  <img src="docs/images/v1.3-mcp.png" alt="本机 MCP 服务与一键接入 AI" width="960" />
</p>

在 MCP 页面点击「一键复制接入说明」，将内容交给本机 AI 客户端。需要 Node.js 18+，并保持 Flutter Manager 运行。首次运行项目时，由用户选择设备。后续操作可复用该设备。

- 一键接入、手动下载 Server 和安装 Skill 时，App 会从本仓库 `main` 获取与当前接口兼容的文件并显示来源。离线时可使用缓存或内置文件完成首次安装。
- 已安装后可让 AI「检查 Flutter Manager MCP 和 Skill 更新」或「更新 Flutter Manager MCP 和 Skill」。也可在 MCP 页面点击「复制更新指令」。检查只读，更新会先备份，保留原路径，再重载客户端并做只读验证。修改指南无需重新打包 App，新增 App 接口仍需升级桌面端。
- 通过本机 stdio Server 访问 App 的 `127.0.0.1` 接口。App、Server 和 Skill 采用同一份参数清单。升级后需更新配套文件并重新加载客户端工具。
- 可管理 Flutter 和原生 Android 工程、查看 SDK 和依赖、选择设备、调试、检索控制台与日志、检查安装包、构建、签名和安装。长任务返回操作 ID，可跟踪进度、结果和支持取消的任务。
- 华为、荣耀、OPPO、vivo、小米、应用宝只开放查询。蒲公英、fir.im 和 Bugly 仅按明确请求使用现有账号分发。MCP 不提供删除、覆盖已有文件、修改凭据或执行自定义脚本的入口。构建跳过自动清理和符号上传。

完整接口见 [Skill 工具指南](fvm_manager/codex_skills/flutter-manager-mcp/references/full-api.md)。配置示例与 Skill 安装说明见 [`fvm_manager/mcp_server/README.md`](fvm_manager/mcp_server/README.md)。

---

## 设计上在意的三件事

<p align="center">
  <img src="docs/images/03-architecture.png" alt="实现结构示意" width="640" />
</p>

1. **操作要有明确上下文** —— 当前项目、设备、SDK、任务标签，都不能依赖含糊的默认值  
2. **界面状态要跟真实进程对应** —— 启动、运行、停止、启动中停止，都要能解释；关闭标签要知道命令是否还在跑  
3. **输出应该帮人做判断** —— 哪个任务的日志、命中第几处、这轮运行从哪开始  

---

## 技术栈

- **Flutter Desktop**（macOS / Windows）
- **Riverpod** 状态管理与依赖注入
- **Freezed** 不可变模型
- **Dio** 下载，**archive** 解压
- 多窗口控制台（desktop multi-window）
- 底层仍依赖 **FVM / Flutter / ADB** 与各平台构建工具

---

## 开发与构建

macOS 发版已脚本化：本地预览并推送版本，GitHub 自动完成测试、双架构打包、上传和下载校验，详见 [发布说明](fvm_manager/scripts/RELEASING.md)。

```bash
cd fvm_manager
flutter pub get
dart run build_runner build
flutter run -d windows   # 或 macos
```

若网络无法直连 pub.dev，可先配置可用的 Dart Pub 镜像再解析依赖。

> 本工具需要执行 FVM/Dart 子进程并读写 FVM 缓存，因此 macOS 构建未启用 App Sandbox。

### 使用前的环境要求

| 能力 | 需要 |
|------|------|
| Flutter SDK / Flutter 项目 | 已安装 FVM（App 可协助安装/修复） |
| 原生安卓项目 | 工程自带 Gradle Wrapper、兼容的 JDK 与 Android SDK。运行还需 ADB 和已授权的设备，无需安装 FVM |
| 运行 / 构建 | 对应平台工具（Android SDK / Xcode / Windows 构建工具等） |
| APK 安装 | Android SDK Platform-Tools（ADB）+ 设备 USB 调试授权 |
| 第三方分发 | 对应平台的 API Key / Token。独立工具上传到 fir.im 还需 Android SDK Build-Tools 读取 APK 包名和版本 |

图形界面不会替代 Xcode、Android SDK 或 Windows 构建工具，也不支持任意交叉编译；它只是让已有能力更容易用。

---

## 说明

- 构建、下载速度仍取决于本机环境与网络 / 镜像服务  
- 可上传的分发格式、安装分发规则以蒲公英 / fir.im 等平台为准  
---

## 后续想继续打磨

- 大量日志的展示性能（落盘与按需加载）
- 异常信息表达
- 跨平台环境差异带来的使用体验

如果你也同时维护多个 Flutter 项目，最想先省掉哪一步重复操作？欢迎提 Issue 交流。
