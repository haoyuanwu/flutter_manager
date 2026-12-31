import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken, Dio, InterceptorsWrapper;
import 'package:flutter_manager/src/data/distribution_service.dart';
import 'package:flutter_manager/src/data/build_directory_watcher.dart';
import 'package:flutter_manager/src/data/external_opener.dart';
import 'package:flutter_manager/src/data/fir_service.dart';
import 'package:flutter_manager/src/data/apk_signing_service.dart';
import 'package:flutter_manager/src/data/store_review_credentials.dart';
import 'package:flutter_manager/src/data/store_review_service.dart';
import 'package:flutter_manager/src/data/build_history_repository.dart';
import 'package:flutter_manager/src/domain/build_history_models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_manager/src/app.dart';
import 'package:flutter_manager/src/data/pub_environment_service.dart';
import 'package:flutter_manager/src/data/apk_install_service.dart';
import 'package:flutter_manager/src/data/mcp_ai_setup_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/local_project_service.dart';
import 'package:flutter_manager/src/data/flutter_command_service.dart';
import 'package:flutter_manager/src/data/fvm_service.dart';
import 'package:flutter_manager/src/data/project_repository.dart';
import 'package:flutter_manager/src/domain/models.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_manager/src/presentation/providers.dart';
import 'package:flutter_manager/src/presentation/pages/console_window_page.dart';

import 'fake_store_keychain.dart';

final _searchLog = List.generate(140, (index) {
  final content = 'x' * (index % 7 == 0 ? 100 : 8);
  final match = {5, 65, 125}.contains(index) ? ' TARGET' : '';
  return '$index $content$match';
}).join('\n');

class _TestPubEnvironmentService extends PubEnvironmentService {
  @override
  Future<List<String>> getSystemPath() async => const ['/tmp/fvm/bin'];
}

class _RefreshProjectService extends LocalProjectService {
  int refreshCount = 1;

  @override
  Future<FlutterProject> inspectProject(String path) async => FlutterProject(
    name: 'demo',
    path: path,
    lastOpened: DateTime(2026, 1, ++refreshCount),
    hasAndroid: true,
    bugly: const BuglyUploadConfig(version: 'old-gradle-version', buildNo: '1'),
  );

  @override
  Future<({String? bundleId, String? version, String? buildNo})>
  readProjectInfo(String path) async =>
      (bundleId: null, version: '2.3.0', buildNo: '42');
}

class _MemoryProjectRepository extends ProjectRepository {
  @override
  Future<void> save(List<FlutterProject> projects) async {}
}

class _TestApkInstallService extends ApkInstallService {
  _TestApkInstallService() : super(ProcessRunner(), PubEnvironmentService());

  @override
  Future<List<AndroidDevice>> listDevices() async => const [
    AndroidDevice(id: 'online-1', status: 'device', model: 'Pixel 8'),
    AndroidDevice(id: 'offline-1', status: 'offline'),
  ];
}

class _TestController extends FvmController {
  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    fvmVersion: '4.1.1',
    latestFvmVersion: '4.1.2',
    globalVersion: '3.44.2',
    installed: const [
      InstalledSdk(
        name: '3.43.0',
        flutterVersion: '3.43.0',
        dartVersion: '3.12.0',
        directory: '/tmp/fvm/versions/3.43.0',
      ),
    ],
    hasFvmUpdate: true,
    hasFlutterUpdate: true,
    activeVersion: '3.44.4',
    downloadProgress: .3,
    downloadReceivedBytes: 10 * 1024 * 1024,
    downloadTotalBytes: 100 * 1024 * 1024,
    downloadBytesPerSecond: 2 * 1024 * 1024,
    downloadPhase: '正在下载',
    projectPath: '/tmp/demo',
    selectedManagedProjectPath: '/tmp/demo',
    showMainWindowConsole: true,
    managedProjects: [
      FlutterProject(
        name: 'demo',
        path: '/tmp/demo',
        lastOpened: DateTime(2026),
        hasAndroid: true,
        androidFlavors: const ['dev', 'prod'],
        androidBuildTypes: const ['debug', 'release'],
        bugly: const BuglyUploadConfig(version: '1.0.0', buildNo: '7'),
      ),
    ],
  );

  @override
  Future<void> initialize() async {}

  @override
  Future<void> ignoreFvmUpdate() async {
    state = state.copyWith(hasFvmUpdate: false);
  }

  @override
  Future<void> ignoreFlutterUpdate() async {
    state = state.copyWith(hasFlutterUpdate: false);
  }

  @override
  Future<void> renameManagedProject(String path, String alias) async {
    state = state.copyWith(
      managedProjects: state.managedProjects
          .map(
            (project) => project.path == path
                ? project.copyWith(alias: alias.trim())
                : project,
          )
          .toList(),
    );
  }
}

class _VersionRemovalFvm extends FvmService {
  _VersionRemovalFvm(super.environment);

  String? removedVersion;

  @override
  Future<void> removeVersion(String version) async {
    removedVersion = version;
  }

  @override
  Future<List<InstalledSdk>> listInstalled() async => [];

  @override
  Future<String?> globalVersion() async => null;
}

class _VersionsController extends _TestController {
  _VersionsController({this.globalVersion = '3.50.0'});

  final String? globalVersion;
  String? openedDirectory;

  @override
  Future<void> openInstalledFlutterDirectory(String path) async {
    openedDirectory = path;
  }

  void addSameVersionInAnotherDirectory() {
    final sdk = state.installed.single;
    state = state.copyWith(
      installed: [
        sdk.copyWith(name: '3.50.2', directory: '/tmp/fvm/versions/3.50.2'),
        sdk,
      ],
    );
  }

  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    globalVersion: globalVersion,
    installed: const [
      InstalledSdk(
        name: '3.50.0',
        flutterVersion: '3.50.2',
        dartVersion: '3.14.2',
        directory: '/tmp/fvm/versions/3.50.0',
        isSetup: true,
      ),
    ],
    releases: [
      for (final version in ['3.50.3', '3.50.2', '3.50.2', '3.50.0'])
        FlutterRelease(
          version: version,
          channel: ReleaseChannel.stable,
          archiveUrl: '',
          sha256: '',
          releaseDate: DateTime(2026, 12),
        ),
    ],
  );
}

class _DeferredFir extends FirService {
  _DeferredFir() : super(Dio());

  late CancelToken token;
  late void Function(double, String) report;
  late Completer<FirUploadResult> response;

  @override
  Future<FirUploadResult> uploadApp({
    required String apiToken,
    required String filePath,
    required String appName,
    required String bundleId,
    required String version,
    required String build,
    String? changelog,
    void Function(double, String)? onProgress,
    CancelToken? cancelToken,
  }) {
    token = cancelToken!;
    report = onProgress!;
    response = Completer<FirUploadResult>();
    return response.future;
  }
}

class _CenterArtifacts extends DistributionService {
  _CenterArtifacts([this.items = const []]);

  List<DistributionArtifact> items;
  final deleted = <String>[];
  DistributionArtifact? local;

  @override
  Future<List<DistributionArtifact>> scanArtifacts(
    String projectPath, {
    bool deduplicate = true,
  }) async => items;

  @override
  Future<DistributionArtifact?> chooseArtifact() async => local;

  @override
  Future<({int deleted, Map<String, String> failures})> deleteArtifacts(
    String projectPath,
    Iterable<DistributionArtifact> files,
  ) async {
    deleted.addAll(files.map((file) => file.path));
    items = items.where((item) => !deleted.contains(item.path)).toList();
    return (deleted: files.length, failures: <String, String>{});
  }
}

class _CenterProjects extends LocalProjectService {
  _CenterProjects(this.artifacts);

  final _CenterArtifacts artifacts;
  final cleared = <String>[];

  @override
  Future<bool> clearBuildDirectory(
    String projectPath, {
    String? expectedBuildDirectory,
  }) async {
    cleared.add(projectPath);
    artifacts.items = [];
    return true;
  }
}

class _CenterWatcher extends BuildDirectoryWatcher {
  void Function()? notify;

  @override
  void watch(String projectPath, void Function() onChange) => notify = onChange;

  @override
  void stop() => notify = null;
}

class _CenterHistory extends BuildHistoryRepository {
  int loads = 0;

  @override
  Future<BuildHistorySnapshot> load({bool tolerateErrors = true}) async {
    loads++;
    return const BuildHistorySnapshot();
  }
}

class _InstallerCenterController extends _TestController {
  final packaged = <MacosPackageArchitecture>[];
  @override
  FvmState build() {
    final initial = super.build();
    return initial.copyWith(
      managedProjects: [
        initial.managedProjects.first.copyWith(
          hasMacos: true,
          hasWindows: true,
        ),
      ],
    );
  }

  @override
  Future<void> packageMacosDmgs(
    List<MacosPackageArchitecture> architectures,
  ) async {
    packaged.addAll(architectures);
  }
}

class _McpSetupController extends _TestController {
  @override
  FvmState build() => super.build().copyWith(
    activeVersion: null,
    mcpServerEnabled: false,
    mcpServerPort: 18999,
    mcpServerToken: 'test-only-token',
  );

  @override
  Future<void> setMcpServerEnabled(bool enabled) async {
    state = state.copyWith(mcpServerEnabled: enabled);
  }

  @override
  Future<bool> ensureMcpServerRunning() async {
    await setMcpServerEnabled(true);
    return true;
  }
}

class _TempMcpSetupService extends McpAiSetupService {
  _TempMcpSetupService(this.directory);
  final String directory;

  @override
  Future<McpAiSetupFiles> prepare({
    required String directory,
    String serverPath = '',
    String skillPath = '',
  }) async {
    final server = File('${this.directory}/flutter-manager-mcp.mjs');
    server.writeAsStringSync('test-server');
    final skill = '${this.directory}/flutter-manager-mcp';
    for (final name in McpAiSetupService.skillFiles) {
      final file = File('$skill/$name');
      file.createSync(recursive: true);
      file.writeAsStringSync('test-skill-file');
    }
    return McpAiSetupFiles(serverPath: server.path, skillPath: skill);
  }
}

class _McpSetupEnvironment extends PubEnvironmentService {
  String _server = '';
  String _skill = '';

  @override
  String get mcpServerExecutablePath => _server;
  @override
  String get mcpSkillPath => _skill;
  @override
  Future<void> setMcpServerExecutablePath(String path) async => _server = path;
  @override
  Future<void> setMcpSkillPath(String path) async => _skill = path;
}

class _MissingFvmController extends FvmController {
  @override
  FvmState build() => const FvmState(loading: true);

  @override
  Future<void> initialize() async {
    state = state.copyWith(loading: false);
  }
}

class _CloseTabController extends FvmController {
  _CloseTabController(this.stopGate);

  final Completer<void> stopGate;
  final List<String> stoppedTaskIds = [];

