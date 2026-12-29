import 'dart:io';

import '../domain/project_models.dart';

/// 只读 Gradle 文件识别工程。选择目录、刷新和扫描产物都不执行构建脚本。
class AndroidGradleProject {
  AndroidGradleProject._(this.root, this.module, this.name, this.script);

  final String root;
  final String module;
  final String name;
  final AndroidGradleScript script;

  String get modulePath => module.isEmpty
      ? root
      : [root, ...module.split(':')].join(Platform.pathSeparator);

  FlutterProject toProject() => FlutterProject(
    name: name,
    path: root,
    lastOpened: DateTime.now(),
    nativeAndroidModule: module,
    hasAndroid: true,
    androidFlavors: script.flavors,
    androidBuildTypes: {'debug', 'release', ...script.buildTypes}.toList(),
    bugly: BuglyUploadConfig(
      bundleId: script.applicationId ?? '',
      version: script.versionName ?? '',
      buildNo: script.versionCode ?? '',
    ),
  );

  static Future<AndroidGradleProject?> find(String root) async {
    if (await File('$root/pubspec.yaml').exists()) return null;
    final settings = await _gradleFile(root, 'settings');
    final text = settings == null
        ? ''
        : _withoutComments(await settings.readAsString());
    final name =
        RegExp(
          r'''rootProject\.name\s*=\s*["']([^"'\r\n]+)["']''',
        ).firstMatch(text)?[1] ??
        Directory(
          root,
        ).uri.pathSegments.where((part) => part.isNotEmpty).lastOrNull ??
        'Android';
    final modules = <String>{'app', ''};
    for (final include in RegExp(
      r'\binclude\s*(?:\(([^)]*)\)|([^\r\n;]+))',
    ).allMatches(text)) {
      for (final match in RegExp(
        r'''['"]:?((?:[\w-]+:)*[\w-]+)['"]''',
      ).allMatches(include[1] ?? include[2]!)) {
        modules.add(match[1]!);
      }
    }
    AndroidGradleProject? selected;
    for (final module in modules) {
      var path = root;
      var linked = false;
      if (module.isNotEmpty) {
        for (final component in module.split(':')) {
          path += '${Platform.pathSeparator}$component';
          if (await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.directory) {
            linked = true;
            break;
          }
        }
      }
      if (linked) continue;
      final script = await AndroidGradleScript.read(path);
      if (script == null || !script.isApplication) continue;
      final project = AndroidGradleProject._(root, module, name, script);
      if (module == 'app' || module.isEmpty) return project;
      if (selected != null) {
        throw Exception(
          '发现多个 Android 应用模块（${selected.module}、$module），无法确定要管理的应用。',
        );
      }
      selected = project;
    }
    return selected;
  }
}

Future<File?> _gradleFile(String directory, String name) async {
  for (final suffix in ['gradle', 'gradle.kts']) {
    final file = File('$directory${Platform.pathSeparator}$name.$suffix');
    if (await file.exists()) return file;
  }
  return null;
}

/// 同时读取 Groovy 和 Kotlin DSL。只解析字面量，保留原文位置供精确替换。
class AndroidGradleScript {
  AndroidGradleScript._(this.file, this.source, this._clean);

  final File file;
  final String source;
  final String _clean;
  late final _Block _root = _Block('', _clean, 0);
  late final _Block? _android = _root.child('android');
  late final _Block? _defaults = _android?.child('defaultConfig');

  static Future<AndroidGradleScript?> read(String path) async {
    final file = await _gradleFile(path, 'build');
    if (file == null) return null;
    final source = await file.readAsString();
    return AndroidGradleScript._(file, source, _withoutComments(source));
  }

  bool get isApplication {
    if (_android == null ||
        RegExp(
          r'''['"]com\.android\.library['"]|libs\.plugins\.android\.library\b''',
        ).hasMatch(_clean)) {
      return false;
    }
    final plugin = RegExp(
      r'''(?:id\s*(?:\(\s*)?|apply\s+plugin\s*:\s*)["']com\.android\.application["']|alias\s*\(\s*[\w.]+\.android\.?application\s*\)''',
      caseSensitive: false,
    );
    return plugin.hasMatch(_clean) ||
        (_defaults != null &&
            RegExp(r'\bapplicationId\b').hasMatch(_defaults.direct));
  }

  String? get applicationId =>
      _defaults?.string('applicationId') ?? _android?.string('namespace');
  String? get versionName => _defaults?.string('versionName');
  String? get versionCode =>
      _defaults?.value('versionCode', number: true)?.text;

