import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'mcp_online_update.dart';

class McpAiSetupFiles {
  const McpAiSetupFiles({
    required this.serverPath,
    required this.skillPath,
    this.source = McpSource.bundled,
    this.commit,
    this.notice,
  });

  final String serverPath;
  final String skillPath;
  final McpSource source;
  final String? commit;
  final String? notice;
}

class McpInstallation {
  const McpInstallation(
    this.path,
    this.bundle, {
    this.backupPath,
    this.changed = true,
  });
  final String path;
  final McpBundle bundle;
  final String? backupPath;
  final bool changed;
}

class McpAiSetupService {
  McpAiSetupService({AssetBundle? bundle, this.online})
    : _bundle = bundle ?? rootBundle;

  final AssetBundle _bundle;
  final McpOnlineUpdate? online;
  Future<McpBundle>? _pending;

  static const skillFiles = [
    'SKILL.md',
    'agents/openai.yaml',
    'scripts/call_flutter_manager.py',
    'scripts/update_flutter_manager.mjs',
    'references/command-guide.md',
    'references/full-api.md',
    'references/tools.json',
    'references/flutter-ai-whisper.md',
  ];

  static String _path(String base, String relative) =>
      '$base${Platform.pathSeparator}${relative.replaceAll('/', Platform.pathSeparator)}';

  Future<McpBundle> _load() async {
    final files = <String, Uint8List>{};
    for (final name in [
      mcpServerName,
      for (final file in skillFiles) '$mcpSkillName/$file',
    ]) {
      final data = await _bundle.load(
        name == mcpServerName ? 'mcp_server/dist/$name' : 'codex_skills/$name',
      );
      files[name] = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
    }
    final embedded = McpBundle(files);
    final updater = online;
    return updater == null ? embedded : await updater.resolve(embedded);
  }

  Future<McpBundle> _snapshot() =>
      _pending ??= _load().whenComplete(() => _pending = null);

  /// Never update a client's executable as a side effect of exporting files.
  /// The selected AI client is responsible for installing and reloading them.
  Future<McpAiSetupFiles> prepare({
    required String directory,
    String serverPath = '',
    String skillPath = '',
  }) async {
    final bundle = await _snapshot();
    final prefix = _path(directory, 'bundle-');
    final dest = '$prefix${bundle.id.substring(0, 16)}';
    Future<bool> current(File file, String name) async =>
        await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file &&
        await file.length() == bundle.files[name]!.length &&
        (await sha256.bind(file.openRead()).first).toString() ==
            bundle.hashes[name];

    McpAiSetupFiles pair(String base) => McpAiSetupFiles(
      serverPath: _path(base, mcpServerName),
      skillPath: _path(base, mcpSkillName),
      source: bundle.source,
      commit: bundle.commit,
      notice: bundle.notice,
    );

    if (serverPath.isNotEmpty &&
        skillPath.isNotEmpty &&
        !serverPath.startsWith(prefix) &&
        await File(serverPath).exists() &&
        await current(
          File(_path(skillPath, 'references/tools.json')),
          mcpToolsPath,
        )) {
      var matches = await current(File(serverPath), mcpServerName);
      var complete = true;
      for (final name in skillFiles) {
        final file = File(_path(skillPath, name));
        if (!await file.exists()) {
          complete = false;
          break;
        }
        if (matches && !await current(file, '$mcpSkillName/$name')) {
          matches = false;
        }
      }
      if (complete && !matches && online == null) {
        final server = utf8.decode(
          await File(serverPath).readAsBytes(),
          allowMalformed: true,
        );
        matches =
            !server.contains('flutter_manager_list_projects') ||
            server.contains('get_store_profiles');
      }
      if (complete && matches) {
        return McpAiSetupFiles(
          serverPath: serverPath,
          skillPath: skillPath,
          source: bundle.source,
          commit: bundle.commit,
          notice: bundle.notice,
        );
      }
    }

    if (await FileSystemEntity.type(dest, followLinks: false) ==
        FileSystemEntityType.directory) {
      var matches = true;
      for (final name in bundle.files.keys) {
        if (!await current(File(_path(dest, name)), name)) {
          matches = false;
          break;
        }
      }
      if (matches) return pair(dest);
    }
    final parent = await Directory(directory).create(recursive: true);
    final fresh = await parent.createTemp(
      'bundle-${bundle.id.substring(0, 16)}-',
    );
    try {
      for (final entry in bundle.files.entries) {
        final file = File(_path(fresh.path, entry.key));
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.value, flush: true);
      }
      if (await FileSystemEntity.type(dest, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return pair((await fresh.rename(dest)).path);
      }
      return pair(fresh.path);
    } on Object {
      if (await fresh.exists()) await fresh.delete(recursive: true);
      rethrow;
    }
  }