  @override
  FvmState build() => const FvmState(
    consoleTabs: [
      ConsoleTabInfo(
        id: 'run::demo',
        projectPath: 'demo',
        title: '运行项目',
        running: true,
      ),
      ConsoleTabInfo(id: 'build::demo', projectPath: 'demo', title: '构建完成'),
    ],
    selectedConsoleTabId: 'run::demo',
  );

  @override
  Future<void> stopProjectCommand(String taskId) async {
    stoppedTaskIds.add(taskId);
    await stopGate.future;
  }
}

class _PendingProcess implements Process {
  final _exit = Completer<int>();
  bool killed = false;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    _exit.complete(0);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AllConsoleTabsController extends FvmController {
  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    selectedManagedProjectPath: '/tmp/project-a',
    managedProjects: [
      FlutterProject(
        name: 'project-a',
        alias: '项目 A',
        path: '/tmp/project-a',
        lastOpened: DateTime(2026),
      ),
      FlutterProject(
        name: 'project-b',
        alias: '项目 B',
        path: '/tmp/project-b',
        lastOpened: DateTime(2026),
      ),
    ],
    consoleTabs: [
      const ConsoleTabInfo(
        id: 'run::/tmp/project-a',
        projectPath: '/tmp/project-a',
        title: '运行',
        running: true,
      ),
      const ConsoleTabInfo(
        id: 'build::/tmp/project-b',
        projectPath: '/tmp/project-b',
        title: '构建',
      ),
      ...List.generate(
        12,
        (index) => ConsoleTabInfo(
          id: 'history::$index',
          projectPath: '/tmp/project-a',
          title: '历史命令 $index',
        ),
      ),
    ],
    selectedConsoleTabId: 'run::/tmp/project-a',
    commandLog: '只属于项目 A 的日志',
  );

  @override
  Future<void> initialize() async {}
}

class _LogoListController extends _AllConsoleTabsController {
  @override
  Future<void> selectManagedProject(String path) async {
    state = state.copyWith(selectedManagedProjectPath: path);
  }
}

class _RunConsoleController extends FvmController {
  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    autoOpenConsoleWindow: false,
    installed: const [
      InstalledSdk(
        name: '3.44.0',
        flutterVersion: '3.44.0',
        dartVersion: '3.12.0',
        directory: '/tmp/flutter',
      ),
    ],
    managedProjects: [
      FlutterProject(
        name: 'demo',
        path: '/tmp/demo',
        lastOpened: DateTime(2026),
      ),
    ],
    selectedManagedProjectPath: '/tmp/demo',
    consoleTabs: const [
      ConsoleTabInfo(
        id: 'build::/tmp/demo',
        projectPath: '/tmp/demo',
        title: '构建',
      ),
    ],
  );
}

class _FakeRunCommandService extends FlutterCommandService {
  _FakeRunCommandService()
    : super(FvmService(PubEnvironmentService()), ProcessRunner());

  final completion = Completer<int>();
  void Function(String)? emit;
  bool restarted = false;

  @override
  Future<int> run({
    required String taskId,
    required String projectPath,
    required List<String> arguments,
    required void Function(String output) onOutput,
  }) {
    emit = onOutput;
    return completion.future;
  }

  @override
  Future<void> hotRestart(String taskId) async {
    restarted = true;
  }
}

class _RerunConsoleController extends FvmController {
  bool runStarted = false;

  @override
  FvmState build() => const FvmState(
    selectedManagedProjectPath: '/tmp/demo',
    consoleTabs: [
      ConsoleTabInfo(
        id: 'run::/tmp/demo',
        projectPath: '/tmp/demo',
        title: '运行',
      ),
      ConsoleTabInfo(
        id: 'build::/tmp/demo',
        projectPath: '/tmp/demo',
        title: '构建',
      ),
    ],
    selectedConsoleTabId: 'build::/tmp/demo',
    commandLog: '旧构建日志',
  );

  @override
  Future<void> runManagedProject() async {
    runStarted = true;
  }
}

class _SearchConsoleController extends FvmController {
  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    showMainWindowConsole: true,
    managedProjects: [
      FlutterProject(
        name: 'search',
        path: '/tmp/search',
        lastOpened: DateTime(2026),
      ),
    ],
    selectedManagedProjectPath: '/tmp/search',
    consoleTabs: const [
      ConsoleTabInfo(
        id: 'run::/tmp/search',
        projectPath: '/tmp/search',
        title: '运行',
      ),
    ],
    selectedConsoleTabId: 'run::/tmp/search',
    commandLog: _searchLog,
  );

  @override
  Future<void> initialize() async {}
}

class _ReviewWebsiteOpener extends ExternalOpener {
  final launches = <(String, String?)>[];

  @override
  Future<List<({String name, String path})>> installedBrowsers() async => [
    (name: 'Firefox', path: '/fake/Firefox.app'),
  ];

  @override
  Future<void> openUrl(String url) async => launches.add((url, null));

  @override
  Future<void> openUrlInBrowser(String url, String browserPath) async =>
      launches.add((url, browserPath));
}

class _ReviewProjectInfo extends LocalProjectService {
  @override
  Future<String?> readAndroidApplicationId(String path) async =>
      path == '/tmp/demo' ? 'com.example.gradle' : null;
}

class _ReviewRecords extends StoreReviewService {
  @override
  Future<List<ApkUploadEntry>> uploadHistory(
    ReviewStore store,
    List<String> credentials, {
    String? fingerprint,
  }) async => [];

  var reviewState = StoreReviewState.reviewing;
  StoreVersionStatus? reviewResult;
  final queries = <(ReviewStore, String, StoreVersionKind, int?)>[];

  @override
  Future<StoreVersionStatus> query(
    ReviewStore store,
    List<String> credentials,
    String packageName, {
    required StoreVersionKind kind,
    int? versionCode,
  }) async {
    queries.add((store, packageName, kind, versionCode));
    return kind == StoreVersionKind.online
        ? StoreVersionStatus('已上架', name: '1.0.3', code: 103)
        : reviewResult ??
              StoreVersionStatus.review(reviewState, name: '1.0.4', code: 104);
  }

  @override
  Future<ReviewRecord?> recordFor(
    String releaseScope,
    String versionName,
  ) async => null;
}

class _StagedReviewUpload implements StoreReviewUpload {
  @override
  bool historySaved = true;

  _StagedReviewUpload(this.store, this.artifact);
  @override
  StoreVersionStatus? get reviewAtUpload => StoreVersionStatus.review(
    StoreReviewState.rejected,
    code: artifact.versionCode,
  );
  @override
  final ReviewStore store;
  @override
  final ReviewArtifact artifact;
  @override
  bool matchesCredentials(List<String>? credentials) => credentials != null;
  List<String>? submissionSettings;
  @override
  void applySubmissionSettings(List<String> values) =>
      submissionSettings = values;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BatchReviewRecords extends _ReviewRecords {
  bool showHistory = false;
  @override
  Future<List<ReviewArtifact>> remotePackages(
    ReviewStore store,
    List<String> credentials,
    String packageName,
  ) async => [];
  @override
  Future<List<ApkUploadEntry>> uploadHistory(
    ReviewStore store,
    List<String> credentials, {
    String? fingerprint,
  }) async => [
    if (showHistory && store == ReviewStore.huawei)
      ApkUploadEntry(
        'existing.apk',
        'com.example.app',
        '2.1.0',
        21,
        'a' * 64,
        DateTime(2026),
      ),
  ];

  Completer<void>? uploadGate;
  StoreReviewException? submissionError;
  final uploaded = <ReviewStore>[];
  final submitted = <(ReviewStore, String)>[];
  final submissionSettings = <ReviewStore, List<String>?>{};
  final receipts = <String, ReviewReceipt>{};

  @override
  Future<StoreReviewUpload> upload({
    required ReviewStore store,
    required List<String> credentials,
    required ReviewArtifact apk,
    required String releaseScope,
  }) async {
    uploaded.add(store);
    await uploadGate?.future;
    return _StagedReviewUpload(store, apk);
  }

  @override
  Future<void> submit({
    required StoreReviewUpload upload,
    required String notes,
    required void Function(String) onProgress,
  }) async {
    if (submissionError case final error?) throw error;
    submitted.add((upload.store, notes));
    submissionSettings[upload.store] =
        (upload as _StagedReviewUpload).submissionSettings;
    final apk = upload.artifact;
    receipts[upload.store.name] = ReviewReceipt(
      apk.packageName,
      apk.versionCode,
      apk.fingerprint,
      '已提交',
    );
  }

  @override
  Future<ReviewRecord?> recordFor(
    String releaseScope,
    String versionName,
  ) async =>
      receipts.isEmpty ? null : ReviewRecord('修复启动时的显示问题', Map.of(receipts));
}

class _BatchReviewArtifacts extends DistributionService {
  _BatchReviewArtifacts(
    this.directory, {
    this.names = const ['app-huawei-release.apk', 'app-honor-release.apk'],
  });
  final Directory directory;
  final List<String> names;

  @override
  Future<List<DistributionArtifact>> scanArtifacts(
    String projectPath, {
    bool deduplicate = true,
  }) async => [
    for (final name in names)
      DistributionArtifact(
        path: '${directory.path}/$name',
        name: name,
        type: DistributionArtifactType.apk,
        size: 1,
        modified: DateTime(2026),
      ),
  ];
}

class _ReviewCredentials extends StoreReviewCredentials {
  final scopes = <String, Map<ReviewStore, List<String>>>{};
  final reads = <String>[];
  String? deniedScope;
  @override
  Future<StoreCredentialProfile> load(String scope) async {
    reads.add(scope);
    if (scope == deniedScope) throw const StoreReviewException('已取消钥匙串授权');
    return StoreCredentialProfile(scopes[scope] ?? const {});
  }