  List<String> get buildTypes => _names('buildTypes').keys.toList();

  Map<String, _Block> _names(String section) {
    final container = _android?.child(section);
    if (container == null) return {};
    // Kotlin 的 create("demo") 和 val demo by creating 都可以省略配置块。
    final blocks = [...container.children];
    for (final match in RegExp(
      r'''(?:^|[;\n}])\s*(?:(?:create|maybeCreate|register)\s*\(\s*["']([\w-]+)["']\s*\)|val\s+([\w-]+)\s+by\s+creating)[ \t]*(?=;|\r?$)''',
      multiLine: true,
    ).allMatches(container.direct)) {
      blocks.add(
        _Block(match[1] ?? match[2]!, '', container.offset + match.start),
      );
    }
    blocks.sort((a, b) => a.offset.compareTo(b.offset));
    return {
      for (final block in blocks)
        if (block.name.isEmpty &&
            section == 'productFlavors' &&
            file.path.endsWith('.kts'))
          ..._mapLoopFlavors(container, block)
        else if (block.name.isNotEmpty &&
            !const {
              'all',
              'configureEach',
              'forEach',
              'matching',
              'if',
              'else',
            }.contains(block.name))
          block.name: block,
    };
  }

  /// 只展开 for ((key, value) in map) 中直接调用 create(key) 的静态映射。
  /// 保留创建块本身，使循环生成的渠道也参与后面的维度组合。
  Map<String, _Block> _mapLoopFlavors(_Block container, _Block loop) {
    final before = container.direct.substring(
      0,
      loop.offset - container.offset,
    );
    final binding = RegExp(
      r'\bfor\s*\(\s*\(\s*(\w+)\s*,\s*\w+\s*\)\s+in\s+(\w+)\s*\)\s*\{$',
    ).firstMatch(before);
    if (binding == null) return {};

    final create = RegExp(
      '(?:^|[;\\n}])\\s*(?:create|maybeCreate|register)\\s*\\(\\s*${binding[1]}\\s*\\)\\s*\\{',
    ).firstMatch(loop.direct);
    if (create == null) return {};
    final config = loop.children
        .where((child) => child.offset == loop.offset + create.end)
        .firstOrNull;
    if (config == null) return {};

    final entries = RegExp(
      '\\bval\\s+${binding[2]}\\s*=\\s*mapOf\\s*'
      r'(?:<[^(){}]+>\s*)?\(([^()]*)\)[ \t]*(?=;|\r?$)',
      multiLine: true,
    ).firstMatch(before.substring(0, binding.start))?[1]?.trim();
    if (entries == null) return {};

    final pair = RegExp(
      r'\s*"([\w-]+)"\s+to\s+(?:"(?:\\.|[^"\\])*"|[^,"\s]+)\s*(?:,|$)',
    );
    final flavors = <String, _Block>{};
    for (var start = 0; start < entries.length;) {
      final match = pair.matchAsPrefix(entries, start);
      if (match == null) return {}; // 动态键不能安全地推断，避免只列出部分渠道。
      flavors[match[1]!] = config;
      start = match.end;
    }
    return flavors;
  }

  List<String> get flavors {
    final entries = _names('productFlavors');
    final grouped = <String, List<String>>{};
    for (final entry in entries.entries) {
      final dimension = entry.value.string('dimension') ?? '';
      (grouped[dimension] ??= []).add(entry.key);
    }
    if (grouped.length < 2 || grouped.containsKey('')) {
      return entries.keys.toList();
    }
    // Gradle 会按 flavorDimensions 声明顺序组合各维度。
    final order = <String>{};
    for (final line in RegExp(
      r'\bflavorDimensions\b(?:[ \t+.\w=]*\([^)]*\)|[^\r\n;]*)',
    ).allMatches(_android!.direct)) {
      for (final name in RegExp(r'''["']([^"']+)["']''').allMatches(line[0]!)) {
        if (grouped.containsKey(name[1])) order.add(name[1]!);
      }
    }
    order.addAll(grouped.keys);
    var variants = [''];
    for (final dimension in order) {
      variants = [
        for (final previous in variants)
          for (final value in grouped[dimension]!)
            previous.isEmpty
                ? value
                : '$previous${value[0].toUpperCase()}${value.substring(1)}',
      ];
    }
    return variants;
  }

