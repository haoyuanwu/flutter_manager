import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_manager/src/data/mcp_ai_setup_service.dart';
import 'package:flutter_manager/src/data/mcp_online_update.dart';
import 'package:flutter_manager/src/presentation/mcp_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

const _commit = '0123456789abcdef0123456789abcdef01234567';
const _repo = 'haoyuanwu/flutter_manager';
const _api = 'https://api.github.com/repos/$_repo/git';
const _raw = 'https://raw.githubusercontent.com/$_repo/$_commit/';
const _server = 'fvm_manager/mcp_server/dist/$mcpServerName';
const _manifest = 'fvm_manager/mcp_server/update.json';
const _skill = 'fvm_manager/codex_skills/$mcpSkillName';
const _guide = '$_skill/references/command-guide.md';
const _tools = '$_skill/references/tools.json';

class _Github {
  _Github() {
    for (final path in [
      _manifest,
      _server,
      for (final name in McpAiSetupService.skillFiles) '$_skill/$name',
    ]) {
      files[path] = File(
        path.substring('fvm_manager/'.length),
      ).readAsBytesSync();
    }
    files[_guide] = utf8.encode('online command guide');
    files[_server] = Uint8List.fromList([
      ...files[_server]!,
      ...utf8.encode('\n// new version\n'),
    ]);
    manifest({'serverSha256': sha256.convert(files[_server]!).toString()});
  }
  final files = <String, Uint8List>{};
  final requests = <String>[];
  final _hashes = <Uint8List, String>{};
  bool offline = false;
  bool blockRaw = false;
  bool truncated = false;
  String? corrupt;

  void manifest(Map<String, Object> changes) {
    final values = jsonDecode(utf8.decode(files[_manifest]!)) as Map;
    files[_manifest] = utf8.encode(jsonEncode({...values, ...changes}));
  }

  String _gitHash(Uint8List bytes) => _hashes.putIfAbsent(bytes, () {
    final prefix = ascii.encode('blob ${bytes.length}\u0000');
    return sha1.convert([...prefix, ...bytes]).toString();
  });

  Future<Uint8List> get(Uri uri, int limit, CancelToken cancel) async {
    expect(cancel.isCancelled, isFalse);
    final url = uri.toString();
    requests.add(url);
    if (offline) throw const SocketException('offline');
    if (url == '$_api/trees/main?recursive=1') {
      return utf8.encode(
        jsonEncode({
          'sha': _commit,
          'truncated': truncated,
          'tree': [
            for (final entry in files.entries)
              {
                'path': entry.key,
                'type': 'blob',
                'mode': '100644',
                'size': entry.value.length,
                'sha': _gitHash(entry.value),
              },
          ],
        }),
      );
    }
    String path;
    if (url.startsWith(_raw)) {
      if (blockRaw) throw const SocketException('blocked');
      path = url.substring(_raw.length);
    } else {
      path = files.keys.singleWhere(
        (key) => url == '$_api/blobs/${_gitHash(files[key]!)}',
      );
    }
    expect(
      files.containsKey(path),
      isTrue,
      reason: 'Unpinned or unexpected path: $path',
    );
    expect(limit, files[path]!.length);
    return path == corrupt ? Uint8List(limit) : files[path]!;
  }

