import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_manager/src/data/apk_signing_service.dart';
import 'package:flutter_manager/src/data/build_history_repository.dart';
import 'package:flutter_manager/src/data/flutter_command_service.dart';
import 'package:flutter_manager/src/data/flutter_project_creation_service.dart';
import 'package:flutter_manager/src/data/fvm_service.dart';
import 'package:flutter_manager/src/data/mcp_ai_setup_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/project_repository.dart';
import 'package:flutter_manager/src/data/pub_environment_service.dart';
import 'package:flutter_manager/src/data/store_review_credentials.dart';
import 'package:flutter_manager/src/data/store_review_service.dart';
import 'package:flutter_manager/src/domain/models.dart';
import 'package:flutter_manager/src/domain/project_creation_options.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_manager/src/presentation/mcp_catalog.dart';
import 'package:flutter_manager/src/presentation/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'fake_store_keychain.dart';

class _Network extends HttpOverrides {}

class _Projects extends ProjectRepository {
  final started = Completer<void>();
  Completer<void>? pause;
  @override
  Future<void> save(List<FlutterProject> projects) async {
    if (!started.isCompleted) started.complete();
    await pause?.future;
  }
}

class _Store extends StoreReviewService {
  final queries = <String>[];
  @override
  Future<StoreVersionStatus> query(
    ReviewStore store,
    List<String> credentials,
    String packageName, {
    required StoreVersionKind kind,
    int? versionCode,
  }) async {
    queries.add(
      '${store.name}:${credentials.first}:${kind.name}:$packageName:$versionCode',
    );
    if (kind == StoreVersionKind.review) {
      throw const StoreReviewException('review unavailable');
    }
    return const StoreVersionStatus('online', code: 31, name: '1.2.0');
  }

  @override
  Future<List<ApkUploadEntry>> uploadHistory(
    ReviewStore store,
    List<String> credentials, {
    String? fingerprint,
  }) async => [
    ApkUploadEntry(
      'demo.apk',
      'test.demo',
      '1.2.0',
      31,
      'digest',
      DateTime(2026),
      reference: 'private-upload-reference',
    ),
    ApkUploadEntry(
      'other.apk',
      'test.other',
      '1.0',
      9,
      'other',
      DateTime(2026),
    ),
  ];
  @override
  Future<ReviewRecord?> recordFor(
    String releaseScope,
    String versionName,
  ) async => ReviewRecord('$releaseScope-$versionName', const {
    'huawei': ReviewReceipt('test.demo', 31, 'digest', 'ready'),
  });
  @override
  Future<List<ReviewArtifact>> remotePackages(
    ReviewStore store,
    List<String> credentials,
    String packageName,
  ) async => [];
  @override
  Future<StoreVersionStatus> refreshOppoTask(
    List<String> credentials,
    String packageName,
    int versionCode,
  ) async =>
      StoreVersionStatus.review(StoreReviewState.processing, code: versionCode);
}

class _Signing extends ApkSigningService {
  _Signing() : super(ProcessRunner());
  @override
  Future<ApkSigningConfig> loadConfig() async => const ApkSigningConfig(
    jksPath: '/keystore',
    keyAlias: 'demo',
    password: 'test-signing-password',
    passwordHistory: ['previous-signing-password'],
  );
  @override
  Future<ApkInfo> extractApkInfo(String apkPath) async => ApkInfo(
    path: apkPath,
    name: 'demo.apk',
    appName: 'demo',
    packageName: 'test.demo',
    versionName: '1.0',
    versionCode: '31',
    channel: 'huawei',
  );
  final signed = <String>[];
  final started = Completer<void>();
  Completer<void>? pause;
  @override
  Future<SignedApkInfo> signApk({
    required String apkPath,
    required String jksPath,
    required String password,
    required String keyAlias,
    required String outputDir,
    String? customBaseName,
    String outputNamePrefix = '',
    String outputNameSuffix = '_signed',
  }) async {
    if (!started.isCompleted) started.complete();
    await pause?.future;
    expect(password, 'test-signing-password');
    expect(jksPath, '/keystore');
    final name = '$outputNamePrefix$customBaseName$outputNameSuffix.apk';
    signed.add(name);
    return SignedApkInfo(
      originalPath: apkPath,
      outputPath: '$outputDir/$name',
      outputName: name,
      success: customBaseName != 'bad',
      errorMessage: 'failed $password',
    );
  }
}

class _Creation implements FlutterProjectCreationService {
  final started = Completer<ProjectCreationOptions>();
  final cancelled = Completer<void>();
  @override
  Future<FlutterProject> create(
    ProjectCreationOptions options, {
    required void Function(String) onOutput,
  }) async {
    started.complete(options);
    await cancelled.future;
    throw StateError('creation cancelled');
  }

  @override
  Future<void> cancel() async => cancelled.complete();
}

class _Commands extends FlutterCommandService {
  _Commands() : super(FvmService(PubEnvironmentService()), ProcessRunner());
  final running = <String, Completer<int>>{};
  final sent = <String>[];
  final outputs = <String, void Function(String)>{};
  final calls = <List<String>>[];
  final launched = Completer<String>();
  @override
  Future<int> run({
    required String taskId,
    required String projectPath,
    required List<String> arguments,
    required void Function(String) onOutput,
  }) {
    calls.add(arguments);
    if (!launched.isCompleted) launched.complete(taskId);
    outputs[taskId] = onOutput;
    return (running[taskId] = Completer<int>()).future;
  }

