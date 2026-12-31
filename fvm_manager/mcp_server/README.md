# Flutter Manager MCP Server

这个目录是 Flutter Manager 的独立 MCP Server。

AI 软件通过 MCP 调用本服务，本服务再转发到 Flutter Manager App 内置的本地 HTTP 接口。

```text
AI 软件
  ↓ MCP stdio
mcp_server
  ↓ http://127.0.0.1:17891
Flutter Manager App
```

## 打包后的 App

推荐打开「MCP 服务 → 一键接入 AI」，点击「一键复制接入说明」。App 会从 [GitHub main](https://github.com/haoyuanwu/flutter_manager/tree/main/fvm_manager) 获取与本机接口兼容的 MCP Server、Skill 和命令选择指南，准备到独立目录并开启本机接口。将复制内容粘贴给能访问本机文件的 AI 工具，AI 可按说明合并 MCP 配置、安装 Skill 并验证连接。部分客户端需要重启后才能加载新配置。

命令选择指南位于 Skill 的 `references/command-guide.md`，区分普通 Flutter UI 修改的热重载、Dart 初始化变化的热重启、原生代码或插件变化后的重新运行，以及依赖、资源和构建相关命令。接入本身只做配置和只读验证，不会启动或重启项目。

也可以展开「手动配置」：

安装 Flutter Manager 后，不需要复制项目源码：

1. 打开「MCP 服务」。
2. 在「手动配置 → MCP Server」点击「下载到指定目录」。
3. 选择一个长期保留的目录。
4. App 将校验通过的 `flutter-manager-mcp.mjs` 写入该目录并保存路径。已存在且内容不同的文件会先备份。
5. 从页面复制 OpenCode、Crush 或 Codex 配置。

目标电脑仍需安装 Node.js 18 或更高版本。

### 下载 Skill

Skill 用于告诉 AI 什么时候以及如何调用 Flutter Manager，不能代替 MCP Server 配置。

在 App 的「MCP 服务 → 手动配置 → Skill」中可以直接点击：

- 「安装到 Codex」：自动写入 Codex 全局 Skills 目录。
- 「安装到 OpenCode」：自动写入 OpenCode 全局 Skills 目录。
- 「安装到 Xiaomi MiMo」：自动写入 MiMo 全局 Skills 目录，并生成 `locales/zh-CN.json`、`locales/en-US.json` 展示信息。
- 「选择其他目录」：用于项目级或自定义安装位置。

默认目录：

- Codex（macOS/Linux）：`~/.codex/skills`
- Codex（Windows）：`%USERPROFILE%\.codex\skills`
- OpenCode（macOS/Linux）：`~/.config/opencode/skills`
- OpenCode（Windows）：`%USERPROFILE%\.config\opencode\skills`
- Xiaomi MiMo（macOS/Linux）：`~/.config/mimocode/skills`
- Xiaomi MiMo（Windows）：`%USERPROFILE%\.config\mimocode\skills`

安装目录包含 `SKILL.md`、`agents/openai.yaml`、`scripts/call_flutter_manager.py`、`scripts/update_flutter_manager.mjs` 和完整的 `references/`。其中 `references/tools.json` 与 App 的 HTTP 参数校验共用。升级时一键接入会为旧版本准备独立目录，保留旧文件。请确认客户端使用新 Server 路径和同一版本的 Skill。

安装完成后重启对应 AI 工具（含 Xiaomi MiMo）。完整使用需要同时完成：

1. 下载 MCP Server。
2. 开启 App 的 MCP 控制接口。
3. 配置 AI 工具的 MCP Server。
4. 下载 Skill 到 AI 工具的 Skills 根目录。

### 更新已安装的组件

向已接入的 AI 发送「检查 Flutter Manager MCP 和 Skill 更新」只比较版本。要实际更新，发送「更新 Flutter Manager MCP 和 Skill」，也可使用「复制更新指令」。支持只更新其中一个组件。AI 按 [Skill 的在线更新步骤](../codex_skills/flutter-manager-mcp/SKILL.md#在线更新) 检查并锁定同一次提交，备份差异文件后在原路径安装，再重载客户端、核对工具清单并查询项目列表。客户端要求重启时，需要重启或新开会话后再验证。

- App 一键接入、手动安装及 `export_mcp_bundle` 使用同一套校验。导出只准备独立副本。App 显示文件来源、提交短号和必要的提示。GitHub 不可用、校验失败或接口不兼容时，按已校验的缓存、内置文件顺序回退，不用回退文件覆盖已有安装。AI 更新器遇到这些情况会保留当前版本。
- 更新器只读取固定仓库的公共文件，按 Git 对象、Server SHA-256、工具清单和 API 版本校验。连接 Token 不用于下载。它只在本机维护客户端组件，MCP 项目工具没有获得覆盖文件或执行任意脚本的权限。
- 如果旧版 Skill 缺少更新器，先从已支持在线更新的 App 导出配套文件。旧版桌面端要升级一次才能使用界面入口。已装有新版 Skill 的 AI 可以独立检查和更新兼容的文件。

## 1. 在 App 里开启 MCP 服务

打开 Flutter Manager：

1. 左侧进入「MCP 服务」
2. 打开「启用 MCP 控制接口」
3. 记下页面里的：
   - 端口，默认 `17891`
   - Token

App 只监听 `127.0.0.1`，不会开放到局域网。

## 2. 开发时同步 Server 和 Skill

在 `fvm_manager/mcp_server` 下执行以下命令。首次安装依赖用 `npm ci`。

```sh
npm run build
npm run bundle
npm test
```

`src/extended_tools.ts` 定义工具名称、参数、可选操作和只读标记。`build` 生成 `dist/*.js` 和 [Skill 参数清单](../codex_skills/flutter-manager-mcp/references/tools.json)。`bundle` 生成内置单文件 `dist/flutter-manager-mcp.mjs`，随后 `postbundle` 自动生成 `update.json`。不要手动编辑生成文件。

- 只改已登记的 Skill 文档时，验证后将改动推送到 `main` 即可。无需生成新的清单或发布桌面安装包。新增配套文件要同步登记 `McpAiSetupService.skillFiles`、`pubspec.yaml` 和更新脚本的文件列表。
- 修改兼容的 Server 实现时，执行上面的命令，连同生成文件一起推送到 `main`。下载端从同一提交取文件，拒绝把不同版本的 Server 和接口清单混用。改动 App 业务逻辑、API 版本或工具参数时，仍需同步更新并发布桌面 App。

## 3. 配置 AI 软件

在支持 MCP 的 AI 软件里添加一个 MCP Server。

### Codex

合并到当前 `CODEX_HOME` 的 `config.toml`，默认位置为 `~/.codex/config.toml`。已有同名条目时更新原条目，保留其他服务和环境变量。使用 App 生成的实际路径和连接信息，勿把 Token 提交到仓库。

```toml
[mcp_servers.flutter_manager]
command = "node"
args = ["/path/to/flutter-manager-mcp.mjs"]

[mcp_servers.flutter_manager.env]
FLUTTER_MANAGER_HOST = "127.0.0.1"
FLUTTER_MANAGER_PORT = "17891"
FLUTTER_MANAGER_TOKEN = "<来自本机 App 的 Token>"
```

### OpenCode

全局配置文件：

- macOS/Linux：`~/.config/opencode/opencode.json`
- Windows：`%USERPROFILE%\.config\opencode\opencode.json`

将 `mcp.flutter_manager` 合并到已有配置，不要覆盖其他 OpenCode 设置：

```json
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {
    "flutter_manager": {
      "type": "local",
      "command": [
        "node",
        "<MCP Server 路径>/flutter-manager-mcp.mjs"
      ],
      "enabled": true,
      "timeout": 30000,
      "environment": {
        "FLUTTER_MANAGER_PORT": "17891",
        "FLUTTER_MANAGER_TOKEN": "把 App 页面里的 Token 粘贴到这里"
      }
    }
  }
}
```

配置后重启 OpenCode，可执行 `opencode mcp list` 检查连接状态。

### Xiaomi MiMo

配置文件：

- macOS/Linux：`~/.config/mimocode/mimocode.jsonc`
- Windows：`%USERPROFILE%\.config\mimocode\mimocode.jsonc`

将下列条目合并进顶层 `mcp` 段（不要覆盖已有 MCP 服务）：

```jsonc
{
  "mcp": {
    "flutter_manager": {
      "type": "local",
      "command": ["node", "<MCP Server 路径>/flutter-manager-mcp.mjs"],
      "environment": {
        "FLUTTER_MANAGER_PORT": "17891",
        "FLUTTER_MANAGER_TOKEN": "把 App 页面里的 Token 粘贴到这里"
      },
      "enabled": true
    }
  }
}
```

配置后重启 Xiaomi MiMo 或新开会话生效。

### 其他支持 `mcpServers` 的 AI 工具

示例配置：

```json
{
  "mcpServers": {
    "flutter-manager": {
      "command": "node",
      "args": [
        "<MCP Server 路径>/flutter-manager-mcp.mjs"
      ],
      "env": {
        "FLUTTER_MANAGER_PORT": "17891",
        "FLUTTER_MANAGER_TOKEN": "把 App 页面里的 Token 粘贴到这里"
      }
    }
  }
}
```

如果你修改了 App 里的端口，也要同步修改 `FLUTTER_MANAGER_PORT`。

## 4. MCP API v3

重新加载客户端后，先调用 `flutter_manager_get_capabilities`，核对 `apiVersion` 为 3 和实际工具列表，再用 `flutter_manager_list_projects` 验证只读连接。单独访问 HTTP `/health` 只能确认本机接口和鉴权。Server 会在执行写操作前重新核对 App 版本和命令，以免旧版 App 忽略新参数。

[完整工具指南](../codex_skills/flutter-manager-mcp/references/full-api.md) 列出项目、设备、运行与控制台、依赖、环境、构建、签名、分发、六家商店和设置接口。运行前先让用户选择设备，后续复用。命令选择参考[验证指南](../codex_skills/flutter-manager-mcp/references/command-guide.md)。运行状态调试还可参考 [Flutter AI Whisper](../codex_skills/flutter-manager-mcp/references/flutter-ai-whisper.md)。

- 长任务返回 `operationId`，使用 `flutter_manager_get_operation` 查询到 `success`、`failed` 或 `cancelled`。一次限一个写操作，慢查询可并行。进度、分项结果和取消边界见工具指南。
- 商店只读。禁止删除、清理、覆盖文件、编辑凭据和执行自定义脚本。MCP 构建跳过自动清理和自动上传符号，独立输出保留之前导出的文件。Flutter、Gradle、依赖解析等常规工具仍会更新各自的缓存和生成文件。
- 仅按明确要求使用已配置的账号分发。商店账号按项目和通用配置隔离。待授权时在 App 内处理，不自动重试上传。
- 本机 HTTP 仅支持 `POST /tools/<短名>` 和 JSON 对象。鉴权使用现有 Bearer Token。MCP Server、App 和脚本都校验参数，不接受未知命令、额外字段或受限操作。

## 5. 本机验证与排查

在 `fvm_manager` 目录进行离线参数查询和开发回归。联调测试会启动临时回环端口，使用隔离项目和模拟平台，不会启动真机、打包或对外分发。

```sh
python3 codex_skills/flutter-manager-mcp/scripts/call_flutter_manager.py --list-tools
python3 codex_skills/flutter-manager-mcp/scripts/call_flutter_manager.py --describe query_store_versions
python3 -m unittest discover -s scripts/tests -p 'test_mcp*.py'
FLUTTER_MANAGER_MCP_INTEGRATION=1 flutter test --no-pub test/mcp_ai_setup_service_test.dart test/mcp_online_update_test.dart test/mcp_extended_api_test.dart
flutter test --no-pub test/widget_test.dart --name 'MCP quick setup'
```

- **连接失败**　检查 App 是否运行、本机接口端口是否被占用、Node.js 路径和客户端加载的 Server 路径。
- **返回 401**　核对本机 App 与客户端的端口和认证配置，避免重置 Token。不要把连接信息写到 Skill 或日志。
- **工具列表未更新**　核对 App 和 Server 是否都已更新，重新加载客户端或开启新会话。安装 Skill 本身不会改变客户端已经加载的工具。