  McpAiSetupService service({Directory? cache, McpDownload? download}) =>
      McpAiSetupService(
        online: McpOnlineUpdate(
          apiVersion: McpCatalog.version,
          download: download ?? get,
          cacheDirectory: cache,
        ),
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Github github;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('mcp online ');
    github = _Github();
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'GitHub receives no client credentials, follows no redirect and caps streamed data',
    () async {
      final dio = Dio(
        BaseOptions(
          headers: {
            HttpHeaders.authorizationHeader: 'Bearer test-only',
            HttpHeaders.cookieHeader: 'test-only',
          },
        ),
      );
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            expect(options.headers[HttpHeaders.authorizationHeader], isNull);
            expect(options.headers[HttpHeaders.cookieHeader], isNull);
            expect(options.followRedirects, isFalse);
            expect(options.validateStatus(301), isFalse);
            expect(options.validateStatus(200), isTrue);
            expect(
              options.headers[HttpHeaders.acceptHeader],
              'application/vnd.github.raw+json',
            );
            handler.resolve(
              Response<ResponseBody>(
                requestOptions: options,
                data: ResponseBody.fromBytes([1, 2, 3], 200),
                statusCode: 200,
              ),
            );
          },
        ),
      );
      final download = McpOnlineUpdate.http(dio);
      final url = Uri.parse('$_api/blobs/$_commit');
      expect(await download(url, 3, CancelToken()), [1, 2, 3]);
      await expectLater(download(url, 2, CancelToken()), throwsFormatException);
    },
  );

  test(
    'the bundled manifest agrees with the App, tools and executable',
    () async {
      final info = jsonDecode(
        await File('mcp_server/update.json').readAsString(),
      );
      expect(info['apiVersion'], McpCatalog.version);
      expect(
        info['toolsSha256'],
        sha256.convert(await File(McpCatalog.asset).readAsBytes()).toString(),
      );
      expect(
        info['serverSha256'],
        sha256
            .convert(await File('mcp_server/dist/$mcpServerName').readAsBytes())
            .toString(),
      );
    },
  );

  test(
    'a complete snapshot is pinned, reused and exported without replacing an installed pair',
    () async {
      final cache = Directory('${root.path}/cache');
      final old = await McpAiSetupService().prepare(
        directory: '${root.path}/old',
      );
      final original = await File(old.serverPath).readAsBytes();
      final service = github.service(cache: cache);
      final output = '${root.path}/exports';
      final first = await service.prepare(
        directory: output,
        serverPath: old.serverPath,
        skillPath: old.skillPath,
      );
      expect(first.source, McpSource.github);
      expect(first.commit, _commit);
      expect(first.notice, isNull);
      expect(first.serverPath, isNot(old.serverPath));
      expect(await File(old.serverPath).readAsBytes(), original);
      expect(await File(first.serverPath).readAsBytes(), github.files[_server]);
      expect(
        await File(
          '${first.skillPath}/references/command-guide.md',
        ).readAsString(),
        'online command guide',
      );
      expect(
        github.requests,
        unorderedEquals([
          '$_api/trees/main?recursive=1',
          '$_raw$_manifest',
          '$_raw$_server',
          '$_raw$_guide',
        ]),
      );
      github.requests.clear();
      final same = await github
          .service(cache: cache)
          .prepare(directory: output);
      expect(same.serverPath, first.serverPath);
      expect(github.requests, [
        '$_api/trees/main?recursive=1',
        '$_raw$_manifest',
      ]);

      github.offline = true;
      final saved = await github
          .service(cache: cache)
          .prepare(directory: output);
      expect(saved.source, McpSource.cache);
      expect(saved.commit, _commit);
      expect(saved.notice, isNotNull);
      expect(saved.serverPath, first.serverPath);
      final file =
          await cache.list().where((entry) => entry is File).single as File;
      final json = jsonDecode(await file.readAsString());
      json['files'][mcpServerName] = base64Encode(utf8.encode('altered'));
      await file.writeAsString(jsonEncode(json));
      final fallback = await github
          .service(cache: cache)
          .prepare(directory: output);
      expect(fallback.source, McpSource.bundled);
      expect(fallback.commit, isNull);
      expect(await File(fallback.serverPath).readAsBytes(), original);
    },
  );

  test(
    'simultaneous installs share Git data and recover if the raw host is blocked',
    () async {
      github.blockRaw = true;
      final service = github.service();
      final installs = await Future.wait([
        service.installServer(root.path),
        service.installSkill(root.path),
      ]);
      expect(
        installs.every((item) => item.bundle.source == McpSource.github),
        isTrue,
      );
      expect(
        github.requests.where((url) => url.contains('trees/main')),
        hasLength(1),
      );
      expect(
        github.requests.where((url) => url.startsWith('$_api/blobs/')),
        hasLength(3),
      );
      expect(
        await File(installs.first.path).readAsBytes(),
        github.files[_server],
      );
      expect(
        await File(
          '${installs.last.path}/scripts/update_flutter_manager.mjs',
        ).exists(),
        isTrue,
      );
    },
  );

  test(
    'manual updates preserve unrelated files, backup originals, and leave MiMo intact',
    () async {
      final existing = await McpAiSetupService().installSkill(
        root.path,
        forMimo: true,
      );
      final entry = File('${existing.path}/references/command-guide.md');
      await entry.writeAsString('custom guide');
      final personal = await File(
        '${existing.path}/notes.md',
      ).writeAsString('untouched');
      final server = await File(
        '${root.path}/$mcpServerName',
      ).writeAsString('old server');
      final service = github.service();
      final skill = await service.installSkill(existing.path);
      expect(skill.path, existing.path);
      expect(await entry.readAsString(), 'online command guide');
      expect(
        await File(
          '${skill.backupPath}/references/command-guide.md.bak',
        ).readAsString(),
        'custom guide',
      );
      expect(await personal.readAsString(), 'untouched');
      expect(await File('${skill.path}/locales/zh-CN.json').exists(), isTrue);
      final updated = await service.installServer(root.path);
      expect(updated.path, server.path);
      expect(
        await File('${updated.backupPath}/$mcpServerName.bak').readAsString(),
        'old server',
      );
      expect(await server.readAsBytes(), github.files[_server]);
      final same = await service.installSkill(root.path);
      expect(same.changed, isFalse);
      expect(same.backupPath, isNull);
      github.offline = true;
      await expectLater(service.installServer(root.path), throwsStateError);
      await expectLater(service.installSkill(root.path), throwsStateError);
      expect(await server.readAsBytes(), github.files[_server]);
      expect(await entry.readAsString(), 'online command guide');
      final fresh = await service.installServer('${root.path}/new');
      expect(fresh.bundle.source, McpSource.bundled);
      expect(fresh.bundle.notice, isNotNull);
    },
  );

  test(
    'incomplete trees, incompatible API, wrong hashes or invalid Skill fall back as a unit',
    () async {
      final output = '${root.path}/exports';
      final original = await McpAiSetupService().prepare(directory: output);
      for (final change in <void Function(_Github)>[
        (git) => git.truncated = true,
        (git) => git.files.remove(_guide),
        (git) => git.manifest({'apiVersion': 4}),
        (git) => git.manifest({'toolsSha256': 'bad'}),
        (git) => git.files[_tools] = utf8.encode('{}'),
        (git) => git.corrupt = _guide,
        (git) => git.manifest({'serverSha256': 'bad'}),
        (git) => git.files['$_skill/SKILL.md'] = utf8.encode('different skill'),
      ]) {
        final remote = _Github();
        change(remote);
        final result = await remote.service().prepare(directory: output);
        expect(result.source, McpSource.bundled);
        expect(result.notice, isNotNull);
        expect(result.serverPath, original.serverPath);
        expect(result.skillPath, original.skillPath);
      }
    },
  );

  test(
    'a timed out update is cancelled and cannot install a late response',
    () async {
      final pending = Completer<Uint8List>();
      late CancelToken cancel;
      final service = McpAiSetupService(
        online: McpOnlineUpdate(
          apiVersion: McpCatalog.version,
          timeout: const Duration(milliseconds: 30),
          download: (uri, limit, token) {
            cancel = token;
            return pending.future;
          },
        ),
      );
      final result = await service.prepare(directory: root.path);
      expect(result.source, McpSource.bundled);
      expect(cancel.isCancelled, isTrue);
      pending.complete(utf8.encode('{}'));
      expect(result.notice, isNotNull);
    },
  );

  test(
    'manual installation refuses another Skill and linked directories',
    () async {
      final skill = await Directory('${root.path}/$mcpSkillName').create();
      final other = await File(
        '${skill.path}/SKILL.md',
      ).writeAsString('---\nname: other\n---');
      await expectLater(
        github.service().installSkill(root.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await other.readAsString(), contains('name: other'));
      if (Platform.isWindows) return;
      await other.delete();
      final external = await Directory('${root.path}/other').create();
      await Link('${skill.path}/references').create(external.path);
      await expectLater(
        github.service().installSkill(root.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await external.list().isEmpty, isTrue);
      expect(await other.exists(), isFalse);
    },
  );
}