  @override
  Future<void> stop(String taskId, {bool gracefulFlutterRun = false}) async {
    sent.add('stop:$taskId');
    running.remove(taskId)!.complete(0);
  }

  @override
  Future<void> hotRestart(String taskId) async => sent.add('restart:$taskId');
  @override
  Future<void> hotReload(String taskId) async => sent.add('reload:$taskId');
}

class _Controller extends FvmController {
  final gate = Completer<void>();
  bool failUpload = false;
  bool useBuildController = false;
  void testBuildAt(String path) {
    useBuildController = true;
    final project = state.managedProjects.first.copyWith(
      path: path,
      cleanBeforeBuild: true,
      bugly: const BuglyUploadConfig(enabled: true),
      useCustomCommands: true,
    );
    state = state.copyWith(
      managedProjects: [project],
      selectedManagedProjectPath: path,
      cleanBeforeBuild: true,
      projectBuildTarget: ProjectBuildTarget.apk,
    );
  }

  @override
  FvmState build() => FvmState(
    mcpServerEnabled: true,
    mcpServerToken: 'sample-manager-token',
    autoOpenConsoleWindow: false,
    buildOpensConsoleWindow: false,
    fvmInstalled: true,
    installed: const [
      InstalledSdk(
        name: 'stable',
        flutterVersion: '3.50.4',
        dartVersion: '3.14',
        directory: '/test-flutter',
      ),
    ],
    devices: const [
      {'id': 'one', 'name': 'phone-1', 'platform': 'android'},
      {'id': 'two', 'name': 'phone-2', 'platform': 'android'},
    ],
    selectedDeviceId: 'one',
    mcpServerPort: 0,
    selectedManagedProjectPath: '/demo',
    managedProjects: [
      FlutterProject(
        name: 'demo',
        path: '/demo',
        lastOpened: DateTime(2026),
        hasAndroid: true,
        androidFlavors: const ['prod'],
        pgyer: const PgyerConfig(apiKey: 'secret-api-key'),
        tags: const ['production'],
        customCommandCode: 'example-script-body',
      ),
      FlutterProject(
        name: 'other',
        path: '/other',
        lastOpened: DateTime(2026),
        hasAndroid: true,
        nativeAndroidModule: 'app',
        androidFlavors: const ['alpha', 'beta'],
        tags: const ['native'],
      ),
    ],
  );
  @override
  Future<void> initialize() async {}

  void selectTestAndroidProject() {
    state = state.copyWith(
      selectedManagedProjectPath: '/other',
      selectedAndroidFlavors: [],
    );
  }

  @override
  Future<void> openConsoleTabWindow(String tabId) async {}
  @override
  Future<void> buildManagedProject({bool viaMcp = false}) async {
    expect(viaMcp, isTrue);
    if (useBuildController) {
      await super.buildManagedProject(viaMcp: viaMcp);
      return;
    }
    await gate.future;
  }

  @override
  Future<void> uploadToPgyer(String filePath) async {
    if (failUpload) {
      state = state.copyWith(errorMessage: 'failed secret-api-key');
    } else {
      state = state.copyWith(pgyerUploadResult: 'https://example.com/app');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late _Controller controller;
  late HttpClient client;
  late int port;
  late _Store store;
  late FakeStoreKeychain keychain;
  late _Signing signing;
  late _Commands commands;
  late _Creation creation;
  late _Projects projects;
  late Directory storage;
  Future<PackageInfo>? delayedVersion;
  String profileKey(String path) =>
      '${sha256.convert(utf8.encode(path))}.profile-v2';
  setUp(() async {
    delayedVersion = null;
    controller = _Controller();
    store = _Store();
    keychain = FakeStoreKeychain();
    signing = _Signing();
    commands = _Commands();
    creation = _Creation();
    projects = _Projects();
    storage = await Directory.systemTemp.createTemp('mcp-test-');
    container = ProviderContainer(
      overrides: [
        fvmControllerProvider.overrideWith(() => controller),
        mcpAiSetupServiceProvider.overrideWithValue(McpAiSetupService()),
        packageInfoProvider.overrideWith(
          (_) async =>
              delayedVersion ??
              PackageInfo(
                appName: 'Flutter Manager',
                packageName: 'example.manager',
                version: '1.2.3',
                buildNumber: '4',
              ),
        ),
        buildHistoryRepositoryProvider.overrideWithValue(
          BuildHistoryRepository(
            storageFile: File('${storage.path}/history.json'),
          ),
        ),
        flutterProjectCreationServiceProvider.overrideWithValue(creation),
        projectRepositoryProvider.overrideWithValue(projects),
        storeReviewCredentialsProvider.overrideWithValue(
          StoreReviewCredentials(keychain: keychain),
        ),
        storeReviewServiceProvider.overrideWithValue(store),
        apkSigningServiceProvider.overrideWithValue(signing),
        flutterCommandServiceProvider.overrideWithValue(commands),
      ],
    );
    container.read(fvmControllerProvider);
    await controller.ensureMcpServerRunning();
    port = container.read(mcpControlServerProvider).activePort!;
    client = HttpOverrides.runWithHttpOverrides(() => HttpClient(), _Network());
  });
  tearDown(() async {
    if (!controller.gate.isCompleted) controller.gate.complete();
    for (final pending in commands.running.values) {
      if (!pending.isCompleted) pending.complete(0);
    }
    await Future<void>.delayed(Duration.zero);
    client.close(force: true);
    await container.read(mcpControlServerProvider).stop();
    container.dispose();
    await storage.delete(recursive: true);
  });
  Future<Map<String, dynamic>> call(
    String tool, [
    Map<String, dynamic> args = const {},
  ]) async {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:$port/tools/$tool'),
    );
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer sample-manager-token',
    );
    request.write(jsonEncode(args));
    final response = await request.close();
    return (jsonDecode(await utf8.decoder.bind(response).join()) as Map)
        .cast<String, dynamic>();
  }

