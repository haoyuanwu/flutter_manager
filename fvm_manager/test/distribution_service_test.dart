import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_manager/src/data/distribution_service.dart';
import 'package:flutter_manager/src/data/pgyer_service.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'stopping Pgyer during the poll delay does not request build info',
    () async {
      final directory = await Directory.systemTemp.createTemp('pgyer-wait-');
      addTearDown(() => directory.delete(recursive: true));
      final apk = await File(
        '${directory.path}/demo.apk',
      ).writeAsString('test');
      final token = CancelToken();
      final requests = <String>[];
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              expect(options.cancelToken, same(token));
              requests.add(options.uri.path);
              if (options.path.endsWith('/getCOSToken')) {
                handler.resolve(
                  Response(
                    requestOptions: options,
                    data: <String, dynamic>{
                      'data': <String, dynamic>{
                        'endpoint': 'https://example.invalid/upload',
                        'params': <String, dynamic>{'key': 'test'},
                        'key': 'test',
                      },
                    },
                  ),
                );
                return;
              }
              options.onSendProgress?.call(4, 4);
              handler.resolve(
                Response<void>(requestOptions: options, statusCode: 200),
              );
            },
          ),
        );
      addTearDown(dio.close);
      final phases = <String>[];
      final upload = PgyerService(dio).uploadApp(
        apiKey: 'test',
        filePath: apk.path,
        installType: PgyerInstallType.public,
        cancelToken: token,
        onProgress: (progress, phase) {
          phases.add(phase);
          if (phase == '等待发布完成') scheduleMicrotask(token.cancel);
        },
      );
      await expectLater(
        upload.timeout(const Duration(seconds: 2)),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      expect(phases, containsAllInOrder(['等待服务器响应', '等待发布完成']));
      expect(requests, ['/apiv2/app/getCOSToken', '/upload']);
    },
  );

  test(
    'scans distributable build files and ignores intermediate archives',
    () async {
      final project = await Directory.systemTemp.createTemp(
        'distribution_service_test_',
      );
      addTearDown(() => project.delete(recursive: true));

      final apk = File(
        '${project.path}${Platform.pathSeparator}build${Platform.pathSeparator}'
        'app${Platform.pathSeparator}outputs${Platform.pathSeparator}'
        'flutter-apk${Platform.pathSeparator}app-release.apk',
      );
      final dmg = File(
        '${project.path}${Platform.pathSeparator}build${Platform.pathSeparator}'
        'Desktop.dmg',
      );
      final intermediateZip = File(
        '${project.path}${Platform.pathSeparator}build${Platform.pathSeparator}'
        'cache${Platform.pathSeparator}assets.zip',
      );
      await apk.parent.create(recursive: true);
      await dmg.parent.create(recursive: true);
      await intermediateZip.parent.create(recursive: true);
      await apk.writeAsBytes([1, 2, 3]);
      await dmg.writeAsBytes([1]);
      await intermediateZip.writeAsBytes([1]);

      final artifacts = await DistributionService().scanArtifacts(project.path);

      expect(
        artifacts.map((item) => item.name),
        containsAll(['app-release.apk', 'Desktop.dmg']),
      );
      expect(artifacts.map((item) => item.name), isNot(contains('assets.zip')));
      expect(
        artifacts.firstWhere((item) => item.name.endsWith('.apk')).type,
        DistributionArtifactType.apk,
      );
    },
  );

  group('versioned distribution packages', () {
    late Directory project;
    late DistributionService service;
    setUp(() async {
      project = await Directory.systemTemp.createTemp('versioned_artifacts_');
      service = DistributionService();
      await File(
        '${project.path}/pubspec.yaml',
      ).writeAsString('name: demo_app\nversion: 1.2.6+12\n');
    });
    tearDown(() => project.delete(recursive: true));

    Future<File> file(String path, List<int> bytes) async {
      final file = File(
        '${project.path}${Platform.pathSeparator}build${Platform.pathSeparator}${path.replaceAll('/', Platform.pathSeparator)}',
      );
      await file.parent.create(recursive: true);
      return file.writeAsBytes(bytes);
    }

    test(
      'merges identical Gradle and Flutter APKs, prefers final Flutter output',
      () async {
        final flutter = await file('app/outputs/flutter-apk/app-release.apk', [
          1,
          2,
          3,
        ]);
        final gradle = await file('app/outputs/apk/release/app-release.apk', [
          1,
          2,
          3,
        ]);
        final artifacts = await service.scanArtifacts(project.path);
        expect(artifacts, hasLength(1));
        expect(artifacts.single.path, flutter.path);
        expect(artifacts.single.copies.single.path, gradle.path);
        expect(await gradle.exists(), isTrue);
      },
    );

    test('deletes only confirmed files including matching copies', () async {
      final original = await file('app/outputs/flutter-apk/app-release.apk', [
        1,
      ]);
      final gradle = await file('app/outputs/apk/release/app-release.apk', [1]);
      final published = await file('outputs/release/apk/v1.apk', [1]);
      final other = await file('outputs/release/apk/v2.apk', [2]);
      final bundle = await file('app/outputs/bundle/release/app.aab', [1]);
      final cache = await file('cache/assets.zip', [1]);
      final rows = await service.scanArtifacts(project.path);
      final item = rows.singleWhere((row) => row.path == published.path);
      expect(
        item.copies.map((e) => e.path),
        unorderedEquals([original.path, gradle.path]),
      );
      final later = await file('outputs/release/apk/v3.apk', [1]);
      final result = await service.deleteArtifacts(project.path, [
        item,
        ...item.copies,
        item,
      ]);
      expect(result.deleted, 3);
      expect(result.failures, isEmpty);
      for (final removed in [original, gradle, published]) {
        expect(await removed.exists(), isFalse);
      }
      for (final kept in [other, bundle, cache, later]) {
        expect(await kept.exists(), isTrue);
      }
    });

    test('skips replaced and missing files and continues cleaning', () async {
      final changed = await file('old.dmg', [1]);
      final missing = await file('gone.zip', [2]);
      final valid = await file('ios/ipa/app.ipa', [3]);
      final items = await service.scanArtifacts(project.path);
      await missing.delete();
      await changed.writeAsBytes([2]);
      await changed.setLastModified(DateTime(2020));
      final result = await service.deleteArtifacts(project.path, items);
      expect(result.deleted, 1);
      expect(
        result.failures.keys,
        unorderedEquals([changed.path, missing.path]),
      );
      expect(await changed.readAsBytes(), [2]);
      expect(await valid.exists(), isFalse);
    });

    test('rejects external files, traversal and intermediate files', () async {
      final external = await File(
        '${project.path}/outside.dmg',
      ).writeAsBytes([1]);
      final cache = await file('cache/assets.zip', [2]);
      final other = await file('other.dmg', [3]);
      final separator = Platform.pathSeparator;
      DistributionArtifact asArtifact(
        File file,
        DistributionArtifactType type,
      ) {
        final stat = file.statSync();
        return DistributionArtifact(
          path: file.path,
          name: file.uri.pathSegments.last,
          type: type,
          size: stat.size,
          modified: stat.modified,
          changed: stat.changed,
        );
      }

      final result = await service.deleteArtifacts(project.path, [
        asArtifact(external, DistributionArtifactType.dmg),
        asArtifact(
          File(
            '${project.path}${separator}build$separator..${separator}outside.dmg',
          ),
          DistributionArtifactType.dmg,
        ),
        asArtifact(cache, DistributionArtifactType.zip),
      ]);
      expect(result.deleted, 0);
      expect(result.failures, hasLength(3));
      final wrongProject = await service.deleteArtifacts(
        '${project.path}${separator}other',
        await service.scanArtifacts(project.path),
      );
      expect(wrongProject.deleted, 0);
      expect(wrongProject.failures.keys, [other.path]);
      expect(await external.exists(), isTrue);
      expect(await cache.exists(), isTrue);
      expect(await other.exists(), isTrue);
    });

    test('does not follow linked build or output directories', () async {
      final target = await file('outputs/release/apk/app.apk', [1]);
      final items = await service.scanArtifacts(project.path);
      final output = target.parent;
      final original = await output.rename('${output.path}-moved');
      await Link(output.path).create(original.path);
      final nested = await service.deleteArtifacts(project.path, items);
      expect(nested.deleted, 0);
      expect(nested.failures.values.single, contains('链接'));
      expect(await target.exists(), isTrue);

      final build = Directory('${project.path}/build');
      final moved = await build.rename('${project.path}/moved');
      await Link(build.path).create(moved.path);
      final root = await service.deleteArtifacts(project.path, items);
      expect(root.deleted, 0);
      expect(root.failures.values.single, contains('链接'));
      expect(
        await File('${moved.path}/outputs/release/apk-moved/app.apk').exists(),
        isTrue,
      );
    }, skip: Platform.isWindows);

    test(
      'does not merge packages with equal names and sizes but different bytes',
      () async {
        await file('app/outputs/flutter-apk/app-release.apk', [1, 2]);
        await file('app/outputs/apk/release/app-release.apk', [3, 4]);
        expect(await service.scanArtifacts(project.path), hasLength(2));
      },
    );

    test(
      'publishes incremental APK with version/build and preserves originals',
      () async {
        final original = await file('app/outputs/flutter-apk/app-release.apk', [
          1,
          2,
          3,
        ]);
        await original.setLastModified(DateTime(2020));
        final naming = await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
          '--release',
        ]);
        final published = await service.publishBuildArtifacts(
          project.path,
          naming!,
          DateTime.now(),
        );
        expect(
          published.single.replaceAll('\\', '/'),
          endsWith('/build/outputs/release/apk/demo_app-v1.2.6+12-release.apk'),
        );
        expect(await File(published.single).readAsBytes(), [1, 2, 3]);
        expect(await original.exists(), isTrue);
        expect(
          (await service.scanArtifacts(
            project.path,
          )).single.path.replaceAll('\\', '/'),
          published.single.replaceAll('\\', '/'),
        );
      },
    );

    test(
      'keeps ABI and flavor and ignores stale universal and other channel',
      () async {
        await file('app/outputs/flutter-apk/app-arm64-v8a-prod-release.apk', [
          1,
        ]);
        await file('app/outputs/flutter-apk/app-prod-release.apk', [2]);
        await file('app/outputs/flutter-apk/app-arm64-v8a-test-release.apk', [
          3,
        ]);
        final naming = await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
          '--flavor',
          'prod',
          '--split-per-abi',
          '--target-platform=android-arm64',
        ]);
        final published = await service.publishBuildArtifacts(
          project.path,
          naming!,
          DateTime.now(),
        );
        expect(published, hasLength(1));
        expect(
          published.single,
          endsWith('demo_app-v1.2.6+12-arm64-v8a-prod-release.apk'),
        );
      },
    );

    test(
      'command version overrides and captured pubspec version are respected',
      () async {
        final naming = await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
          '--build-name=2.0.0',
          '--build-number',
          '42',
        ]);
        expect(
          naming!.fileName('app-release.apk'),
          'demo_app-v2.0.0+42-release.apk',
        );
        final captured = await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
        ]);
        await File(
          '${project.path}/pubspec.yaml',
        ).writeAsString('name: changed\nversion: 9.0.0+99\n');
        expect(
          captured!.fileName('app-release.apk'),
          'demo_app-v1.2.6+12-release.apk',
        );
        expect(
          await service.buildArtifactNaming(project.path, ['clean']),
          isNull,
        );
      },
    );

    test(
      'MCP publishes each build separately and preserves the desktop copy',
      () async {
        final original = await file('app/outputs/flutter-apk/app-release.apk', [
          1,
          2,
        ]);
        final naming = (await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
        ]))!;
        Future<String> publish(bool preserve) async =>
            (await service.publishBuildArtifacts(
              project.path,
              naming,
              DateTime.now(),
              preserveOutputs: preserve,
            )).single;
        final desktop = await publish(false);
        await original.writeAsBytes([3, 4]);
        final first = await publish(true);
        await original.writeAsBytes([5, 6]);
        final second = await publish(true);
        expect({desktop, first, second}, hasLength(3));
        expect(await File(desktop).readAsBytes(), [1, 2]);
        expect(await File(first).readAsBytes(), [3, 4]);
        expect(await File(second).readAsBytes(), [5, 6]);
        expect(await original.readAsBytes(), [5, 6]);
        expect(await service.scanArtifacts(project.path), hasLength(3));
      },
    );

    test(
      'same version with changed contents replaces the same distribution package',
      () async {
        final original = await file('app/outputs/flutter-apk/app-release.apk', [
          1,
          2,
        ]);
        final naming = (await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
        ]))!;
        final first = (await service.publishBuildArtifacts(
          project.path,
          naming,
          DateTime.now(),
        )).single;
        await original.writeAsBytes([3, 4, 5]);
        final second = (await service.publishBuildArtifacts(
          project.path,
          naming,
          DateTime.now(),
        )).single;
        expect(second, first);
        expect(await File(first).readAsBytes(), [3, 4, 5]);
        expect(await File(second).readAsBytes(), [3, 4, 5]);
        expect(await service.scanArtifacts(project.path), hasLength(1));
      },
    );

    test(
      'identical rerun reuses its versioned copy rather than making duplicates',
      () async {
        await file('app/outputs/flutter-apk/app-debug.apk', [1, 2]);
        final naming = (await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
          '--debug',
        ]))!;
        final first = await service.publishBuildArtifacts(
          project.path,
          naming,
          DateTime.now(),
        );
        final second = await service.publishBuildArtifacts(
          project.path,
          naming,
          DateTime.now(),
        );
        expect(second, first);
        expect(
          (await Directory(
            '${project.path}/build/outputs/release/apk',
          ).list().toList()),
          hasLength(1),
        );
      },
    );

    test(
      'AAB from Gradle bundle directory also gets a versioned distribution copy',
      () async {
        await file('app/outputs/bundle/release/app-release.aab', [1, 2]);
        final naming = (await service.buildArtifactNaming(project.path, [
          'build',
          'appbundle',
        ]))!;
        final published = await service.publishBuildArtifacts(
          project.path,
          naming,
          DateTime.now(),
        );
        expect(
          published.single,
          endsWith('/aab/demo_app-v1.2.6+12-release.aab'),
        );
      },
    );

    test(
      'does not publish APKs from another variant or rename existing archives',
      () async {
        await file('app/outputs/flutter-apk/app-demo-release.apk', [1, 2]);
        await file('outputs/release/apk/demo_app-v1.0.0+1-release.apk', [3, 4]);
        final naming = (await service.buildArtifactNaming(project.path, [
          'build',
          'apk',
          '--debug',
        ]))!;
        expect(
          await service.publishBuildArtifacts(
            project.path,
            naming,
            DateTime.now(),
          ),
          isEmpty,
        );
      },
    );
  });
}