  @override
  Future<void> save(
    String scope,
    ReviewStore store,
    List<String> values,
  ) async {
    scopes.putIfAbsent(scope, () => {})[store] = values;
  }
}

class _ReviewProjectArtifacts extends DistributionService {
  @override
  Future<List<DistributionArtifact>> scanArtifacts(
    String projectPath, {
    bool deduplicate = true,
  }) async => [
    DistributionArtifact(
      path: '$projectPath/app-huawei-release.apk',
      name: 'app-huawei-release.apk',
      type: DistributionArtifactType.apk,
      size: 1,
      modified: DateTime(2026),
    ),
  ];
}

class _ReviewProjectApk extends ApkSigningService {
  _ReviewProjectApk() : super(ProcessRunner());
  @override
  Future<ApkInfo> extractApkInfo(String apkPath) async => ApkInfo(
    path: apkPath,
    name: 'app-huawei-release.apk',
    packageName: 'com.example.app',
    versionName: '2.1.0',
    versionCode: '21',
  );
}

void main() {
  final projectKey = sha256.convert(utf8.encode('/tmp/demo')).toString();
  final mergedKey = '$projectKey.profile-v2';
  Future<_ReviewRecords> openLockedReview(
    WidgetTester tester,
    FakeStoreKeychain keychain,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final review = _ReviewRecords();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          storeReviewCredentialsProvider.overrideWithValue(
            StoreReviewCredentials(keychain: keychain),
          ),
          storeReviewServiceProvider.overrideWithValue(review),
          localProjectServiceProvider.overrideWithValue(_ReviewProjectInfo()),
          packageInfoProvider.overrideWith(
            (ref) async => PackageInfo(
              appName: 'Flutter Manager',
              packageName: 'example.manager',
              version: '1.0.0',
              buildNumber: '1',
            ),
          ),
          distributionServiceProvider.overrideWithValue(
            _ReviewProjectArtifacts(),
          ),
          apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.pumpAndSettle();
    expect(keychain.reads, isEmpty);
    await tester.tap(find.text('发布提审'));
    await tester.pumpAndSettle();
    expect(find.text('app-huawei-release.apk'), findsOneWidget);
    expect(keychain.prompts, isEmpty);
    return review;
  }

  testWidgets('one project grant, no prompt on start, denial or navigation', (
    tester,
  ) async {
    final keychain = FakeStoreKeychain();
    keychain.items[mergedKey] = utf8.encode('{"huawei":["id","secret"]}');
    keychain.locked.add(mergedKey);
    final review = await openLockedReview(tester, keychain);
    final grant = find.byKey(const ValueKey('authorize-store-profile'));
    expect(grant, findsOneWidget);
    expect(find.text('待授权'), findsNWidgets(ReviewStore.values.length));
    expect(find.text('未配置'), findsNothing);
    expect(find.text('授权'), findsNothing);
    expect(keychain.reads, [mergedKey]);
    expect(review.queries, isEmpty);
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '批量上传'))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '批量提审'))
          .onPressed,
      isNull,
    );

    keychain.cancel = true;
    await tester.ensureVisible(grant);
    await tester.tap(grant);
    await tester.pumpAndSettle();
    expect(find.textContaining('未获得钥匙串授权'), findsOneWidget);
    await tester.pump(const Duration(minutes: 1));
    await tester.tap(find.text('概览').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('发布提审').first);
    await tester.pumpAndSettle();
    expect(grant, findsOneWidget);
    expect(keychain.prompts, [mergedKey]);
    expect(keychain.reads, [mergedKey, mergedKey]);
    expect(review.queries, isEmpty);

    keychain.cancel = false;
    await tester.ensureVisible(grant);
    await tester.tap(grant);
    await tester.pumpAndSettle();
    expect(grant, findsNothing);
    expect(keychain.prompts, [mergedKey, mergedKey]);
    expect(keychain.reads, [mergedKey, mergedKey, mergedKey]);
    expect(review.queries, [
      (ReviewStore.huawei, 'com.example.app', StoreVersionKind.online, null),
    ]);
    expect(keychain.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'legacy grants in review and settings share progress and never cascade',
    (tester) async {
      final keychain = FakeStoreKeychain();
      final huawei = '$projectKey.huawei';
      final honor = '$projectKey.honor';
      for (final key in [huawei, honor]) {
        keychain.items[key] = utf8.encode('["id","secret"]');
        keychain.locked.add(key);
      }
      final review = await openLockedReview(tester, keychain);
      final first = find.byKey(const ValueKey('authorize-store-huawei'));
      final second = find.byKey(const ValueKey('authorize-store-honor'));
      expect(find.textContaining('2 个商店'), findsOneWidget);
      expect(find.text('授权'), findsNWidgets(2));
      expect(review.queries, isEmpty);
      keychain.grant = Completer();
      await tester.ensureVisible(first);
      await tester.tap(first);
      await tester.pump();
      expect(find.text('等待授权…'), findsOneWidget);
      expect(tester.widget<OutlinedButton>(second).onPressed, isNull);
      expect(keychain.prompts, [huawei]);
      keychain.grant!.complete();
      await tester.pumpAndSettle();
      expect(first, findsNothing);
      expect(second, findsOneWidget);
      expect(keychain.writes, isEmpty);
      expect(keychain.prompts, [huawei]);
      expect(review.queries, [
        (ReviewStore.huawei, 'com.example.app', StoreVersionKind.online, null),
      ]);

      await tester.tap(find.text('设置').first);
      await tester.pumpAndSettle();
      final picker = find.widgetWithText(
        DropdownButtonFormField<String>,
        '凭证配置',
      );
      await tester.ensureVisible(picker);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      await tester.tap(find.text('demo').last);
      await tester.pumpAndSettle();
      expect(first, findsNothing);
      expect(second, findsOneWidget);
      expect(find.text('已配置'), findsOneWidget);
      expect(keychain.reads.where((key) => key == mergedKey), hasLength(1));
      expect(keychain.prompts, [huawei]);
      await tester.ensureVisible(second);
      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(keychain.prompts, [huawei, honor]);
      expect(keychain.writes, [mergedKey]);
      expect(keychain.interactiveWrites, isEmpty);
      expect(keychain.removals, isEmpty);
      expect(find.text('已配置'), findsNWidgets(2));
      expect(review.queries, hasLength(1));
      await tester.tap(find.text('发布提审').first);
      await tester.pumpAndSettle();
      expect(find.text('待授权'), findsNothing);
      expect(keychain.prompts, [huawei, honor]);
      expect(review.queries.last.$1, ReviewStore.honor);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancelled Keychain access stays on the selected project until manual retry',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      const project = '/tmp/demo';
      final credentials = _ReviewCredentials()..deniedScope = project;
      credentials.scopes[project] = {
        ReviewStore.huawei: ['id', 'secret'],
      };
      credentials.scopes[defaultStoreCredentialScope] = {
        ReviewStore.honor: ['other-id', 'other-secret'],
      };
      final review = _ReviewRecords();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            storeReviewCredentialsProvider.overrideWithValue(credentials),
            storeReviewServiceProvider.overrideWithValue(review),
            distributionServiceProvider.overrideWithValue(
              _ReviewProjectArtifacts(),
            ),
            apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(credentials.reads, isEmpty);
      await tester.tap(find.text('发布提审'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 60));
      final retry = find.text('凭证读取失败，重试');
      expect(retry, findsOneWidget);
      expect(find.text('app-huawei-release.apk'), findsOneWidget);
      expect(credentials.reads, [project]);
      expect(review.queries, isEmpty);

      await tester.tap(find.text('概览').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('发布提审'));
      await tester.pumpAndSettle();
      expect(credentials.reads, [project]);
      expect(retry, findsOneWidget);

      credentials.deniedScope = null;
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(retry, findsNothing);
      expect(credentials.reads, [project, project]);
      expect(review.queries, [
        (ReviewStore.huawei, 'com.example.app', StoreVersionKind.online, null),
      ]);
      final refresh = find.byTooltip('刷新全部平台状态');
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(review.queries, hasLength(3));
      expect(credentials.reads, [project, project]);
      expect(tester.takeException(), isNull);
    },
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'vivo and Xiaomi keep staged APKs when submission materials change',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final root = Directory.systemTemp.createTempSync('review-materials-');
      addTearDown(() => root.deleteSync(recursive: true));
      const names = ['app-vivo-release.apk', 'app-xiaomi-release.apk'];
      for (final name in names) {
        File('${root.path}/$name').writeAsStringSync('mock apk');
      }
      final credentials = _ReviewCredentials();
      final profile = credentials.scopes['/tmp/demo'] = {
        ReviewStore.vivo: ['id', 'secret'],
        ReviewStore.xiaomi: [
          'user@example.invalid',
          'secret',
          'pem',
          'https://example.invalid',
          '',
        ],
      };
      final review = _BatchReviewRecords();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            storeReviewCredentialsProvider.overrideWithValue(credentials),
            storeReviewServiceProvider.overrideWithValue(review),
            distributionServiceProvider.overrideWithValue(
              _BatchReviewArtifacts(root, names: names),
            ),
            apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
          ],
          child: const FvmManagerApp(),
        ),
      );
      Future<void> click(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Future<void> fill(String label, String value) async {
        final field = find.widgetWithText(TextFormField, label);
        await tester.ensureVisible(field);
        await tester.enterText(field, value);
        await tester.pumpAndSettle();
      }

      await click(find.text('发布提审'));
      await click(find.widgetWithText(OutlinedButton, '批量上传'));
      await tester.tap(find.widgetWithText(FilledButton, '确认上传'));
      for (var i = 0; i < 100 && review.uploaded.length < 2; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(review.uploaded, [ReviewStore.vivo, ReviewStore.xiaomi]);
      final edit = find.byTooltip('修改凭证');
      final save = find.widgetWithText(FilledButton, '保存');
      await click(edit.first);
      await click(find.text('跟随官网'));
      await click(find.text('手机和平板').last);
      await fill('版权材料（可选）', '/example/proof.pdf');
      await fill('在架查询账号（account）', 'online-account');
      await fill('在架查询密钥（secret）', 'online-secret');
      await click(save);
      expect(profile[ReviewStore.vivo], [
        'id',
        'secret',
        '2',
        '/example/proof.pdf',
        '',
        'online-account',
        'online-secret',
      ]);
      await click(edit.first);
      expect(find.text('手机和平板'), findsOneWidget);
      expect(find.text('/example/proof.pdf'), findsOneWidget);
      await click(find.widgetWithText(TextButton, '取消'));
      await click(edit.last);
      await fill('测试账号 JSON（可选）', '{"zh_CN":"old"}');
      await click(save);
      expect(find.textContaining('不能使用旧版字符串'), findsOneWidget);
      await fill('测试账号 JSON（可选）', '{"zh_CN":{"auditNotes":"示例"}}');
      await fill('应用图标（可选）', '/example/icon.png');
      await click(save);
      expect(profile[ReviewStore.xiaomi]!.last, '/example/icon.png');
      expect(find.text('已上传 · 待提审关联'), findsOneWidget);
      expect(find.text('已就绪'), findsOneWidget);
      await fill('更新描述', '更新');
      await click(find.widgetWithText(FilledButton, '批量提审'));
      expect(review.submitted, isEmpty);
      final confirmation = tester
          .widget<SelectableText>(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(SelectableText),
            ),
          )
          .data;
      expect(confirmation, contains('/example/proof.pdf'));
      expect(confirmation, contains('/example/icon.png'));
      expect(confirmation, contains('5 至 200 字'));
      expect(confirmation, isNot(contains('secret')));
      await click(find.widgetWithText(FilledButton, '确认提审'));
      expect(review.uploaded, hasLength(2));
      expect(review.submitted, [
        (ReviewStore.vivo, '更新'),
        (ReviewStore.xiaomi, '更新'),
      ]);
      expect(review.submissionSettings, profile);
    },
  );

  testWidgets(
    'Honor keeps the upload and clears a draft warning after website review',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final root = Directory.systemTemp.createTempSync('review-honor-');
      addTearDown(() => root.deleteSync(recursive: true));
      const name = 'app-honor-release.apk';
      File('${root.path}/$name').writeAsStringSync('mock apk');
      final credentials = _ReviewCredentials();
      credentials.scopes['/tmp/demo'] = {
        ReviewStore.honor: ['honor-id', 'secret'],
      };
      const warning = '荣耀暂未确认 APK 21，请稍后重试提交审核。';
      final review = _BatchReviewRecords()
        ..submissionError = HonorDraftUnconfirmed(
          StoreVersionStatus.review(StoreReviewState.draft, code: 21),
          warning,
        );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            storeReviewCredentialsProvider.overrideWithValue(credentials),
            storeReviewServiceProvider.overrideWithValue(review),
            distributionServiceProvider.overrideWithValue(
              _BatchReviewArtifacts(root, names: [name]),
            ),
            apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
          ],
          child: const FvmManagerApp(),
        ),
      );
      Future<void> click(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await click(find.text('发布提审'));
      await click(find.widgetWithText(OutlinedButton, '批量上传'));
      await tester.tap(find.widgetWithText(FilledButton, '确认上传'));
      for (var i = 0; i < 100 && review.uploaded.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(review.uploaded, [ReviewStore.honor]);
      final notes = find.widgetWithText(TextFormField, '更新描述');
      await tester.ensureVisible(notes);
      await tester.enterText(notes, '修复启动时的显示问题');
      await click(find.widgetWithText(FilledButton, '批量提审'));
      await click(find.widgetWithText(FilledButton, '确认提审'));
      expect(find.text('APK 已上传 · 未提审'), findsOneWidget);
      expect(find.text('草稿'), findsOneWidget);
      expect(find.text('操作失败'), findsNothing);
      expect(find.text(warning), findsOneWidget);
      expect(find.text('重新上传 APK'), findsOneWidget);

      final refresh = find.byTooltip('刷新全部平台状态');
      await click(refresh);
      expect(find.text(warning), findsOneWidget); // Other version under review.
      review.reviewResult = StoreVersionStatus.review(
        StoreReviewState.reviewing,
        code: 21,
        name: '2.1.0',
      );
      await click(refresh);
      expect(find.text('该版本审核中'), findsOneWidget);
      expect(find.text(warning), findsNothing);
      expect(find.text('APK 已上传 · 未提审'), findsNothing);

      review.submissionError = HonorDraftUnconfirmed(
        StoreVersionStatus.review(StoreReviewState.approved, code: 21),
        '荣耀版本 21 已审核通过，无需重复提审。',
      );
      await click(find.widgetWithText(FilledButton, '批量提审'));
      await click(find.widgetWithText(FilledButton, '确认提审'));
      expect(find.text('该版本审核通过'), findsOneWidget);
      expect(find.text('APK 已上传 · 未提审'), findsNothing);
      expect(find.text('操作失败'), findsNothing);
      expect(review.uploaded, [ReviewStore.honor]);
      expect(review.submitted, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'release toolbar refreshes both statuses and confirms batches before sending',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final root = Directory.systemTemp.createTempSync('review-batch-');
      addTearDown(() => root.deleteSync(recursive: true));
      for (final name in ['app-huawei-release.apk', 'app-honor-release.apk']) {
        File('${root.path}/$name').writeAsStringSync('mock apk');
      }
      final credentials = _ReviewCredentials();
      credentials.scopes['/tmp/demo'] = {
        ReviewStore.huawei: ['huawei-id', 'secret'],
        ReviewStore.honor: ['honor-id', 'secret'],
      };
      final review = _BatchReviewRecords();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            storeReviewCredentialsProvider.overrideWithValue(credentials),
            storeReviewServiceProvider.overrideWithValue(review),
            distributionServiceProvider.overrideWithValue(
              _BatchReviewArtifacts(root),
            ),
            apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('发布提审'));
      await tester.pumpAndSettle();
      review.queries.clear();
      final refresh = find.byTooltip('刷新全部平台状态');
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(
        review.queries.map((call) => (call.$1, call.$3)),
        unorderedEquals([
          for (final store in [ReviewStore.huawei, ReviewStore.honor])
            for (final kind in StoreVersionKind.values) (store, kind),
        ]),
      );

      final upload = find.widgetWithText(OutlinedButton, '批量上传');
      expect(tester.widget<OutlinedButton>(upload).onPressed, isNotNull);
      review.reviewState = StoreReviewState.rejected;
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(upload).onPressed, isNotNull);
      await tester.tap(upload);
      await tester.pumpAndSettle();
      expect(find.text('确认批量上传'), findsOneWidget);
      expect(review.uploaded, isEmpty);
      final gate = review.uploadGate = Completer<void>();
      review.queries.clear();
      await tester.tap(find.widgetWithText(FilledButton, '确认上传'));
      for (var i = 0; i < 100 && review.uploaded.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(review.uploaded, [ReviewStore.huawei]);
      for (final tooltip in ['刷新线上版本', '刷新审核版本', '刷新全部平台状态']) {
        final button = find.byTooltip(tooltip).first;
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.widget<OutlinedButton>(upload).onPressed, isNotNull);
        expect(find.text('正在上传并关联 APK…'), findsOneWidget);
      }
      expect(review.queries, hasLength(6));
      expect(review.uploaded, [ReviewStore.huawei]);
      gate.complete();
      for (
        var attempt = 0;
        attempt < 100 && review.uploaded.length < 2;
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      expect(review.uploaded, hasLength(2));
      await tester.pumpAndSettle();
      expect(review.uploaded, [ReviewStore.huawei, ReviewStore.honor]);
      expect(review.submitted, isEmpty);

      final repeat = find.widgetWithText(OutlinedButton, '重新上传 APK').first;
      await tester.ensureVisible(repeat);
      await tester.tap(repeat);
      for (var i = 0; i < 100 && find.text('仍然上传').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('仍然上传'), findsOneWidget);
      await tester.tap(find.text('跳过'));
      await tester.pumpAndSettle();
      expect(review.uploaded, hasLength(2));

      final notes = find.widgetWithText(TextFormField, '更新描述');
      await tester.ensureVisible(notes);
      await tester.enterText(notes, '修复启动时的显示问题');
      final singleSubmit = find.widgetWithText(FilledButton, '提交审核').first;
      await tester.ensureVisible(singleSubmit);
      await tester.tap(singleSubmit);
      await tester.pumpAndSettle();
      expect(find.text('确认向华为 AppGallery提交审核'), findsOneWidget);
      expect(review.submitted, isEmpty);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      final submit = find.widgetWithText(FilledButton, '批量提审');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text('确认批量提交审核'), findsOneWidget);
      expect(review.submitted, isEmpty);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(review.submitted, isEmpty);

      await tester.tap(submit);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认提审'));
      await tester.pumpAndSettle();
      expect(review.submitted, [
        (ReviewStore.huawei, '修复启动时的显示问题'),
        (ReviewStore.honor, '修复启动时的显示问题'),
      ]);
      expect(tester.widget<OutlinedButton>(upload).onPressed, isNotNull);
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      review.reviewState = StoreReviewState.unknown;
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(upload).onPressed, isNotNull);
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, '重新上传 APK').first,
            )
            .onPressed,
        isNotNull,
      );

      final retry = find.widgetWithText(OutlinedButton, '重新上传 APK').first;
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      for (var i = 0; i < 100 && find.text('仍然上传').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('仍然上传'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '仍然上传'));
      for (var i = 0; i < 100 && review.uploaded.length < 3; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(singleSubmit).onPressed, isNotNull);
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      expect(review.submitted, hasLength(2));
      await tester.ensureVisible(singleSubmit);
      await tester.tap(singleSubmit);
      await tester.pumpAndSettle();
      expect(find.text('确认向华为 AppGallery提交审核'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确认提审'));
      await tester.pumpAndSettle();
      expect(review.submitted, hasLength(3));
      review.showHistory = true;
      final history = find.byTooltip('选择已上传 APK').first;
      await tester.ensureVisible(history);
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(find.text('existing.apk'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '选择'));
      await tester.pumpAndSettle();
      expect(find.text('existing.apk'), findsOneWidget);
      await tester.ensureVisible(singleSubmit);
      await tester.tap(singleSubmit);
      await tester.pumpAndSettle();
      expect(find.textContaining('existing.apk'), findsWidgets);
      await tester.tap(find.widgetWithText(FilledButton, '确认提审'));
      await tester.pumpAndSettle();
      expect(review.uploaded, hasLength(3));
      expect(review.submitted, hasLength(4));
    },
  );

  testWidgets(
    'store website right-click copies the URL and offers browser selection',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? copied;
      final opener = _ReviewWebsiteOpener();
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            externalOpenerProvider.overrideWithValue(opener),
            storeReviewCredentialsProvider.overrideWithValue(
              _ReviewCredentials(),
            ),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('发布提审'));
      await tester.pumpAndSettle();
      final website = find.byTooltip('官网').first;
      await tester.ensureVisible(website);
      await tester.tap(
        website,
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('用其他浏览器打开'), findsOneWidget);
      await tester.tap(find.text('复制链接'));
      await tester.pumpAndSettle();
      expect(copied, ReviewStore.huawei.website);
      expect(find.text('已复制官网链接'), findsOneWidget);
      expect(opener.launches, isEmpty);

      await tester.tap(
        website,
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('用其他浏览器打开'));
      await tester.pumpAndSettle();
      expect(find.text('选择浏览器程序…'), findsOneWidget);
      await tester.tap(find.text('Firefox'));
      await tester.pumpAndSettle();
      await tester.tap(website);
      await tester.pumpAndSettle();
      expect(opener.launches, [
        (ReviewStore.huawei.website, '/fake/Firefox.app'),
        (ReviewStore.huawei.website, null),
      ]);
    },
  );

  testWidgets('each store credential form opens its own acquisition guide', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final credentials = _ReviewCredentials();
    final opener = _ReviewWebsiteOpener();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          storeReviewCredentialsProvider.overrideWithValue(credentials),
          externalOpenerProvider.overrideWithValue(opener),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('发布提审'));
    await tester.pumpAndSettle();

    final instructions = {
      ReviewStore.huawei: '用户与访问 → API 密钥 → Connect API',
      ReviewStore.honor: '开放能力 → 凭证',
      ReviewStore.oppo: '管理中心 → 产品 → 我的 API',
      ReviewStore.vivo: '管理中心 → 账号管理 → API 管理',
      ReviewStore.xiaomi: '管理中心 → 自动发布接口',
      ReviewStore.tencent: '账号管理 → API 发布接口',
    };
    for (final (index, store) in ReviewStore.values.indexed) {
      final configure = find.byTooltip('配置凭证').at(index);
      await tester.ensureVisible(configure);
      await tester.tap(configure);
      await tester.pumpAndSettle();
      expect(find.text('${store.label} API 凭证'), findsOneWidget);

      if (store == ReviewStore.oppo) {
        expect(find.byTooltip('选择电子版权证书 PDF'), findsNothing);
        expect(find.byTooltip('选择软件版权证明图片'), findsOneWidget);
        expect(store.fields.last, contains('软件版权证明图片'));
      } else if (store == ReviewStore.vivo) {
        expect(find.byTooltip('选择vivo 版权材料'), findsOneWidget);
        expect(find.text('跟随官网'), findsOneWidget);
      } else if (store == ReviewStore.xiaomi) {
        expect(find.byTooltip('选择小米应用图标'), findsOneWidget);
      }
      final field = find.widgetWithText(TextFormField, store.fields.first);
      await tester.enterText(field, 'draft-value');
      await tester.tap(find.widgetWithText(TextButton, '如何获取凭证'));
      await tester.pumpAndSettle();
      expect(find.text('${store.label} · 凭证获取方法'), findsOneWidget);
      expect(find.textContaining(instructions[store]!), findsOneWidget);
      if (store == ReviewStore.xiaomi || store == ReviewStore.vivo) {
        await tester.tap(find.widgetWithText(TextButton, '查看官方指引'));
        await tester.pumpAndSettle();
        expect(
          opener.launches.last.$1,
          contains(
            store == ReviewStore.xiaomi ? 'pId=1134' : 'documentCenter/doc/326',
          ),
        );
      }

      await tester.tap(find.widgetWithText(FilledButton, '返回填写'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextFormField>(field).controller!.text,
        'draft-value',
      );
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
    }
    expect(credentials.scopes, isEmpty);
  });

  testWidgets(
    'store review keeps manual APK selection and shares project credentials with settings',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final credentials = _ReviewCredentials();
      credentials.scopes['/tmp/demo'] = {
        ReviewStore.honor: ['honor-id', 'honor-secret'],
      };
      final review = _ReviewRecords();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_TestController.new),
            storeReviewCredentialsProvider.overrideWithValue(credentials),
            storeReviewServiceProvider.overrideWithValue(review),
            localProjectServiceProvider.overrideWithValue(_ReviewProjectInfo()),
            packageInfoProvider.overrideWith(
              (ref) async => PackageInfo(
                appName: 'Flutter Manager',
                packageName: 'example.manager',
                version: '1.0.0',
                buildNumber: '1',
              ),
            ),
            distributionServiceProvider.overrideWithValue(
              _ReviewProjectArtifacts(),
            ),
            apkSigningServiceProvider.overrideWithValue(_ReviewProjectApk()),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('发布提审'));
      await tester.pumpAndSettle();
      expect(review.queries, [
        (
          ReviewStore.honor,
          'com.example.gradle',
          StoreVersionKind.online,
          null,
        ),
      ]);
      expect(find.text('1.0.3 · versionCode 103'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);

      final toManual = find.widgetWithText(TextButton, '切换为手动选包');
      await tester.ensureVisible(toManual);
      await tester.tap(toManual);
      await tester.pumpAndSettle();
      expect(review.queries, hasLength(1));
      final pick = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, '选择通用 APK'),
      );
      expect(pick.onPressed, isNotNull);
      expect(find.byTooltip('官网'), findsNWidgets(6));
      expect(find.text('更新描述'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '上传 APK'), findsNWidgets(5));
      expect(find.widgetWithText(FilledButton, '提交审核'), findsNWidgets(5));
      expect(find.widgetWithText(FilledButton, '上传并提审'), findsOneWidget);

      final project = find.widgetWithText(
        DropdownButtonFormField<String>,
        '项目（可选）',
      );
      await tester.ensureVisible(project);
      await tester.tap(project);
      await tester.pumpAndSettle();
      await tester.tap(find.text('demo').last);
      await tester.pumpAndSettle();
      expect(find.text('app-huawei-release.apk'), findsOneWidget);
      expect(find.textContaining('com.example.app'), findsOneWidget);
      expect(find.text('选择通用 APK'), findsNothing);

      final configure = find.byTooltip('配置凭证').first;
      await tester.ensureVisible(configure);
      await tester.tap(configure);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Client ID'),
        'project-id',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Client Secret'),
        'project-secret',
      );
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(credentials.scopes['/tmp/demo']?[ReviewStore.huawei], [
        'project-id',
        'project-secret',
      ]);
      expect(credentials.scopes[defaultStoreCredentialScope], isNull);

      final online = find.byTooltip('刷新线上版本');
      final query = find.byTooltip('刷新审核版本');
      expect(online, findsNWidgets(6));
      expect(query, findsNWidgets(6));
      expect(
        review.queries,
        contains((
          ReviewStore.huawei,
          'com.example.app',
          StoreVersionKind.online,
          null,
        )),
      );
      expect(find.text('1.0.3 · versionCode 103'), findsNWidgets(2));
      expect(find.text('1.0.4 · versionCode 104'), findsNothing);

      review.queries.clear();
      await tester.ensureVisible(online.first);
      await tester.tap(online.first);
      await tester.pumpAndSettle();
      await tester.ensureVisible(query.at(0));
      await tester.tap(query.at(0));
      await tester.pumpAndSettle();
      await tester.ensureVisible(query.at(1));
      await tester.tap(query.at(1));
      await tester.pumpAndSettle();
      expect(review.queries, [
        (ReviewStore.huawei, 'com.example.app', StoreVersionKind.online, 21),
        (ReviewStore.huawei, 'com.example.app', StoreVersionKind.review, 21),
        (
          ReviewStore.honor,
          'com.example.gradle',
          StoreVersionKind.review,
          null,
        ),
      ]);
      expect(find.text('1.0.4 · versionCode 104'), findsNWidgets(2));
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.text('设置').first);
      await tester.pumpAndSettle();
      final settingsProfile = find.widgetWithText(
        DropdownButtonFormField<String>,
        '凭证配置',
      );
      await tester.ensureVisible(settingsProfile);
      await tester.tap(settingsProfile);
      await tester.pumpAndSettle();
      await tester.tap(find.text('demo').last);
      await tester.pumpAndSettle();
      expect(find.text('已配置'), findsNWidgets(2));

      review.queries.clear();
      await tester.tap(find.text('发布提审').first);
      await tester.pumpAndSettle();
      expect(
        review.queries,
        unorderedEquals([
          (
            ReviewStore.huawei,
            'com.example.app',
            StoreVersionKind.online,
            null,
          ),
          (
            ReviewStore.honor,
            'com.example.gradle',
            StoreVersionKind.online,
            null,
          ),
        ]),
      );
      expect(find.text('app-huawei-release.apk'), findsOneWidget);
      final manual = find.widgetWithText(TextButton, '切换为手动选包');
      await tester.ensureVisible(manual);
      await tester.tap(manual);
      await tester.pumpAndSettle();
      expect(find.text('选择通用 APK'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'MCP quick setup copies working paths and the command guide',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final temp = Directory.systemTemp.createTempSync('mcp_setup_widget_');
      addTearDown(() => temp.deleteSync(recursive: true));
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_McpSetupController.new),
            pubEnvironmentServiceProvider.overrideWithValue(
              _McpSetupEnvironment(),
            ),
            mcpAiSetupServiceProvider.overrideWithValue(
              _TempMcpSetupService(temp.path),
            ),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.ensureVisible(find.text('MCP 服务'));
      await tester.tap(find.text('MCP 服务'));
      await tester.pumpAndSettle();
      expect(find.text('test-only-token'), findsNothing);
      expect(find.text('配置内容'), findsNothing);
      final update = find.byKey(const ValueKey('copy-mcp-update'));
      await tester.ensureVisible(update);
      await tester.tap(update);
      await tester.pumpAndSettle();
      expect(copied, contains('scripts/update_flutter_manager.mjs --check'));
      expect(copied, contains('--apply --commit'));
      expect(copied, contains('flutter_manager_get_capabilities'));
      expect(copied, contains('flutter_manager_list_projects'));
      expect(copied, isNot(contains('test-only-token')));
      expect(copied, isNot(contains('FLUTTER_MANAGER_TOKEN')));
      expect(temp.listSync(), isEmpty);
      // Whisper must prepare an authenticated Manager connection on its own.
      await tester.ensureVisible(find.text('Flutter AI Whisper'));
      await tester.tap(find.text('Flutter AI Whisper'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('copy-whisper-ai-setup')),
      );
      await tester.tap(find.byKey(const ValueKey('copy-whisper-ai-setup')));
      await tester.pumpAndSettle();
      expect(copied, contains('test-only-token'));
      expect(copied, contains('18999'));
      expect(copied, contains('目标项目路径（JSON 字符串）："/tmp/demo"'));
      expect(find.text('test-only-token'), findsNothing);
      final whisperConfig =
          jsonDecode(
                RegExp(
                  r'```json\s*([\s\S]*?)```',
                ).firstMatch(copied!)!.group(1)!,
              )
              as Map<String, dynamic>;
      expect(
        File(
          whisperConfig['mcpServers']['flutter_manager']['args'][0] as String,
        ).existsSync(),
        isTrue,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('copy-mcp-ai-setup')),
      );
      await tester.tap(find.byKey(const ValueKey('copy-mcp-ai-setup')));
      await tester.pumpAndSettle();
      expect(copied, contains('http://127.0.0.1:18999'));
      expect(copied, contains('test-only-token'));
      expect(copied, contains('App 内置版本'));
      expect(find.byKey(const ValueKey('mcp-update-source')), findsOneWidget);
      final configJson = RegExp(
        r'```json\s*([\s\S]*?)```',
      ).firstMatch(copied!)!.group(1)!;
      final config = jsonDecode(configJson) as Map<String, dynamic>;
      final serverPath =
          (config['mcpServers']['flutter_manager']['args'] as List).single
              as String;
      expect(File(serverPath).existsSync(), isTrue);
      expect(
        File(
          '${temp.path}/flutter-manager-mcp/references/command-guide.md',
        ).existsSync(),
        isTrue,
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(FvmManagerApp)),
      );
      expect(container.read(fvmControllerProvider).mcpServerEnabled, isTrue);
      expect(find.text('命令指南 已就绪'), findsOneWidget);
      await tester.ensureVisible(find.text('手动配置'));
      await tester.tap(find.text('手动配置'));
      await tester.pumpAndSettle();
      expect(find.text('配置内容'), findsOneWidget);
      await tester.ensureVisible(find.text('Flutter AI Whisper'));
      final whisperCopy = find.byKey(const ValueKey('copy-whisper-ai-setup'));
      await tester.ensureVisible(whisperCopy);
      await tester.tap(whisperCopy);
      await tester.pumpAndSettle();
      expect(copied, contains('dart pub global activate flutter_ai_whisper'));
      expect(copied, contains('discover_running_apps'));
      expect(copied, contains('只做只读验证'));
      expect(copied, contains('test-only-token'));
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    'collapsed project logos switch projects without a popup',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(_LogoListController.new),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('项目管理'));
      await tester.pump();
      final expanded = find.byKey(const ValueKey('expanded-project-list'));
      expect(expanded, findsOneWidget);
      expect(
        find.descendant(of: expanded, matching: find.text('项目 A')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: expanded, matching: find.text('项目 B')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('收起项目列表'));
      await tester.pump();
      final rail = find.byKey(const ValueKey('collapsed-project-list'));
      expect(
        find.descendant(
          of: rail,
          matching: find.byType(PopupMenuButton<String>),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('project-logo-/tmp/project-a')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('project-logo-/tmp/project-b')),
      );
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(FvmManagerApp)),
      );
      expect(
        container.read(fvmControllerProvider).selectedManagedProjectPath,
        '/tmp/project-b',
      );
      final selected = find.descendant(
        of: rail,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == '项目 B' &&
              widget.properties.selected == true,
        ),
      );
      expect(selected, findsOneWidget);
      await tester.tap(find.byTooltip('展开项目列表'));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('expanded-project-list')),
        findsOneWidget,
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('APK install page lists only online devices for selection', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          apkInstallServiceProvider.overrideWithValue(_TestApkInstallService()),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('APK 安装'));
    await tester.pumpAndSettle();

    expect(find.text('选择 APK 文件'), findsOneWidget);
    expect(find.textContaining('offline-1 (offline)'), findsOneWidget);
    expect(find.text('安装到所选设备'), findsOneWidget);
    final installButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '安装到所选设备'),
    );
    expect(installButton.onPressed, isNull);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    expect(find.text('Pixel 8 (online-1)'), findsWidgets);
    expect(find.text('offline-1'), findsNothing);
  });

  group('artifact center', () {
    final copy = DistributionArtifact(
      path: '/tmp/demo/build/app/outputs/flutter-apk/app-release.apk',
      name: 'app-release.apk',
      type: DistributionArtifactType.apk,
      size: 1024,
      modified: DateTime(2026),
    );
    final apk = DistributionArtifact(
      path: '/tmp/demo/build/outputs/release/apk/demo.apk',
      name: 'demo.apk',
      type: DistributionArtifactType.apk,
      size: 1024,
      modified: DateTime(2026, 2),
      copies: [copy],
    );
    final dmg = DistributionArtifact(
      path: '/tmp/demo/build/mac.dmg',
      name: 'mac.dmg',
      type: DistributionArtifactType.dmg,
      size: 4096,
      modified: DateTime(2026),
    );
    late _CenterArtifacts artifacts;
    late _CenterProjects projects;
    late _CenterHistory history;
    late _CenterWatcher watcher;
    setUp(() {
      artifacts = _CenterArtifacts([apk, dmg]);
      projects = _CenterProjects(artifacts);
      history = _CenterHistory();
      watcher = _CenterWatcher();
    });

    Future<void> openCenter(
      WidgetTester tester, {
      double width = 1400,
      FvmController? controller,
      Dio? dio,
      FirService? fir,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            fvmControllerProvider.overrideWith(
              () => controller ?? _TestController(),
            ),
            if (dio != null) dioProvider.overrideWithValue(dio),
            if (fir != null) firServiceProvider.overrideWithValue(fir),
            projectRepositoryProvider.overrideWithValue(
              _MemoryProjectRepository(),
            ),
            distributionServiceProvider.overrideWithValue(artifacts),
            localProjectServiceProvider.overrideWithValue(projects),
            buildHistoryRepositoryProvider.overrideWithValue(history),
            buildDirectoryWatcherProvider.overrideWithValue(watcher),
          ],
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('产物中心'));
      await tester.pumpAndSettle();
    }

    testWidgets(
      'confirms cancellation independently while fetching upload credentials',
      (tester) async {
        final root = Directory.systemTemp.createTempSync('artifact_upload_');
        addTearDown(() => root.deleteSync(recursive: true));
        final file = File('${root.path}/app.apk')..writeAsStringSync('test');
        artifacts.items = [
          DistributionArtifact(
            path: file.path,
            name: 'app.apk',
            type: DistributionArtifactType.apk,
            size: 4,
            modified: DateTime(2026),
          ),
        ];
        final requests = <CancelToken>[];
        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                final token = options.cancelToken!;
                requests.add(token);
                token.whenCancel.then((error) => handler.reject(error));
              },
            ),
          );
        addTearDown(dio.close);
        final controller = _TestController();
        await openCenter(tester, controller: controller, dio: dio);
        controller.updatePgyerConfig(const PgyerConfig(apiKey: 'test-pgyer'));
        controller.updateFirConfig(
          const FirConfig(apiToken: 'test-token', bundleId: 'test.app'),
        );

        Future<void> tap(Finder target) async {
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        await tap(find.widgetWithText(Tab, '分发上传'));
        await tap(find.text('上传到蒲公英'));
        await tap(find.text('上传到 fir.im'));
        expect(requests, hasLength(2));
        expect(find.text('取消上传'), findsNWidgets(2));
        final clear = find.byKey(const ValueKey('distribution-clear-build'));
        expect(tester.widget<TextButton>(clear).onPressed, isNull);
        final cancelPgyer = find.byKey(const ValueKey('cancel-upload-蒲公英'));
        await tap(cancelPgyer);
        expect(find.text('取消上传到「蒲公英」？'), findsOneWidget);
        expect(find.text(file.path), findsOneWidget);
        await tap(find.text('继续上传'));
        expect(requests.first.isCancelled, isFalse);
        await tap(cancelPgyer);
        await tap(find.text('确认取消'));
        expect(requests.first.isCancelled, isTrue);
        expect(requests.last.isCancelled, isFalse);
        expect(find.text('上传到蒲公英'), findsOneWidget);
        expect(find.text('已取消蒲公英上传'), findsOneWidget);
        expect(tester.widget<TextButton>(clear).onPressed, isNull);
        await tap(find.byKey(const ValueKey('cancel-upload-fir.im')));
        await tap(find.text('确认取消'));
        expect(requests.last.isCancelled, isTrue);
        expect(find.text('上传到 fir.im'), findsOneWidget);
        expect(find.text('已取消 fir.im 上传'), findsOneWidget);
        expect(tester.widget<TextButton>(clear).onPressed, isNotNull);
        expect(file.existsSync(), isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'stops waiting, ignores late results and dismisses a stale prompt',
      (tester) async {
        final fir = _DeferredFir();
        final controller = _TestController();
        await openCenter(tester, controller: controller, fir: fir);
        controller.updateFirConfig(
          const FirConfig(apiToken: 'test-token', bundleId: 'test.app'),
        );
        FirUploadResult result(String code) => FirUploadResult(
          appId: 'test.app',
          shortUrl: code,
          downloadUrl: 'https://fir.xcxwo.com/$code',
          appName: 'demo',
          version: '1.0.0',
          build: '1',
        );
        Future<void> tap(String text) async {
          await tester.ensureVisible(find.text(text));
          await tester.tap(find.text(text));
          await tester.pumpAndSettle();
        }

        final uploadTab = find.widgetWithText(Tab, '分发上传');
        await tester.ensureVisible(uploadTab);
        await tester.tap(uploadTab);
        await tester.pumpAndSettle();
        await tap('上传到 fir.im');
        final oldRequest = controller.firUpload!;
        final oldReport = fir.report;
        final oldResponse = fir.response;
        fir.report(1, '等待服务器响应');
        await tester.pumpAndSettle();
        final clear = find.byKey(const ValueKey('distribution-clear-build'));
        expect(tester.widget<TextButton>(clear).onPressed, isNull);
        await tap('停止等待');
        expect(find.textContaining('无法撤回'), findsOneWidget);
        await tap('继续等待');
        expect(fir.token.isCancelled, isFalse);
        await tap('停止等待');
        await tap('确认停止');
        expect(fir.token.isCancelled, isTrue);
        expect(find.textContaining('已停止等待 fir.im'), findsOneWidget);

        await tap('上传到 fir.im');
        final retry = controller.firUpload!;
        fir.report(0.5, '上传中 50%');
        controller.cancelFirUpload(oldRequest);
        oldReport(1, '上传完成');
        oldResponse.complete(result('stale'));
        await tester.pumpAndSettle();
        expect(controller.firUpload, same(retry));
        expect(fir.token.isCancelled, isFalse);
        expect(find.text('上传中 50%'), findsOneWidget);
        expect(controller.selectedManagedProject!.fir.shortCode, isEmpty);
        await tap('取消上传');
        expect(find.text('确认取消'), findsOneWidget);
        fir.response.complete(result('new'));
        await tester.pumpAndSettle();
        expect(find.text('确认取消'), findsNothing);
        expect(fir.token.isCancelled, isFalse);
        expect(controller.firUpload, isNull);
        expect(controller.selectedManagedProject!.fir.shortCode, 'new');
        expect(tester.widget<TextButton>(clear).onPressed, isNotNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('lists all copies, respects cancel and selects the next row', (
      tester,
    ) async {
      await openCenter(tester);
      final remove = find.byKey(ValueKey('artifact-delete-${apk.path}'));
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.textContaining('共 2 个文件'), findsOneWidget);
      expect(find.textContaining(copy.path), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining(apk.path),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(artifacts.deleted, isEmpty);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(artifacts.deleted, [apk.path, copy.path]);
      expect(projects.cleared, isEmpty);
      expect(history.loads, 2);
      expect(find.text(apk.name), findsNothing);
      expect(find.text(dmg.path), findsOneWidget);
      expect(find.text('显示 1 / 1 个产物'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a project switch invalidates an open cleanup confirmation', (
      tester,
    ) async {
      final controller = _LogoListController();
      await openCenter(tester, controller: controller);
      await tester.tap(find.text('清理产物'));
      await tester.pumpAndSettle();
      expect(find.textContaining('「项目 A」'), findsOneWidget);
      await controller.selectManagedProject('/tmp/project-b');
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认清理'));
      await tester.pumpAndSettle();
      expect(projects.cleared, isEmpty);
      expect(find.textContaining('请重新确认删除范围'), findsOneWidget);
    });

    testWidgets(
      'clears the entire project despite an empty filter and watches the next build',
      (tester) async {
        await openCenter(tester, width: 1040);
        expect(find.byTooltip('删除产物'), findsNWidgets(2));
        await tester.enterText(find.byType(TextField), 'no-match');
        await tester.pumpAndSettle();
        expect(find.text('没有符合当前搜索或筛选条件的产物'), findsOneWidget);
        await tester.tap(find.text('清理产物'));
        await tester.pumpAndSettle();
        expect(find.textContaining('整个 build 目录'), findsOneWidget);
        expect(find.textContaining('所有构建产物和缓存'), findsOneWidget);
        expect(
          find.text('/tmp/demo${Platform.pathSeparator}build'),
          findsOneWidget,
        );
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(projects.cleared, isEmpty);
        await tester.tap(find.text('清理产物'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认清理'));
        await tester.pumpAndSettle();
        expect(projects.cleared, ['/tmp/demo']);
        expect(artifacts.deleted, isEmpty);
        expect(history.loads, 2);
        expect(find.text('尚未找到最终安装包'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const ValueKey('distribution-clear-build')),
              )
              .onPressed,
          isNotNull,
        );
        artifacts.items = [dmg];
        watcher.notify!();
        await tester.pumpAndSettle();
        expect(find.text('显示 1 / 1 个产物'), findsOneWidget);
        expect(find.byTooltip('删除产物'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'manually selected external packages are only removed from the list',
      (tester) async {
        artifacts.items = [];
        artifacts.local = DistributionArtifact(
          path: '/tmp/external.apk',
          name: 'external.apk',
          type: DistributionArtifactType.apk,
          size: 1024,
          modified: DateTime(2026),
        );
        await openCenter(tester);
        await tester.tap(find.text('添加本地产物'));
        await tester.pumpAndSettle();
        watcher.notify!();
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('从列表移除'));
        await tester.pumpAndSettle();
        expect(find.textContaining('不会删除本地文件'), findsOneWidget);
        await tester.tap(find.text('确认移除'));
        await tester.pumpAndSettle();
        expect(artifacts.deleted, isEmpty);
        expect(projects.cleared, isEmpty);
        expect(find.text('尚未找到最终安装包'), findsOneWidget);
      },
    );
  });

  testWidgets('artifact center packages macOS with the chosen architectures', (
    tester,
  ) async {
    if (!Platform.isMacOS) return;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final controller = _InstallerCenterController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(() => controller),
          distributionServiceProvider.overrideWithValue(_CenterArtifacts()),
          buildHistoryRepositoryProvider.overrideWithValue(_CenterHistory()),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('产物中心'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('distribution-generate-installer')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Windows 安装包 · Inno Setup'), findsNothing);
    await tester.tap(find.text('macOS DMG · 双架构'));
    await tester.pumpAndSettle();
    expect(controller.packaged, [
      MacosPackageArchitecture.appleSilicon,
      MacosPackageArchitecture.intel,
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('artifact center disables packaging for an unsupported project', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          distributionServiceProvider.overrideWithValue(_CenterArtifacts()),
          buildHistoryRepositoryProvider.overrideWithValue(_CenterHistory()),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('产物中心'));
    await tester.pumpAndSettle();
    final button = tester.widget<FilledButton>(
      find.byKey(const ValueKey('distribution-generate-installer')),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('main console Enter visits search results in order', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_SearchConsoleController.new),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('项目管理'));
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('搜索日志 (⌘F)'));
    await tester.tap(find.byTooltip('搜索日志 (⌘F)'));
    await tester.pump();
    final field = find.byKey(const ValueKey('command-console-search-field'));
    await tester.enterText(field, 'target');
    await tester.pump();
    expect(find.text('共 0 处 · 0/0'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    // Isolate messages need real event-loop time outside the fake test clock.
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      if (find.text('共 3 处 · 0/3').evaluate().isNotEmpty) break;
    }
    expect(find.text('共 3 处 · 0/3'), findsOneWidget);

    final output = tester.widget<SingleChildScrollView>(
      find.byKey(const ValueKey('command-console-output-scroll')),
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 1/3'), findsOneWidget);
    final firstOffset = output.controller!.offset;

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 2/3'), findsOneWidget);
    final secondOffset = output.controller!.offset;
    expect(secondOffset, greaterThan(firstOffset));

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 3/3'), findsOneWidget);
    expect(output.controller!.offset, greaterThan(secondOffset));

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 1/3'), findsOneWidget);
    expect(output.controller!.offset, closeTo(firstOffset, 1));
  });

  testWidgets('separate console Enter visits search results in order', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const windowChannel = MethodChannel('mixin.one/desktop_multi_window');
    const channels = MethodChannel('mixin.one/desktop_multi_window/channels');
    messenger.setMockMethodCallHandler(
      windowChannel,
      (call) async => {'windowId': 'search', 'windowArgument': ''},
    );
    messenger.setMockMethodCallHandler(channels, (call) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(windowChannel, null);
      messenger.setMockMethodCallHandler(channels, null);
    });

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        child: ConsoleWindowApp(
          windowId: 'search',
          projectTitle: 'search',
          projectPath: '/tmp/search',
          initialCommandLog: _searchLog,
          initialTasks: const [],
          initialShowQuickCommands: false,
          initialConsoleMode: 'run',
          initialBuildTarget: 'apk',
          initialActionChannelName: 'fvm_manager/console_commands',
        ),
      ),
    );
    await tester.tap(find.byTooltip('搜索输出'));
    await tester.pump();
    final field = find.byKey(const ValueKey('command-console-search-field'));
    await tester.enterText(field, 'target');
    await tester.pump();
    expect(find.text('共 0 处 · 0/0'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    // Isolate messages need real event-loop time outside the fake test clock.
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      if (find.text('共 3 处 · 0/3').evaluate().isNotEmpty) break;
    }
    expect(find.text('共 3 处 · 0/3'), findsOneWidget);

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 1/3'), findsOneWidget);
    final output = tester.widget<SingleChildScrollView>(
      find.byKey(const ValueKey('console-window-output-scroll')),
    );
    final firstOffset = output.controller!.offset;

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('共 3 处 · 2/3'), findsOneWidget);
    expect(output.controller!.offset, greaterThan(firstOffset));
  });

  test('rerun selects and clears the run tab', () async {
    final controller = _RerunConsoleController();
    final container = ProviderContainer(
      overrides: [fvmControllerProvider.overrideWith(() => controller)],
    );
    addTearDown(container.dispose);
    container.read(fvmControllerProvider);

    await controller.rerunManagedProject();

    final state = container.read(fvmControllerProvider);
    expect(controller.runStarted, isTrue);
    expect(state.selectedConsoleTabId, 'run::/tmp/demo');
    expect(state.commandLog, isEmpty);
  });

  test('hot restart clears the full run tab before new output', () async {
    final commandService = _FakeRunCommandService();
    final container = ProviderContainer(
      overrides: [
        fvmControllerProvider.overrideWith(_RunConsoleController.new),
        flutterCommandServiceProvider.overrideWithValue(commandService),
      ],
    );
    addTearDown(container.dispose);
    container.read(fvmControllerProvider);
    final controller = container.read(fvmControllerProvider.notifier);
    final running = controller.runManagedProject();
    commandService.emit!('旧输出');
    expect(container.read(fvmControllerProvider).commandLog, contains('旧输出'));
    controller.selectConsoleTab('build::/tmp/demo');

    await controller.hotRestartManagedProject();

    final state = container.read(fvmControllerProvider);
    expect(commandService.restarted, isTrue);
    expect(state.selectedConsoleTabId, 'run::/tmp/demo');
    expect(state.commandLog, isNot(contains('旧输出')));
    expect(state.commandLog, contains('项目热重启 已触发'));

    commandService.completion.complete(0);
    await running;
  });

  testWidgets('main console shows tabs from all projects and one log', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_AllConsoleTabsController.new),
        ],
        child: const FvmManagerApp(),
      ),
    );

    await tester.tap(find.text('项目管理'));
    await tester.pump();
    expect(find.text('项目 A · 运行'), findsOneWidget);
    expect(find.text('项目 B · 构建'), findsOneWidget);
    final tabListFinder = find.byKey(
      const ValueKey('console-tabs-horizontal-scroll'),
    );
    final tabList = tester.widget<ListView>(tabListFinder);
    final scrollController = tabList.controller!;
    expect(tabList.scrollDirection, Axis.horizontal);
    expect(scrollController.position.maxScrollExtent, greaterThan(0));
    expect(
      find.descendant(of: tabListFinder, matching: find.byType(RawScrollbar)),
      findsNothing,
    );
    await tester.ensureVisible(tabListFinder);
    await tester.pumpAndSettle();
    await tester.drag(
      tabListFinder,
      const Offset(-300, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(scrollController.offset, greaterThan(0));

    final nearEnd = scrollController.position.maxScrollExtent - 20;
    scrollController.jumpTo(nearEnd);
    await tester.pumpAndSettle();
    final lastTab = find.text('项目 A · 历史命令 11');
    final lastTabPosition = tester.getTopLeft(lastTab);
    await tester.tap(lastTab);
    await tester.pump(kDoubleTapTimeout);
    await tester.pump(const Duration(milliseconds: 320));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(FvmManagerApp)),
    );
    expect(
      container.read(fvmControllerProvider).selectedConsoleTabId,
      'history::11',
    );
    expect(scrollController.offset, nearEnd);
    expect(tester.getTopLeft(lastTab), lastTabPosition);

    scrollController.jumpTo(0);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('项目 B · 构建'));
    await tester.tap(find.text('项目 B · 构建'));
    await tester.pump(kDoubleTapTimeout);

    final state = container.read(fvmControllerProvider);
    expect(state.selectedManagedProjectPath, '/tmp/project-b');
    expect(state.selectedConsoleTabId, 'build::/tmp/project-b');
    expect(state.commandLog, isEmpty);

    await tester.pump();
    final projectBTab = find.text('项目 B · 构建');
    expect(projectBTab.hitTestable(), findsOneWidget);
    expect(tester.widget<ListView>(tabListFinder).controller, scrollController);
    final projectBTabPosition = tester.getTopLeft(projectBTab);
    await tester.pump(const Duration(milliseconds: 320));
    expect(tester.getTopLeft(projectBTab), projectBTabPosition);

    await container
        .read(fvmControllerProvider.notifier)
        .closeConsoleTab('build::/tmp/project-b');
    final afterClose = container.read(fvmControllerProvider);
    expect(afterClose.selectedConsoleTabId, 'history::0');
    expect(afterClose.selectedManagedProjectPath, '/tmp/project-a');
    expect(afterClose.commandLog, isEmpty);

    await tester.pumpAndSettle();
    final clearTabs = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '清除已停止的标签',
    );
    await tester.tap(clearTabs);
    await tester.pumpAndSettle();
    final afterClear = container.read(fvmControllerProvider);
    expect(afterClear.consoleTabs.single.id, 'run::/tmp/project-a');
    expect(afterClear.consoleTabs.single.running, isTrue);
    expect(afterClear.selectedConsoleTabId, 'run::/tmp/project-a');
    expect(tester.widget<IconButton>(clearTabs).onPressed, isNull);
  });

  test('stop waits for a process that is still starting', () async {
    if (Platform.isWindows) return;
    final runner = ProcessRunner();
    final starting = Completer<Process>();
    final start = runner.startManaged(
      taskId: 'run::demo',
      starter: () => starting.future,
    );

    final stop = runner.stop('run::demo');
    expect(runner.isRunning('run::demo'), isTrue);

    final process = _PendingProcess();
    starting.complete(process);
    await start;
    await stop;

    expect(process.killed, isTrue);
  });

  test('closing a running console tab stops its task before removal', () async {
    final stopGate = Completer<void>();
    final controller = _CloseTabController(stopGate);
    final container = ProviderContainer(
      overrides: [fvmControllerProvider.overrideWith(() => controller)],
    );
    addTearDown(container.dispose);
    container.read(fvmControllerProvider);

    final close = controller.closeConsoleTab('run::demo');
    expect(controller.stoppedTaskIds, ['run::demo']);
    expect(container.read(fvmControllerProvider).consoleTabs, hasLength(2));

    stopGate.complete();
    await close;

    final state = container.read(fvmControllerProvider);
    expect(state.consoleTabs.map((tab) => tab.id), ['build::demo']);
    expect(state.selectedConsoleTabId, 'build::demo');
  });

  test('closing a completed console tab does not stop a task', () async {
    final controller = _CloseTabController(Completer<void>());
    final container = ProviderContainer(
      overrides: [fvmControllerProvider.overrideWith(() => controller)],
    );
    addTearDown(container.dispose);
    container.read(fvmControllerProvider);

    await controller.closeConsoleTab('build::demo');

    expect(controller.stoppedTaskIds, isEmpty);
    expect(
      container.read(fvmControllerProvider).consoleTabs.map((tab) => tab.id),
      ['run::demo'],
    );
  });

  testWidgets('guides user when FVM cannot be detected', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_MissingFvmController.new),
          pubEnvironmentServiceProvider.overrideWithValue(
            _TestPubEnvironmentService(),
          ),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('未检测到 FVM'), findsOneWidget);
    expect(find.text('安装 FVM'), findsWidgets);
    expect(find.text('选择文件夹'), findsOneWidget);
    expect(find.text('选择程序文件'), findsOneWidget);
    final dialog = find.byType(AlertDialog);
    final windowsPath = find.textContaining(r'%LOCALAPPDATA%\Pub\Cache\bin');
    final macPath = find.textContaining('/opt/homebrew/bin');
    expect(
      find.descendant(of: dialog, matching: windowsPath),
      Platform.isWindows ? findsOneWidget : findsNothing,
    );
    expect(
      find.descendant(of: dialog, matching: macPath),
      Platform.isMacOS ? findsOneWidget : findsNothing,
    );
  });

  testWidgets('collapses project list when window is narrow', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 700);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          pubEnvironmentServiceProvider.overrideWithValue(
            _TestPubEnvironmentService(),
          ),
        ],
        child: const FvmManagerApp(),
      ),
    );

    await tester.tap(find.text('项目管理'));
    await tester.pump();

    expect(
      find.byKey(const ValueKey('collapsed-project-list')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('expanded-project-list')), findsNothing);
    expect(find.byTooltip('选择项目'), findsNothing);
    expect(
      find.byKey(const ValueKey('project-logo-/tmp/demo')),
      findsOneWidget,
    );
    expect(find.byType(FlutterLogo), findsWidgets);
  });

  testWidgets('project refresh reloads and displays package version', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          localProjectServiceProvider.overrideWithValue(
            _RefreshProjectService(),
          ),
          projectRepositoryProvider.overrideWithValue(
            _MemoryProjectRepository(),
          ),
          pubEnvironmentServiceProvider.overrideWithValue(
            _TestPubEnvironmentService(),
          ),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('项目管理'));
    await tester.pump();
    final version = find.byKey(const ValueKey('project-build-version-field'));
    final buildNo = find.byKey(const ValueKey('project-build-number-field'));

    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.ensureVisible(version);
      await tester.enterText(version, 'unsaved');
      await tester.enterText(buildNo, '999');
      final refresh = find.byTooltip('刷新项目信息');
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(version).controller?.text, '2.3.0');
      expect(tester.widget<TextField>(buildNo).controller?.text, '42');
    }
  });

  testWidgets('marks the global SDK only once when its FVM name differs', (
    tester,
  ) async {
    final controller = _VersionsController();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(() => controller),
          pubEnvironmentServiceProvider.overrideWithValue(
            _TestPubEnvironmentService(),
          ),
        ],
        child: const FvmManagerApp(),
      ),
    );

    expect(find.text('3.50.2'), findsOneWidget);
    expect(find.text('FVM 目录 3.50.0'), findsOneWidget);
    await tester.tap(find.text('Flutter 版本'));
    await tester.pumpAndSettle();
    final actual = find.widgetWithText(ListTile, 'Flutter 3.50.2');
    expect(actual, findsOneWidget);
    expect(find.text('当前全局'), findsOneWidget);
    expect(
      find.descendant(of: actual, matching: find.text('当前全局')),
      findsOneWidget,
    );
    expect(find.textContaining('FVM 目录 3.50.0'), findsOneWidget);
    expect(find.text('已安装'), findsOneWidget);
    expect(find.byTooltip('请先切换全局版本'), findsOneWidget);
    expect(find.text('目录已被 3.50.2 占用'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);

    controller.addSameVersionInAnotherDirectory();
    await tester.pump();
    expect(find.text('当前全局'), findsOneWidget);
    await tester.tap(find.byTooltip('打开 Flutter SDK 目录'));
    expect(controller.openedDirectory, '/tmp/fvm/versions/3.50.0');
  });

  testWidgets('removing an SDK restores download without a deletion notice', (
    tester,
  ) async {
    final environment = _TestPubEnvironmentService();
    final fvm = _VersionRemovalFvm(environment);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(
            () => _VersionsController(globalVersion: null),
          ),
          fvmServiceProvider.overrideWithValue(fvm),
          pubEnvironmentServiceProvider.overrideWithValue(environment),
        ],
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('Flutter 版本'));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(ListTile, 'Flutter 3.50.2');
    expect(
      find.descendant(of: row, matching: find.text('已安装')),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('删除此 Flutter 版本'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(fvm.removedVersion, '3.50.0');
    expect(find.textContaining('已删除'), findsNothing);
    expect(find.textContaining('正在删除 Flutter'), findsNothing);
    expect(find.text('已安装'), findsNothing);
    expect(find.textContaining('目录已被'), findsNothing);
    final download = find.descendant(of: row, matching: find.text('下载'));
    expect(download, findsOneWidget);
    final button = find.ancestor(
      of: download,
      matching: find.bySubtype<FilledButton>(),
    );
    expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
    // Let the delayed device check scheduled by refreshInstalled finish.
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('shows FVM dashboard status', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          fvmControllerProvider.overrideWith(_TestController.new),
          pubEnvironmentServiceProvider.overrideWithValue(
            _TestPubEnvironmentService(),
          ),
        ],
        child: const FvmManagerApp(),
      ),
    );

    expect(find.text('Flutter Manager'), findsOneWidget);
    expect(find.text('FVM 4.1.1'), findsOneWidget);
    expect(find.text('3.44.2'), findsOneWidget);
    expect(find.text('更新 FVM'), findsOneWidget);
    expect(find.text('最新版本：4.1.2'), findsOneWidget);
    expect(find.text('打开 FVM 目录'), findsNWidgets(2));
    expect(find.text('打开 Flutter 目录'), findsOneWidget);
    expect(find.text('10.0 MB / 100.0 MB'), findsOneWidget);
    expect(find.text('2.0 MB/s'), findsOneWidget);
    await tester.tap(find.byTooltip('删除此 Flutter 版本'));
    await tester.pumpAndSettle();
    expect(find.text('确认删除 Flutter 版本？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('项目管理'), findsOneWidget);
    expect(find.text('Flutter 版本'), findsOneWidget);
    expect(find.byKey(const ValueKey('fvm-update-dot-top')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('flutter-update-dot-nav')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('fvm-update-dot-top')));
    await tester.pump();
    expect(find.byKey(const ValueKey('fvm-update-dot-top')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('flutter-update-dot-nav')));
    await tester.pump();
    expect(find.byKey(const ValueKey('flutter-update-dot-nav')), findsNothing);

    await tester.tap(find.text('项目管理'));
    await tester.pump();
    expect(find.text('添加项目'), findsOneWidget);
    await tester.tap(find.byTooltip('更多项目操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('备注名称'));
    await tester.pumpAndSettle();
    expect(find.text('设置项目备注名称'), findsOneWidget);
    final aliasField = tester.widget<TextField>(find.byType(TextField).last);
    expect(aliasField.controller?.text, 'demo');
    await tester.enterText(find.byType(TextField).last, '客户项目');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('客户项目'), findsWidgets);
    expect(find.text('打包版本'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey('project-build-version-field')),
          )
          .controller
          ?.text,
      '1.0.0',
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('command-console-search-field')),
      findsOneWidget,
    );
    expect(find.text('运行与调试'), findsOneWidget);
    expect(find.text('构建与打包'), findsOneWidget);
    expect(find.text('Android 渠道（可多选）'), findsNothing);
    await tester.ensureVisible(find.text('构建与打包'));
    await tester.tap(find.text('构建与打包'));
    await tester.pump();
    expect(find.text('Android 渠道（可多选）'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('open-build-output-button')),
      findsOneWidget,
    );
    expect(find.text('DevTools'), findsOneWidget);
    expect(find.text('热重载'), findsOneWidget);
    expect(find.text('热重启'), findsOneWidget);
    await tester.ensureVisible(find.text('dev'));
    await tester.tap(find.text('dev'));
    await tester.pump();
    expect(find.text('已选择 1 个'), findsOneWidget);
    expect(find.text('构建后上传 Bugly 符号表'), findsOneWidget);
    expect(find.text('使用自定义 runCommand 工作流'), findsOneWidget);
    await tester.ensureVisible(find.text('构建与打包'));
    await tester.tap(find.text('构建与打包'));
    await tester.pump();

    await tester.tap(find.text('Flutter 版本'));
    await tester.pump();
    expect(find.text('Flutter 版本'), findsWidgets);
    expect(find.text('稳定版 Stable'), findsOneWidget);
    expect(find.text('FVM 目录'), findsOneWidget);

    expect(find.text('日志'), findsNothing);

    await tester.ensureVisible(find.text('环境配置'));
    await tester.tap(find.text('环境配置'));
    await tester.pump();
    expect(find.text('选择下载源'), findsOneWidget);
    expect(find.text('测试连通性'), findsOneWidget);

    await tester.ensureVisible(find.text('请我喝个茶'));
    await tester.tap(find.text('请我喝个茶'));
    await tester.pumpAndSettle();
    expect(find.text('微信支付'), findsOneWidget);
    expect(find.text('支付宝'), findsOneWidget);
    await tester.ensureVisible(find.text('点击放大扫码').first);
    await tester.tap(find.text('点击放大扫码').first);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    String? copiedEmail;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedEmail = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.ensureVisible(find.text('复制邮箱'));
    await tester.tap(find.text('复制邮箱'));
    await tester.pumpAndSettle();
    expect(find.text('反馈邮箱已复制'), findsOneWidget);
    expect(copiedEmail, 'qw761754627@163.com');
  });
}