  Future<void> updateVersion(String version, String buildNo) async {
    if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._+-]*$').hasMatch(version)) {
      throw Exception('versionName 请输入如 1.0、1.2.3 或 1.2.3-beta 的版本名。');
    }
    final code = int.tryParse(buildNo);
    if (code == null ||
        code <= 0 ||
        code > 2100000000 ||
        !RegExp(r'^[1-9]\d*$').hasMatch(buildNo)) {
      throw Exception('versionCode 必须是 1 到 2100000000 之间的整数。');
    }
    final nameField = _defaults?.value('versionName');
    final codeField = _defaults?.value('versionCode', number: true);
    if (nameField == null ||
        codeField == null ||
        _root.children.where((b) => b.name == 'android').length != 1 ||
        _android!.children.where((b) => b.name == 'defaultConfig').length !=
            1) {
      throw Exception(
        '请在 ${file.path} 中修改版本。仅支持 defaultConfig 中直接填写的 versionName 和 versionCode，未更改文件。',
      );
    }
    var updated = source;
    final edits = [nameField, codeField]
      ..sort((a, b) => b.offset.compareTo(a.offset));
    for (final field in edits) {
      updated = updated.replaceRange(
        field.offset,
        field.offset + field.text.length,
        field == nameField ? version : buildNo,
      );
    }
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.readAsString() != source) {
      throw Exception('Gradle 配置已变化或为链接，请刷新项目信息后再试。');
    }
    if (updated != source) await file.writeAsString(updated, flush: true);
  }
}

final _stringsAndComments = RegExp(
  r"'''[\s\S]*?'''|"
  r'''"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|//[^\n\r]*|/\*[\s\S]*?\*/''',
);

String _withoutComments(String source) =>
    source.replaceAllMapped(_stringsAndComments, (match) {
      final value = match[0]!;
      if (value.startsWith('/') ||
          value.startsWith("'''") ||
          value.startsWith('"""')) {
        return value.replaceAll(RegExp(r'[^\r\n]'), ' ');
      }
      return value;
    });

class _Block {
  _Block(this.name, this.body, this.offset);
  final String name;
  final String body;
  final int offset;
  late final List<_Block> children = _parseChildren();
  late final String direct = _directText();

  _Block? child(String name) =>
      children.where((b) => b.name == name).firstOrNull;

  List<_Block> _parseChildren() {
    final result = <_Block>[];
    final headerPattern = RegExp(
      r'''(?:(?:create|maybeCreate|register|getByName|named)\s*\(\s*["']([\w-]+)["']\s*\)|val\s+([\w-]+)\s+by\s+(?:creating|getting)|([\w-]+))\s*$''',
    );
    final masked = body.replaceAllMapped(
      _stringsAndComments,
      (match) => ' ' * match[0]!.length,
    );
    var depth = 0;
    var start = 0;
    var previousEnd = 0;
    var header = '';
    for (final brace in RegExp('[{}]').allMatches(masked)) {
      if (brace[0] == '{') {
        if (depth++ == 0) {
          start = brace.end;
          final before = body.substring(previousEnd, brace.start);
          final match = headerPattern.firstMatch(before);
          header = match?[1] ?? match?[2] ?? match?[3] ?? '';
        }
      } else if (--depth == 0) {
        result.add(
          _Block(header, body.substring(start, brace.start), offset + start),
        );
        previousEnd = brace.end;
      }
    }
    return result;
  }

  String _directText() {
    final out = StringBuffer();
    var at = 0;
    for (final child in children) {
      final start = child.offset - offset;
      out.write(body.substring(at, start));
      out.write(' ' * child.body.length);
      at = start + child.body.length;
    }
    out.write(body.substring(at));
    return out.toString();
  }

  String? string(String key) => value(key)?.text;

  ({int offset, String text})? value(String key, {bool number = false}) {
    final prefix = '(?:^|[;\\n])[ \\t]*$key\\b';
    if (RegExp(prefix, multiLine: true).allMatches(direct).length != 1) {
      return null;
    }
    final literal = number ? r'(\d+)' : r'''["']([^"'\r\n$\\]*)["']''';
    final match = RegExp(
      '($prefix[ \\t]*(?:=[ \\t]*)?(?:\\([ \\t]*)?)$literal'
      r'[ \t]*\)?[ \t]*(?=;|\r?$)',
      multiLine: true,
    ).firstMatch(direct);
    if (match == null) return null;
    return (
      offset: offset + match.start + match[1]!.length + (number ? 0 : 1),
      text: match[2]!,
    );
  }
}
