# 项目运行和验证

先明确项目、设备和要验证的结果。只做接入配置、查日志或改文档时无需启动项目。运行前先看 `list_running_projects`、`get_runtime_status` 和 `list_console_tabs`。首次运行请用户选择 `list_devices` 返回的设备，即使只有一台也不自行选择。用户明确指定后复用该设备，优先真机，不能自动改用模拟器。

## 按改动选择命令

| 情况 | 命令 | 验证重点 |
| --- | --- | --- |
| Flutter Debug 会话中的布局、文案、颜色或普通 Dart 方法 | `hot_reload` | 保留运行时状态。回调改动需要再次触发 |
| `main()`、`initState()`、静态初始化、热重载被明确拒绝 | `hot_restart` | 会重置 Dart 内存状态。先说明影响 |
| Swift、Kotlin、原生桥接、插件注册、Manifest、Gradle、Podfile、渠道或运行模式 | `rerun` | 在同一设备重新编译和运行，确认新会话启动 |
| 已确认的依赖改动或 pubspec 资源声明变化 | `pub_get` 成功后按需 `rerun` | 分别检查依赖解析、构建和资源加载 |
| 没有对应会话且用户要求运行 | `run` | 明确 `deviceId`。运行模式用 `runMode`，支持 `debug` 或 `release` |
| 原生 Android 工程 | `run` 或 `rerun` | 选择在线安卓设备，核对 Gradle 变体、安装、启动及 Logcat |
| 用户明确要求构建安装包 | `build` | 轮询 `get_operation` 并核实产物路径、模式和版本 |

Flutter 热更新只用于 Debug 会话。Flutter Release 和原生 Android 均不接受热更新。参考 [Flutter 热重载机制](https://docs.flutter.dev/tools/hot-reload)。运行用单个 `flavor`，原生安卓的 `configure_project.runFlavor` 和打包多选 `flavors` 相互独立。不能把 `mode` 作为运行参数，也不能添加未声明的启动参数。

## 识别目标和结果

1. `list_devices` 会选中目标项目。若 `loading` 为真，待设备就绪后再次读取，沿用用户已选的设备 ID。不同设备可以同时运行。`run` 不替换已在运行的任务，`rerun` 会停止该设备的原任务。
2. `hot_reload`、`hot_restart`、`devtools` 和 `stop` 用 `tasks[].id` 作为 `taskId`。任务多时必须指定。DevTools 需要已就绪的 Flutter Debug VM Service。不要把 VM 地址里的认证信息发给用户。
3. 启动后用 `get_runtime_status` 核对 `runTaskId`、`runMode`、任务、VM Service 和日志。查单个控制台用 `tabId`。想看最新 4,000 个字符可传 `tailChars: 4000`，仅查状态传 0。`search_console` 按关键词取上下文。
4. 在发送热更新前记录当前 `cursor` 和 `logLength`。通过 `wait_for_runtime_change` 传回 `afterCursor`、`afterLogLength` 和 `timeoutMs`，建议 10 至 15 秒。`logTruncated` 为真时根据 `logStart` 和 `logLength` 重新定位。不要反复读全量日志。
5. 看到实际启动输出、VM 就绪或重载完成后再报告。命令已发送、任务仍运行、热重载完成、页面验收是不同阶段。遇到编译错误或任务提前退出时报告对应错误。直接在终端运行不会触发 Manager 的控制台窗口。检查 `openConsole` 与 `get_settings`，按需 `console_action` 打开对应标签。