  Future<McpInstallation> installServer(String directory) async {
    final snapshot = await _snapshot();
    return _install(
      Directory(directory),
      _path(directory, mcpServerName),
      snapshot,
      {mcpServerName: snapshot.files[mcpServerName]!},
    );
  }

  Future<McpInstallation> installSkill(
    String directory, {
    bool forMimo = false,
  }) async {
    final selected = Directory(directory);
    final root =
        selected.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ==
            mcpSkillName
        ? selected
        : Directory(_path(directory, mcpSkillName));
    final snapshot = await _snapshot();
    return _install(root, root.path, snapshot, {
      for (final name in skillFiles)
        name: snapshot.files['$mcpSkillName/$name']!,
      if (forMimo) ...{
        'locales/zh-CN.json': utf8.encode(
          '{"displayName":"Flutter Manager MCP","brief":"通过 MCP 控制本机 Flutter Manager 桌面应用"}',
        ),
        'locales/en-US.json': utf8.encode(
          '{"displayName":"Flutter Manager MCP","brief":"Control the local Flutter Manager app via MCP"}',
        ),
      },
    });
  }

  /// Manual installs touch only the fixed set of owned paths. Keep backups
  /// outside the skill and use .bak names to avoid a second discoverable skill.
  Future<McpInstallation> _install(
    Directory root,
    String installedPath,
    McpBundle snapshot,
    Map<String, List<int>> files,
  ) async {
    Future<void> checkDirectory(Directory dir) async {
      final type = await FileSystemEntity.type(dir.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw FileSystemException('安装目录不能是链接或文件', dir.path);
      }
    }

    await checkDirectory(root);
    final changes = <String, String?>{};
    final parents = <String>{};
    var hasExisting = false;
    for (final entry in files.entries) {
      final parts = entry.key.split('/');
      var path = root.path;
      for (final part in parts.take(parts.length - 1)) {
        path = _path(path, part);
        if (parents.add(path)) await checkDirectory(Directory(path));
      }
      final file = File(_path(root.path, entry.key));
      final kind = await FileSystemEntity.type(file.path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) {
        changes[entry.key] = null;
      } else if (kind == FileSystemEntityType.file) {
        hasExisting = true;
        if (entry.key == 'SKILL.md' &&
            !isFlutterManagerSkill(await file.readAsBytes())) {
          throw FileSystemException('该位置已有其他或无法识别的 Skill', file.path);
        }
        final hash = (await sha256.bind(file.openRead()).first).toString();
        if (hash != sha256.convert(entry.value).toString()) {
          changes[entry.key] = hash;
        }
      } else {
        throw FileSystemException('不能替换链接或非普通文件', file.path);
      }
    }
    if (changes.isEmpty) {
      return McpInstallation(installedPath, snapshot, changed: false);
    }
    if (hasExisting && snapshot.notice != null) {
      throw StateError('${snapshot.notice}，已保留现有安装，请稍后重试');
    }

    await root.create(recursive: true);
    final base = files.containsKey(mcpServerName) ? root : root.parent;
    final stage = await base.createTemp('.mcp-install-');
    Directory? backup;
    final replaced = <String>[];
    try {
      // Prepare and check all files before replacing any live file.
      for (final name in changes.keys) {
        final file = File(_path(stage.path, '$name.new'));
        await file.parent.create(recursive: true);
        await file.writeAsBytes(files[name]!, flush: true);
        if (changes[name] != null) {
          backup ??= await base.createTemp('.mcp-backup-');
          final previous = File(_path(backup.path, '$name.bak'));
          await previous.parent.create(recursive: true);
          await File(_path(root.path, name)).copy(previous.path);
          if ((await sha256.bind(previous.openRead()).first).toString() !=
              changes[name]) {
            throw StateError('安装文件已变化，请重试');
          }
        }
      }
      for (final name in changes.keys) {
        final target = File(_path(root.path, name));
        await checkDirectory(root);
        await checkDirectory(target.parent);
        await target.parent.create(recursive: true);
        final kind = await FileSystemEntity.type(
          target.path,
          followLinks: false,
        );
        if (changes[name] == null
            ? kind != FileSystemEntityType.notFound
            : kind != FileSystemEntityType.file ||
                  (await sha256.bind(target.openRead()).first).toString() !=
                      changes[name]) {
          throw StateError('安装文件已变化，请重试');
        }
        await File(_path(stage.path, '$name.new')).rename(target.path);
        replaced.add(name);
      }
      return McpInstallation(installedPath, snapshot, backupPath: backup?.path);
    } on Object catch (error) {
      final failed = <String>[];
      for (final name in replaced.reversed) {
        final target = File(_path(root.path, name));
        try {
          await checkDirectory(root);
          await checkDirectory(target.parent);
          // Do not undo a newer edit made after this file was installed.
          if (await FileSystemEntity.type(target.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              (await sha256.bind(target.openRead()).first).toString() !=
                  sha256.convert(files[name]!).toString()) {
            failed.add(name);
            continue;
          }
          if (changes[name] != null) {
            final original = await File(
              _path(backup!.path, '$name.bak'),
            ).copy(_path(stage.path, '$name.original'));
            await original.rename(target.path);
          } else {
            await target.delete();
          }
        } on FileSystemException {
          failed.add(name);
        }
      }
      if (failed.isNotEmpty) {
        throw StateError(
          [
            '$error',
            '未自动恢复 ${failed.join('、')}',
            if (backup != null) '原文件备份 ${backup.path}',
          ].join('\n'),
        );
      }
      rethrow;
    } finally {
      try {
        await stage.delete(recursive: true);
      } on FileSystemException {
        // A locked staging directory does not change the installation result.
      }
    }
  }
}

String buildFlutterManagerMcpConfig({
  required int port,
  required String token,
  required String serverPath,
}) => const JsonEncoder.withIndent('  ').convert({
  'mcpServers': {
    'flutter_manager': {
      'command': 'node',
      'args': [serverPath],
      'env': {
        'FLUTTER_MANAGER_HOST': '127.0.0.1',
        'FLUTTER_MANAGER_PORT': '$port',
        'FLUTTER_MANAGER_TOKEN': token,
      },
    },
  },
});

const mcpUpdateInstructions =
    '''请更新本机当前 AI 客户端的 Flutter Manager MCP Server 和 flutter-manager-mcp Skill，不运行、构建、上传或停止任何项目。

1. 从当前客户端的有效 stdio 配置和 Skills 目录定位已安装的 Server 绝对路径及 Skill。不得打印或发送连接 Token。先核对 Flutter Manager API v3 和当前工具清单。
2. 读取已安装 Skill 的在线更新指引。用 Node.js 18+ 在该目录执行 node scripts/update_flutter_manager.mjs --check --server "<已配置的 Server 绝对路径>"。仅当 haoyuanwu/flutter_manager 的 main 有兼容更新时，用同一脚本加 --apply --commit "<检查返回的完整提交>" --server "<同一路径>" 替代检查参数。保留备份和原路径，不改其他配置。若旧 Skill 缺少更新器，用新版 App 的 flutter_manager_export_mcp_bundle 导出到独立目录，用 flutter_manager_get_operation 查询到成功。仅在 result.source 为 github 且 tools.json 一致时使用导出的更新器，两步都追加 --skill-dir "<原 Skill 绝对路径>"。
3. 重新加载 Skill 和 MCP，实际调用 flutter_manager_get_capabilities，核对 apiVersion 为 3、客户端工具清单与 references/tools.json 一致，再调用 flutter_manager_list_projects 做只读验证。报告提交、变更、备份和验证结果。文件更新不等于客户端已重载。若客户端需要用户重启或新开会话，说明具体剩余步骤。''';

String buildMcpAiSetupInstructions({
  required int port,
  required String token,
  required String serverPath,
  required String skillPath,
  required String operatingSystem,
  String? source,
}) {
  final config = buildFlutterManagerMcpConfig(
    port: port,
    token: token,
    serverPath: serverPath,
  );
  return '''请帮我在当前 AI 工具中连接本机 Flutter Manager MCP，并安装配套 Skill。请直接完成本机可执行的配置操作。

本机信息：
- 系统：$operatingSystem
- Flutter Manager 地址：http://127.0.0.1:$port
- 接口仅监听本机，需要保持 Flutter Manager 运行。
- MCP Server 文件：${jsonEncode(serverPath)}
- Skill 源目录：${jsonEncode(skillPath)}
- 文件来源：${source ?? 'App 内置版本'}。缓存或内置版本不代表已确认线上最新，不用离线回退版本覆盖已有兼容安装。
- 命令选择指南：${jsonEncode('$skillPath${Platform.pathSeparator}references${Platform.pathSeparator}command-guide.md')}
- 本次只配置连接和 Skill，不运行、构建或停止项目。

请按顺序执行：
1. 确认你运行在这台电脑上，并可访问上述文件。远程或云端环境的 127.0.0.1 不是这台电脑，不要误报已连接。
2. 检查 Node.js 18+ 及 MCP Server 文件。识别当前 AI 客户端、已有配置与实际支持的配置格式，将下方 stdio 配置转换为客户端所需格式并合并进去。保留其他 MCP 服务、设置和 JSONC 注释；已有 flutter_manager 条目则更新，不要重复添加。
3. 读取 Skill 源目录中的 SKILL.md、references/command-guide.md 和 references/full-api.md，核对 references/tools.json 工具清单，把整个 flutter-manager-mcp 目录（包括 agents、scripts、references 及其他附属文件）安装到当前客户端支持的 Skills 目录。若源目录已经是有效安装位置则复用；已有不同内容时先保留备份，不覆盖其他 Skill。不要把连接 Token 写入 SKILL.md。若客户端没有 Skill 功能，请明确说明，并读取这些说明作为本次操作指引。
4. 先用下方 env 中的 Token，通过 Authorization: Bearer <Token> 请求 GET http://127.0.0.1:$port/health，检查 App 可达与鉴权。
5. 使用客户端支持的方式重新加载 MCP，调用 flutter_manager_get_capabilities，核对 apiVersion 为 3、客户端工具清单和 references/tools.json 一致，再调用 flutter_manager_list_projects 做只读验证。以上检查成功后才报告 MCP 已连接。HTTP 健康检查成功不等于客户端已加载 MCP。若需要用户重启客户端、新开会话或授予文件权限，请说明具体剩余步骤。
6. 学习命令选择指南。首次运行必须先让用户选择设备，之后复用已选设备。Flutter Debug 的普通界面修改优先 hot_reload，Dart 初始化变化用 hot_restart，原生代码、插件或启动参数变化用 rerun，依赖变化先 pub_get。异步操作查询 get_operation 至终态。商店只读，禁止删除、覆盖文件、写凭据和自定义脚本，不主动打包或上传。
7. 报告实际修改的 MCP 配置文件、Skill 和指南安装位置、文件来源以及验证结果。后续要求更新 Server 或 Skill 时，按 Skill 中的在线更新指引备份后原路径更新并重新加载验证。后续经我要求操作项目时，先结合改动和运行状态选择合适命令，再读取对应控制台反馈。不要仅因安装指南就运行或重启我的项目。

通用 MCP stdio 配置（按当前客户端格式适配，不要将 JSON 直接写入 TOML）：
```json
$config
```
'''
      .trim();
}
