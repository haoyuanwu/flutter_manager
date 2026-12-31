import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

const mcpServerName = 'flutter-manager-mcp.mjs';
const mcpSkillName = 'flutter-manager-mcp';
const mcpToolsPath = '$mcpSkillName/references/tools.json';

bool isFlutterManagerSkill(List<int> bytes) => RegExp(
  r'^---\r?\nname:[ \t]+flutter-manager-mcp[ \t]*\r?\n',
).hasMatch(utf8.decode(bytes));

enum McpSource { github, cache, bundled }

/// One coherent snapshot. Only paths provided by the embedded app are admitted.
class McpBundle {
  McpBundle(
    this.files, {
    this.source = McpSource.bundled,
    this.commit,
    this.notice,
  });

  final Map<String, Uint8List> files;
  final McpSource source;
  final String? commit;
  final String? notice;

  late final hashes = files.map(
    (name, bytes) => MapEntry(name, sha256.convert(bytes).toString()),
  );

  late final id = sha256.convert(utf8.encode(jsonEncode(hashes))).toString();
}

typedef McpDownload =
    Future<Uint8List> Function(Uri uri, int limit, CancelToken cancel);

class McpOnlineUpdate {
  McpOnlineUpdate({
    required this.apiVersion,
    required this.download,
    this.cacheDirectory,
    this.timeout = const Duration(seconds: 10),
  });

  final int apiVersion;
  final McpDownload download;
  final Directory? cacheDirectory;
  final Duration timeout;

  static const _repo = 'haoyuanwu/flutter_manager';
  static const _api = 'https://api.github.com/repos/$_repo';
  static const _infoPath = 'fvm_manager/mcp_server/update.json';
  static const _treeLimit = 4 * 1024 * 1024;
  static const _cacheLimit = 8 * 1024 * 1024;
  static final _sha = RegExp(r'^[a-f0-9]{40}$');
  static String _remotePath(String name) => name == mcpServerName
      ? 'fvm_manager/mcp_server/dist/$name'
      : 'fvm_manager/codex_skills/$name';

  static int _limit(String name) => switch (name) {
    mcpServerName => 3 * 1024 * 1024,
    _infoPath => 4096,
    _ => 256 * 1024,
  };