  Future<Map<String, dynamic>> done(String id) async {
    for (var i = 0; i < 100; i++) {
      final job = await call('get_operation', {'operationId': id});
      if (job['status'] != 'running') return job;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw StateError('timeout');
  }

  Future<Map<String, dynamic>> submit(
    String tool, [
    Map<String, dynamic> args = const {},
  ]) async {
    final reply = await call(tool, args);
    expect(reply['accepted'], isTrue, reason: '$tool $reply');
    return done(reply['operationId'] as String);
  }

  test(
    'capabilities agree with bundled Skill and restrict every entry point',
    () async {
      final catalog = await McpCatalog.load();
      final caps = await call('get_capabilities');
      expect(caps['apiVersion'], 3);
      expect(caps['commands'], catalog.commands);
      expect(caps['actions'], catalog.actions);
      expect(
        (caps['commands'] as List).toSet(),
        containsAll(caps['operationCommands'] as List),
      );
      expect(caps['restrictions']['storeReadOnly'], isTrue);
      expect(caps['restrictions']['credentialWrites'], isFalse);
      expect(caps['actions']['project_action'], contains('add_tag'));
      expect(caps['actions']['project_action'], isNot(contains('remove')));
      for (final (name, body) in <(String, Map<String, dynamic>)>[
        ('clean', {}),
        ('update_version', {}),
        ('custom_workflow', {}),
        ('store_submit', {}),
        ('project_action', {'action': 'clear_build'}),
        ('project_action', {'action': 'remove'}),
        ('sdk_action', {'action': 'remove'}),
        ('sdk_action', {'action': 'system_path'}),
        ('console_action', {'action': 'clear'}),
        ('settings', {'mcpServerToken': 'forbidden'}),
        ('settings', {'globalPgyerApiKey': 'forbidden'}),
        (
          'configure_project',
          {
            'deviceId': 'one',
            'pgyer': {'apiKey': 'forbidden'},
          },
        ),
        (
          'configure_project',
          {
            'fir': {'apiToken': 'forbidden'},
          },
        ),
        (
          'configure_project',
          {
            'bugly': {'enabled': true},
          },
        ),
        (
          'configure_project',
          {
            'bugly': {'jarPath': '/tmp/tool'},
          },
        ),
        (
          'configure_project',
          {
            'pgyer': {'installPassword': 'forbidden'},
          },
        ),
        ('sign_apk', {'filePath': 'a.apk', 'replaceSource': true}),
        (
          'sign_apks',
          {
            'files': [
              {'filePath': 'a.apk', 'password': 'forbidden'},
            ],
          },
        ),
        ('signing_info', {'filePath': 'a.jks', 'password': 'forbidden'}),
        (
          'dependencies',
          {
            'removals': ['demo'],
          },
        ),
        ('build', {'cleanBeforeBuild': true}),
        ('get_store_profiles', {'projectPath': ''}),
        ('scan_store_artifacts', {}),
        ('run', {'mode': 'debug'}),
        ('read_console', {'tailChars': 20001}),
        (
          'query_store_versions',
          {'store': 'other', 'packageName': 'test.demo'},
        ),
        ('list_store_drafts', {'store': 'oppo', 'packageName': 'test.demo'}),
        ('project_action', {'action': 'add'}),
        ('sdk_action', {'action': 'cancel_download'}),
      ]) {
        final rejected = await call(name, body);
        expect(rejected['ok'], isFalse, reason: '$name $body');
        expect(rejected.containsKey('operationId'), isFalse);
        expect(jsonEncode(rejected), isNot(contains('forbidden')));
      }
      expect((await call('list_operations'))['operations'], isEmpty);
      expect(controller.selectedManagedProject!.pgyer.apiKey, 'secret-api-key');
      expect(commands.calls, isEmpty);
      expect(signing.signed, isEmpty);
    },
  );

  test(
    'HTTP rejects unauthenticated calls, trailing routes and non-object bodies',
    () async {
      for (final (route, body, auth, code) in [
        ('list_projects', '{}', false, 401),
        ('list_projects/extra', '{}', true, 404),
        ('list_projects', '[1]', true, 400),
        ('list_projects', 'invalid-payload', true, 400),
      ]) {
        final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/tools/$route'),
        );
        if (auth) {
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer sample-manager-token',
          );
        }
        request.write(body);
        final response = await request.close();
        expect(response.statusCode, code);
        expect(
          await utf8.decoder.bind(response).join(),
          isNot(contains('invalid-payload')),
        );
      }
    },
  );

  test(
    'config masks secrets; build options persist and concurrent mutation is rejected',
    () async {
      final config = await call('get_project_config');
      expect(jsonEncode(config), isNot(contains('secret-api-key')));
      final accepted = await call('build', {
        'mode': 'debug',
        'target': 'apk',
        'flavors': ['prod'],
      });
      expect(accepted['accepted'], isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        container.read(fvmControllerProvider).projectBuildMode,
        ProjectBuildMode.debug,
      );
      expect(container.read(fvmControllerProvider).selectedAndroidFlavors, [
        'prod',
      ]);
      expect(
        (await call('configure_project', {'mode': 'release'}))['ok'],
        isFalse,
      );
      expect(
        (await call('select_project', {'projectPath': '/demo'}))['ok'],
        isFalse,
      );
      controller.gate.complete();
      expect(
        (await done(accepted['operationId'] as String))['status'],
        'success',
      );
    },
  );
  test(
    'upload returns final URL and redacts failure instead of claiming success',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'mcp-upload-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final apk = File('${directory.path}/app.apk');
      await apk.writeAsString('test');
      final accepted = await call('upload_pgyer', {'filePath': apk.path});
      final success = await done(accepted['operationId'] as String);
      expect(success['status'], 'success');
      expect(
        (success['result'] as Map)['downloadUrl'],
        'https://example.com/app',
      );
      controller.failUpload = true;
      final retry = await call('upload_pgyer', {'filePath': apk.path});
      final failed = await done(retry['operationId'] as String);
      expect(failed['status'], 'failed');
      expect(jsonEncode(failed), isNot(contains('secret-api-key')));
      expect(failed['error'], contains('redacted'));
    },
  );
  test(
    'cancelling a fir.im transfer from the app cancels the MCP operation',
    () async {
      final directory = await Directory.systemTemp.createTemp('mcp-fir-');
      addTearDown(() => directory.delete(recursive: true));
      final apk = await File('${directory.path}/app.apk').writeAsString('test');
      controller.updateFirConfig(
        const FirConfig(apiToken: 'test-token', bundleId: 'test.demo'),
      );
      final transferring = Completer<CancelToken>();
      final dio = container.read(dioProvider);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.uri.path == '/apps') {
              handler.resolve(
                Response(
                  requestOptions: options,
                  data: <String, dynamic>{
                    'id': 'test',
                    'short': 'demo',
                    'cert': <String, dynamic>{
                      'binary': <String, dynamic>{
                        'upload_url': 'https://example.invalid/upload',
                        'key': 'test',
                        'token': 'test',
                      },
                    },
                  },
                ),
              );
              return;
            }
            final token = options.cancelToken!;
            options.onSendProgress!(2, 4);
            transferring.complete(token);
            token.whenCancel.then((error) => handler.reject(error));
          },
        ),
      );
      final accepted = await call('upload_fir', {'filePath': apk.path});
      final token = await transferring.future.timeout(
        const Duration(seconds: 2),
      );
      expect(container.read(fvmControllerProvider).firUploadPhase, '上传中 50%');
      controller.cancelFirUpload(controller.firUpload!);
      expect(token.isCancelled, isTrue);
      final job = await done(accepted['operationId'] as String);
      expect(job['status'], 'cancelled');
      expect(container.read(fvmControllerProvider).errorMessage, isNull);
      expect(controller.selectedManagedProject!.fir.shortCode, isEmpty);
    },
  );
  test(
    'invalid build enum is rejected before scheduling or changing settings',
    () async {
      final rejected = await call('build', {'mode': 'invalid'});
      expect(rejected['ok'], isFalse);
      expect(rejected, isNot(contains('operationId')));
      expect((await call('list_operations'))['operations'], isEmpty);
      expect(
        container.read(fvmControllerProvider).projectBuildMode,
        ProjectBuildMode.release,
      );
    },
  );

  test(
    'project filters, settings, and config do not expose credentials or custom scripts',
    () async {
      final projects = await call('list_projects', {
        'tag': 'native',
        'query': 'OTHER',
        'type': 'android',
      });
      expect(projects['projects'], hasLength(1));
      expect(projects['projects'][0]['path'], '/other');
      final config = await call('get_project_config');
      expect(config['project']['pgyer']['apiKey'], '[configured]');
      expect(jsonEncode(config), isNot(contains('example-script-body')));
      final status = await call('get_mcp_status');
      expect(status['running'], isTrue, reason: status.toString());
      expect(status['activePort'], port);
      expect(status['version'], '1.2.3');
      expect(status['authenticationEnabled'], isTrue);
      expect(jsonEncode(status), isNot(contains('sample-manager-token')));
      final env = await call('get_environment');
      expect(env['installed'][0]['directory'], '/test-flutter');
      expect(env['settings'], contains('themeMode'));
      final saved = await submit('configure_project', {
        'runMode': 'release',
        'deviceId': 'two',
        'pgyer': {'updateDescription': 'notes'},
        'fir': {'appName': 'Demo'},
        'bugly': {'version': '2.0'},
      });
      expect(saved['status'], 'success', reason: saved.toString());
      final changed = controller.selectedManagedProject!;
      expect(changed.pgyer.apiKey, 'secret-api-key');
      expect(changed.pgyer.updateDescription, 'notes');
      expect(changed.fir.appName, 'Demo');
      expect(changed.bugly.version, '2.0');
      expect(changed.customCommandCode, 'example-script-body');
      expect(
        (await call('get_current_project'))['project']['runMode'],
        'release',
      );
      expect(
        (await submit('project_action', {
          'action': 'tags',
          'tags': [],
        }))['status'],
        'failed',
      );
      expect(controller.selectedManagedProject!.tags, ['production']);
      expect(
        (await submit('project_action', {
          'action': 'add_tag',
          'tag': 'new',
        }))['status'],
        'success',
      );
      expect(
        controller.selectedManagedProject!.tags,
        containsAll(['production', 'new']),
      );
    },
  );

  test(
    'Flutter inspection and paged log queries coexist with an active build',
    () async {
      final directory = await Directory.systemTemp.createTemp('mcp-log-');
      addTearDown(() => directory.delete(recursive: true));
      await File('${directory.path}/pubspec.yaml').writeAsString(
        'name: sample\nversion: 1.2.3+4\ndependencies:\n  flutter:\n    sdk: flutter\n',
      );
      final source = await File(
        '${directory.path}/run.log',
      ).writeAsString('WARN one[epoch]note[epoch]warn two');
      final build = await call('build');
      final inspected = await call('inspect_project', {
        'projectPath': directory.path,
      });
      expect(inspected['ok'], isTrue, reason: inspected.toString());
      expect(inspected['managed'], isFalse);
      expect(inspected['version'], '1.2.3');
      expect(inspected['buildNo'], '4');
      final read = await submit('parse_log', {
        'filePath': source.path,
        'isEncrypted': false,
        'query': 'WARN',
        'offset': 1,
        'limit': 1,
      });
      expect(read['readOnly'], isTrue);
      expect(read['result']['totalLines'], 3);
      expect(read['result']['matchingLines'], 2);
      expect(read['result']['lines'], ['warn two']);
      expect(
        (await submit('parse_log', {
          'filePath': '${directory.path}/pubspec.yaml',
        }))['status'],
        'failed',
      );
      expect(
        (await call('get_operation', {
          'operationId': build['operationId'],
        }))['status'],
        'running',
      );
      expect(controller.selectedManagedProject!.path, '/demo');
      controller.gate.complete();
      expect((await done(build['operationId'] as String))['status'], 'success');
    },
  );

  test(
    'native Android run flavor is independent from the ordered build flavors',
    () async {
      controller.selectTestAndroidProject();
      final result = await submit('configure_project', {
        'runFlavor': 'beta',
        'flavors': ['alpha', 'alpha'],
        'target': 'appbundle',
      });
      expect(result['status'], 'success', reason: result.toString());
      expect(controller.selectedManagedProject!.runFlavor, 'beta');
      expect(controller.selectedManagedProject!.selectedFlavors, ['alpha']);
      for (final args in <Map<String, dynamic>>[
        {'flavors': []},
        {'mode': 'profile'},
        {'runFlavor': 'unknown'},
        {'androidTargetPlatform': 'android-arm64'},
      ]) {
        expect((await submit('configure_project', args))['status'], 'failed');
      }
      expect(controller.selectedManagedProject!.selectedFlavors, ['alpha']);
      expect((await call('pub_get'))['ok'], isFalse);
    },
  );

  test(
    'runtime calls require the chosen device and route hot commands to an exact task',
    () async {
      expect((await call('run'))['ok'], isFalse);
      expect((await call('run', {'deviceId': 'missing'}))['ok'], isFalse);
      expect(
        (await call('run', {'deviceId': 'one', 'flavor': 'invalid'}))['ok'],
        isFalse,
      );
      expect(commands.calls, isEmpty);
      final started = await call('run', {
        'deviceId': 'one',
        'runMode': 'debug',
        'flavor': 'prod',
      });
      expect(started['ok'], isTrue, reason: started.toString());
      final first = commands.running.keys.single;
      expect(commands.calls.single, [
        'run',
        '--debug',
        '-d',
        'one',
        '--flavor',
        'prod',
      ]);
      commands.outputs[first]!(
        'Running Demo\nA Dart VM service is listening on http://127.0.0.1:5000/demo/\n',
      );
      final before = await call('get_runtime_status', {'tabId': first});
      expect(before['runMode'], 'debug');
      expect(before['vmServiceUri'], 'http://127.0.0.1:5000/demo/');
      expect(
        (await call('run', {'deviceId': 'two', 'runMode': 'release'}))['ok'],
        isTrue,
      );
      final second = commands.running.keys.last;
      expect(commands.calls.last, contains('--release'));
      expect((await call('hot_reload'))['ok'], isFalse);
      expect((await call('stop'))['ok'], isFalse);
      expect(
        (await call('stop', {'projectPath': '/other', 'taskId': first}))['ok'],
        isFalse,
      );
      expect((await call('hot_restart', {'taskId': second}))['ok'], isFalse);
      expect(
        (await call('read_console', {
          'projectPath': '/other',
          'tabId': first,
        }))['ok'],
        isFalse,
      );
      expect((await call('hot_reload', {'taskId': first}))['sent'], isTrue);
      expect((await call('hot_restart', {'taskId': first}))['sent'], isTrue);
      expect(commands.sent, ['reload:$first', 'restart:$first']);
      commands.outputs[first]!('example ERROR marker');
      final changes = await call('wait_for_runtime_change', {
        'tabId': first,
        'afterCursor': before['cursor'],
        'afterLogLength': before['logLength'],
        'tailChars': 6,
        'timeoutMs': 1000,
      });
      expect(changes['changed'], isTrue);
      expect(changes['log'], 'marker');
      expect(changes['logTruncated'], isTrue);
      expect(changes['runTaskId'], first);
      expect(changes['vmServiceUri'], before['vmServiceUri']);
      expect(
        (await call('read_console', {'tabId': first, 'tailChars': 0}))['log'],
        '',
      );
      final search = await call('search_console', {
        'tabId': first,
        'query': 'error',
      });
      expect(search['total'], 1);
      expect(search['matches'][0]['context'], contains('ERROR marker'));
      expect((await call('list_console_tabs'))['tabs'], hasLength(2));
      expect((await call('stop', {'taskId': second}))['stopped'], isTrue);
      expect(commands.sent.last, 'stop:$second');
      expect(commands.running.keys, [first]);
      expect((await call('run'))['ok'], isTrue);
      expect(commands.calls.last, contains('two'));
    },
  );

  test(
    'store queries use explicit scopes with no prompt, fallback or credential writes',
    () async {
      void setProfile(String path, String label) {
        keychain.items[profileKey(path)] = utf8.encode(
          jsonEncode({
            for (final item in ReviewStore.values)
              item.name: List.filled(
                item.credentialCount,
                '$label-${item.name}-secret',
              ),
          }),
        );
      }

      setProfile('', 'shared');
      setProfile('/demo', 'project');
      keychain.locked.add(profileKey('/other'));
      final overview = await call('get_store_profiles');
      expect(overview['stores'], hasLength(6));
      expect(overview['projectPath'], isNull);
      expect(overview['stores'][0]['status'], 'configured');
      expect(jsonEncode(overview), isNot(contains('-secret')));
      final other = await call('get_store_profiles', {'projectPath': '/other'});
      expect(other['locked'], isTrue);
      expect(other['stores'][0]['status'], 'authorization_required');
      final args = {
        'store': 'huawei',
        'packageName': 'test.demo',
        'versionCode': 31,
      };
      final locked = await submit('query_store_versions', {
        ...args,
        'projectPath': '/other',
      });
      expect(locked['status'], 'failed');
      expect(store.queries, isEmpty);
      final online = await submit('query_store_versions', {
        ...args,
        'kind': 'online',
      });
      expect(online['status'], 'success', reason: online.toString());
      expect(
        store.queries.single,
        'huawei:shared-huawei-secret:online:test.demo:31',
      );
      final both = await submit('query_store_versions', {
        ...args,
        'projectPath': '/demo',
      });
      expect(both['status'], 'success');
      expect(both['result']['online']['versionCode'], 31);
      expect(both['result']['errors']['review'], 'review unavailable');
      expect(store.queries.last, contains('project-huawei-secret'));
      final failed = await submit('query_store_versions', {
        ...args,
        'kind': 'review',
      });
      expect(failed['status'], 'failed');
      expect(failed['error'], contains('review unavailable'));
      final history = await call('store_upload_history', {
        'store': 'huawei',
        'packageName': 'test.demo',
      });
      expect(history['uploads'], hasLength(1));
      expect(history['uploads'][0]['sha256'], 'digest');
      expect(jsonEncode(history), isNot(contains('private-upload-reference')));
      final local = await call('get_store_record', {
        'packageName': 'test.demo',
        'versionName': '1.0',
      });
      expect(local['notes'], 'apk:test.demo-1.0');
      final managed = await call('get_store_record', {
        'projectPath': '/demo',
        'versionName': '1.0',
      });
      expect(managed['notes'], '/demo-1.0');
      expect(managed['channels']['huawei']['state'], 'ready');
      final drafts = await submit('list_store_drafts', {
        'store': 'honor',
        'packageName': 'test.demo',
      });
      expect(drafts['result']['drafts'], isEmpty);
      final task = await submit('get_oppo_task', {
        'packageName': 'test.demo',
        'versionCode': 31,
      });
      expect(task['result']['task']['reviewState'], 'processing');
      expect(
        jsonEncode(await call('list_operations')),
        isNot(contains('-secret')),
      );
      expect(controller.selectedManagedProject!.path, '/demo');
      expect(keychain.removals, isEmpty);
      expect(keychain.writes, isEmpty);
      expect(keychain.prompts, isEmpty);
    },
  );

  test(
    'APK metadata and batch signing keep originals and return per-file results',
    () async {
      final directory = await Directory.systemTemp.createTemp('mcp-apks-');
      addTearDown(() => directory.delete(recursive: true));
      final first = await File(
        '${directory.path}/sample.apk',
      ).writeAsString('original1');
      final second = await File(
        '${directory.path}/sample2.apk',
      ).writeAsString('original2');
      final info = await call('get_apk_info', {'filePath': first.path});
      expect(info['packageName'], 'test.demo', reason: info.toString());
      expect(info['versionCode'], '31');
      expect(info['hasVersion'], isTrue);
      final config = await call('get_signing_config');
      expect(config['hasSavedPassphrase'], isTrue);
      expect(jsonEncode(config), isNot(contains('signing-password')));
      final wrong = await submit('signing_info', {
        'filePath': '/not-selected.jks',
        'useSavedPassphrase': true,
      });
      expect(wrong['status'], 'failed');
      final result = await submit('sign_apks', {
        'outputDirectory': directory.path,
        'outputNamePrefix': 'demo-',
        'outputNameSuffix': '-final',
        'files': [
          {'filePath': first.path, 'outputName': 'good'},
          {'filePath': second.path, 'outputName': 'bad'},
        ],
      });
      expect(result['status'], 'failed');
      expect(result['result']['files'][0]['success'], isTrue);
      expect(result['result']['files'][1]['success'], isFalse);
      expect(signing.signed, ['demo-good-final.apk', 'demo-bad-final.apk']);
      expect(jsonEncode(result), isNot(contains('test-signing-password')));
      expect(await first.readAsString(), 'original1');
      expect(await second.readAsString(), 'original2');
    },
  );

  test(
    'standalone upload binds the project credential to this exact transfer',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'mcp-standalone-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final apk = await File(
        '${directory.path}/demo.apk',
      ).writeAsString('sample');
      controller.updateFirConfig(
        const FirConfig(
          apiToken: 'project-token',
          bundleId: 'different.bundle',
        ),
      );
      final params = {'filePath': apk.path, 'channel': 'fir'};
      final missing = await submit('upload_local_apk', {
        ...params,
        'accountProjectPath': '/other',
      });
      expect(missing['status'], 'failed');
      final transferring = Completer<CancelToken>();
      final credentials = Completer<Map>();
      container
          .read(dioProvider)
          .interceptors
          .add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                if (options.uri.path == '/apps') {
                  credentials.complete(options.data as Map);
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      data: <String, dynamic>{
                        'id': 'example',
                        'short': 'demo',
                        'cert': <String, dynamic>{
                          'binary': <String, dynamic>{
                            'upload_url': 'https://example.invalid/upload',
                            'key': 'test',
                            'token': 'test',
                          },
                        },
                      },
                    ),
                  );
                  return;
                }
                final token = options.cancelToken!;
                options.onSendProgress!(2, 4);
                transferring.complete(token);
                token.whenCancel.then((error) => handler.reject(error));
              },
            ),
          );
      controller.selectTestAndroidProject();
      final started = await call('upload_local_apk', {
        ...params,
        'accountProjectPath': '/demo',
      });
      final token = await transferring.future.timeout(
        const Duration(seconds: 2),
      );
      final body = await credentials.future;
      expect(body['api_token'], 'project-token');
      expect(body['bundle_id'], 'test.demo');
      final status = await call('get_upload_status');
      expect(status['standalone']['fir']['active'], isTrue);
      expect(status['standalone']['fir']['accountProjectPath'], '/demo');
      // fir.im reserves the first 20% for preparation and the app icon.
      expect(status['standalone']['fir']['progress'], closeTo(0.6, 0.00001));
      expect(status['standalone']['fir']['phase'], '上传中 50%');
      expect(status['local']['fir']['active'], isFalse);
      expect(
        (await call('cancel_upload', {
          'operationId': missing['operationId'],
        }))['ok'],
        isFalse,
      );
      expect(token.isCancelled, isFalse);
      final cancelled = await call('cancel_upload', {
        'operationId': started['operationId'],
      });
      expect(cancelled['fileSent'], isFalse);
      expect(token.isCancelled, isTrue);
      expect(
        (await done(started['operationId'] as String))['status'],
        'cancelled',
      );
      expect(controller.selectedManagedProject!.path, '/other');
      expect(
        container
            .read(fvmControllerProvider)
            .managedProjects
            .first
            .fir
            .shortCode,
        isEmpty,
      );
    },
  );

  if (Platform.environment['FLUTTER_MANAGER_MCP_INTEGRATION'] == '1') {
    test(
      'real stdio bundle and Python helper call the authenticated desktop bridge',
      () async {
        final environment = {
          'FLUTTER_MANAGER_HOST': '127.0.0.1',
          'FLUTTER_MANAGER_PORT': '$port',
          'FLUTTER_MANAGER_TOKEN': 'sample-manager-token',
        };
        final result = await Process.run(
          'node',
          [
            '--input-type=module',
            '-e',
            r'''
import {Client} from '@modelcontextprotocol/sdk/client/index.js';
import {StdioClientTransport} from '@modelcontextprotocol/sdk/client/stdio.js';
import assert from 'node:assert/strict';
const client = new Client({name:'manager-bridge-test',version:'1'}, {capabilities:{}});
await client.connect(new StdioClientTransport({
  command:process.execPath, args:['dist/flutter-manager-mcp.mjs'],env:process.env,
}));
try {
  const call = async (name,args={}) => JSON.parse((await client.callTool({
    name:'flutter_manager_'+name, arguments:args,
  })).content[0].text);
  const caps=await call('get_capabilities');
  const list=(await client.listTools()).tools.map(t=>t.name);
  assert.deepEqual(list,caps.commands.map(s=>'flutter_manager_'+s));
  assert.equal(caps.apiVersion,3);
  assert.equal((await call('list_projects',{tag:'native'})).projects[0].path,'/other');
  const job=await call('configure_project',{projectPath:'/demo',runMode:'release'});
  assert.equal(job.accepted,true);
  let current;
  for (let attempt=0;attempt<50;attempt++) {
    current=await call('get_operation',{operationId:job.operationId});
    if(current.status!=='running') break;
    await new Promise(resolve=>setTimeout(resolve,20));
  }
  assert.equal(current.status,'success');
  assert.equal((await call('get_project_config')).project.runMode,'release');
  await assert.rejects(call('configure_project',{pgyer:{apiKey:'refused'}}));
  await assert.rejects(call('clean'));
  console.log(list.length);
} finally {
  await client.close();
}
''',
          ],
          workingDirectory: 'mcp_server',
          environment: environment,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(
          int.parse(result.stdout.toString().trim()),
          (await McpCatalog.load()).commands.length,
        );
        final file = await File(
          '${(await Directory.systemTemp.createTemp('mcp-e2e-')).path}/example.log',
        ).writeAsString('alpha[epoch]beta');
        addTearDown(() => file.parent.delete(recursive: true));
        final helper = await Process.run('python3', [
          'codex_skills/flutter-manager-mcp/scripts/call_flutter_manager.py',
          'parse_log',
          '--args-json',
          jsonEncode({'filePath': file.path, 'isEncrypted': false}),
          '--wait',
        ], environment: environment);
        expect(helper.exitCode, 0, reason: helper.stderr.toString());
        expect(jsonDecode(helper.stdout as String)['result']['lines'], [
          'alpha',
          'beta',
        ]);
      },
    );
  }

  test(
    'build ignores automatic cleanup, symbol uploads and scripts, and cancels by id',
    () async {
      await File(
        '${storage.path}/pubspec.yaml',
      ).writeAsString('name: demo\nversion: 1.2.3+4\n');
      controller.testBuildAt(storage.path);
      final build = await call('build', {'target': 'apk', 'mode': 'release'});
      final taskId = await commands.launched.future.timeout(
        const Duration(seconds: 2),
      );
      expect(commands.calls, hasLength(1));
      expect(commands.calls.single.take(3), ['build', 'apk', '--release']);
      expect(container.read(fvmControllerProvider).cleanBeforeBuild, isTrue);
      expect(controller.selectedManagedProject!.bugly.enabled, isTrue);
      expect(controller.selectedManagedProject!.useCustomCommands, isTrue);
      expect(
        (await call('cancel_operation', {'operationId': 'wrong-id'}))['ok'],
        isFalse,
      );
      expect(commands.sent, isEmpty);
      final cancelled = await call('cancel_operation', {
        'operationId': build['operationId'],
      });
      expect(
        cancelled['cancelRequested'],
        isTrue,
        reason: cancelled.toString(),
      );
      expect(commands.sent, ['stop:$taskId']);
      final result = await done(build['operationId'] as String);
      expect(result['status'], 'cancelled');
      final history = await call('build_history');
      expect(history['sessions'][0]['status'], 'stopped');
      expect(
        (await call('cancel_operation', {
          'operationId': build['operationId'],
        }))['ok'],
        isFalse,
      );
    },
  );

  test(
    'new projects use installed SDKs and can be cancelled without importing them',
    () async {
      final params = {
        'name': 'demo',
        'directoryName': 'demo',
        'parentDirectory': storage.path,
      };
      final wrong = await submit('create_project', {
        ...params,
        'sdkDirectory': '/nonexistent-sdk',
      });
      expect(wrong['status'], 'failed');
      expect(creation.started.isCompleted, isFalse);
      final create = await call('create_project', {
        ...params,
        'sdkVersion': 'stable',
      });
      final options = await creation.started.future.timeout(
        const Duration(seconds: 2),
      );
      expect(options.sdkDirectory, '/test-flutter');
      expect(options.sdkVersion, 'stable');
      final cancelled = await call('cancel_operation', {
        'operationId': create['operationId'],
      });
      expect(cancelled['cancelRequested'], isTrue);
      expect(
        (await done(create['operationId'] as String))['status'],
        'cancelled',
      );
      expect(controller.selectedManagedProject!.path, '/demo');
    },
  );

  test(
    'inspect_artifact and export_mcp_bundle operate on local files without replacing them',
    () async {
      final file = await File(
        '${storage.path}/example.aab',
      ).writeAsString('artifact test');
      final inspect = await submit('inspect_artifact', {'filePath': file.path});
      expect(inspect['status'], 'success');
      expect(inspect['result']['type'], 'aab');
      expect(
        inspect['result']['sha256'],
        sha256.convert(await file.readAsBytes()).toString(),
      );
      final previous = await File(
        '${storage.path}/flutter-manager-mcp.mjs',
      ).writeAsString('keep this');
      final bundle = await submit('export_mcp_bundle', {
        'parentDirectory': storage.path,
      });
      expect(bundle['status'], 'success', reason: bundle.toString());
      expect(bundle['result']['source'], 'bundled');
      expect(await previous.readAsString(), 'keep this');
      expect(
        await File(bundle['result']['serverPath'] as String).exists(),
        isTrue,
      );
      final schema = File(
        "${bundle['result']['skillPath']}/references/tools.json",
      );
      expect(
        (jsonDecode(await schema.readAsString()) as Map).keys,
        (await McpCatalog.load()).commands,
      );
      expect(
        (await call('get_mcp_status'))['serverPath'],
        isNot(bundle['result']['serverPath']),
      );
    },
  );

  test(
    'an unresponsive version plugin cannot block listener diagnostics',
    () async {
      delayedVersion = Completer<PackageInfo>().future;
      final status = await call(
        'get_mcp_status',
      ).timeout(const Duration(seconds: 5));
      expect(status['version'], isNull);
      expect(status['running'], isTrue);
      expect(status['activePort'], port);
    },
  );

  test(
    'concurrent project selection blocks other mutations but keeps reads available',
    () async {
      projects.pause = Completer<void>();
      final selection = call('select_project', {'projectPath': '/demo'});
      await projects.started.future.timeout(const Duration(seconds: 2));
      try {
        expect((await call('run', {'deviceId': 'one'}))['ok'], isFalse);
        expect(
          (await call('configure_project', {'deviceId': 'two'}))['ok'],
          isFalse,
        );
        expect((await call('list_projects'))['ok'], isTrue);
        expect(commands.calls, isEmpty);
      } finally {
        projects.pause!.complete();
      }
      expect((await selection)['ok'], isTrue);
      expect((await call('list_devices'))['ok'], isTrue);
    },
  );

  test(
    'active MCP signing progress is visible to status queries and resets after completion',
    () async {
      signing.pause = Completer<void>();
      final file = await File(
        '${storage.path}/demo.apk',
      ).writeAsString('fixture');
      final accepted = await call('sign_apk', {
        'filePath': file.path,
        'outputName': 'demo',
      });
      await signing.started.future.timeout(const Duration(seconds: 2));
      try {
        final status = await call('get_signing_config');
        final operation = await call('get_operation', {
          'operationId': accepted['operationId'],
        });
        expect(status['running'], isTrue);
        expect(status['mcp'], {
          'filePath': file.path,
          'completed': 0,
          'total': 1,
        });
        expect(operation['progress']['signing'], status['mcp']);
      } finally {
        signing.pause!.complete();
      }
      expect(
        (await done(accepted['operationId'] as String))['status'],
        'success',
      );
      expect((await call('get_signing_config'))['running'], isFalse);
    },
  );
}