  // Do not forward the local MCP Authorization header or follow remote redirects.
  static McpDownload http(Dio dio) => (uri, limit, cancel) async {
    final response = await dio.getUri<ResponseBody>(
      uri,
      cancelToken: cancel,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: false,
        validateStatus: (status) => status == 200,
        receiveDataWhenStatusError: false,
        receiveTimeout: const Duration(seconds: 5),
        headers: {
          HttpHeaders.authorizationHeader: null,
          HttpHeaders.cookieHeader: null,
          HttpHeaders.userAgentHeader: 'Flutter-Manager-MCP',
          HttpHeaders.acceptHeader: uri.path.contains('/git/blobs/')
              ? 'application/vnd.github.raw+json'
              : 'application/json, */*',
        },
      ),
    );
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.data!.stream) {
      if (bytes.length + chunk.length > limit) {
        throw const FormatException('更新文件过大');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  };

  Future<McpBundle> resolve(McpBundle embedded) async {
    final cache = cacheDirectory == null
        ? null
        : File(
            '${cacheDirectory!.path}${Platform.pathSeparator}online-v1-${embedded.id.substring(0, 16)}.json',
          );
    final previous = cache == null ? null : await _readCache(cache, embedded);
    final cancel = CancelToken();
    String notice;
    try {
      final result = await _fetch(embedded, previous, cancel).timeout(timeout);
      if (cache != null &&
          (previous?.id != result.id || previous?.commit != result.commit)) {
        await _writeCache(cache, result, embedded.id);
      }
      return result;
    } on _IncompatibleBundle {
      notice = 'GitHub 版本与当前 App 的 MCP 接口不兼容';
    } on FormatException {
      notice = 'GitHub 更新文件不完整或校验失败';
    } on Exception {
      notice = '暂时无法从 GitHub 检查更新';
    } finally {
      cancel.cancel();
    }
    final fallback = previous ?? embedded;
    return McpBundle(
      fallback.files,
      source: fallback.source,
      commit: fallback.commit,
      notice: notice,
    );
  }

  Future<McpBundle> _fetch(
    McpBundle embedded,
    McpBundle? previous,
    CancelToken cancel,
  ) async {
    final data = await download(
      Uri.parse('$_api/git/trees/main?recursive=1'),
      _treeLimit,
      cancel,
    );
    final body = jsonDecode(utf8.decode(data));
    if (body is! Map ||
        body['truncated'] != false ||
        body['tree'] is! List ||
        body['sha'] is! String ||
        !_sha.hasMatch(body['sha'] as String)) {
      throw const FormatException('无效的 GitHub 文件清单');
    }
    final commit = body['sha'] as String;
    final entries = <String, Map>{};
    final wanted = {_infoPath, ...embedded.files.keys.map(_remotePath)};
    for (final item in body['tree'] as List) {
      if (item is! Map || !wanted.contains(item['path'])) continue;
      final path = item['path'] as String;
      if (entries.containsKey(path) ||
          item['type'] != 'blob' ||
          !const {'100644', '100755'}.contains(item['mode']) ||
          item['sha'] is! String ||
          !_sha.hasMatch(item['sha'] as String) ||
          item['size'] is! int ||
          (item['size'] as int) <= 0) {
        throw const FormatException('无效的 Git 文件');
      }
      entries[path] = item;
    }
    if (entries.length != wanted.length) {
      throw const FormatException('缺少配套文件');
    }

    Future<Uint8List> read(String name) async {
      final path = name == _infoPath ? name : _remotePath(name);
      final item = entries[path]!;
      final size = item['size'] as int;
      final objectId = item['sha'] as String;
      if (size > _limit(name)) throw const FormatException('文件过大');
      bool matches(Uint8List bytes) {
        if (bytes.length != size) return false;
        final gitBlob = BytesBuilder(copy: false)
          ..add(ascii.encode('blob $size\u0000'))
          ..add(bytes);
        return sha1.convert(gitBlob.takeBytes()).toString() == objectId;
      }

      for (final existing in [previous?.files[name], embedded.files[name]]) {
        if (existing != null && matches(existing)) return existing;
      }
      if (name == mcpToolsPath) throw const _IncompatibleBundle();
      final raw = Uri.parse(
        'https://raw.githubusercontent.com/$_repo/$commit/$path',
      );
      Uint8List bytes;
      try {
        bytes = await download(
          raw,
          size,
          cancel,
        ).timeout(const Duration(seconds: 4));
      } on Exception catch (error) {
        if (error is FormatException || cancel.isCancelled) rethrow;
        // Some networks block raw.githubusercontent.com. Request only the
        // immutable object listed by GitHub, never a URL from the response.
        bytes = await download(
          Uri.parse('$_api/git/blobs/$objectId'),
          size,
          cancel,
        );
      }
      if (!matches(bytes)) throw const FormatException('Git 文件内容不匹配');
      return bytes;
    }

    final tools = await read(mcpToolsPath);
    final info = jsonDecode(utf8.decode(await read(_infoPath)));
    if (info is! Map ||
        info['format'] != 1 ||
        info['apiVersion'] != apiVersion ||
        info['toolsSha256'] != embedded.hashes[mcpToolsPath]) {
      throw const _IncompatibleBundle();
    }
    final files = Map.fromEntries(
      await Future.wait(
        embedded.files.keys.map(
          (name) async =>
              MapEntry(name, name == mcpToolsPath ? tools : await read(name)),
        ),
      ),
    );
    final result = McpBundle(files, source: McpSource.github, commit: commit);
    if (result.hashes[mcpServerName] != info['serverSha256']) {
      throw const FormatException('Server SHA-256 不匹配');
    }
    if (!isFlutterManagerSkill(files['$mcpSkillName/SKILL.md']!)) {
      throw const FormatException('Skill 名称不匹配');
    }
    return result;
  }

  // The cache is isolated from user-editable exports. It is invalidated on
  // bundled content changes and read only after the entire snapshot verifies.
  Future<McpBundle?> _readCache(File file, McpBundle embedded) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > _cacheLimit) {
        return null;
      }
      final json = jsonDecode(await file.readAsString()) as Map;
      if (json['apiVersion'] != apiVersion ||
          json['embedded'] != embedded.id ||
          !_sha.hasMatch(json['commit'] as String)) {
        return null;
      }
      final files = <String, Uint8List>{};
      for (final name in embedded.files.keys) {
        final bytes = base64Decode(json['files'][name] as String);
        if (bytes.isEmpty || bytes.length > _limit(name)) return null;
        files[name] = bytes;
      }
      final result = McpBundle(
        files,
        source: McpSource.cache,
        commit: json['commit'] as String,
      );
      if (result.id == json['id'] &&
          result.hashes[mcpToolsPath] == embedded.hashes[mcpToolsPath]) {
        return result;
      }
    } on Object {
      // An unreadable cache must not prevent setup from bundled assets.
    }
    return null;
  }

  Future<void> _writeCache(
    File file,
    McpBundle bundle,
    String embeddedId,
  ) async {
    Directory? staging;
    try {
      await file.parent.create(recursive: true);
      staging = await file.parent.createTemp('.mcp-cache-');
      final temp = File(
        '${staging.path}${Platform.pathSeparator}snapshot.json',
      );
      await temp.writeAsString(
        jsonEncode({
          'apiVersion': apiVersion,
          'embedded': embeddedId,
          'commit': bundle.commit,
          'id': bundle.id,
          'files': bundle.files.map(
            (name, data) => MapEntry(name, base64Encode(data)),
          ),
        }),
        flush: true,
      );
      await temp.rename(file.path);
    } on FileSystemException {
      // A read-only cache does not invalidate a verified online snapshot.
    } finally {
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } on FileSystemException {
          /* best effort */
        }
      }
    }
  }
}

class _IncompatibleBundle implements Exception {
  const _IncompatibleBundle();
}
