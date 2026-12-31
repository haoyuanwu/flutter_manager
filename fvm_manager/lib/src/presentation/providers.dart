import 'mcp_operations.dart';
import '../data/log_service.dart';
import '../domain/project_creation_options.dart';
import 'dart:async';
import 'dart:convert';
import '../data/signing_preferences.dart';
import 'dart:io';
import '../data/startup_log.dart';
import '../data/build_notification_service.dart';

import 'package:archive/archive_io.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart'
    show WindowChannelException;
import 'package:dio/dio.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show compute, mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';

import '../data/flutter_release_service.dart';
import '../data/fvm_service.dart';
import '../data/flutter_project_creation_service.dart';
import '../data/pub_package_service.dart';
import '../data/project_dependency_service.dart';
import '../domain/project_dependency.dart';
import '../data/flutter_startup_lock_service.dart';
import '../data/flutter_command_service.dart';
import '../data/flutter_device_monitor.dart';
import '../data/environment_diagnostics_service.dart';
import '../data/distribution_service.dart';
import '../data/external_opener.dart';
import '../data/store_review_credentials.dart';
import '../data/store_review_service.dart';
import '../data/pgyer_service.dart';
import '../data/fir_service.dart';
import '../data/custom_command_parser.dart';
import '../data/build_history_repository.dart';
import '../data/local_project_service.dart';
import '../data/native_android_service.dart';
import '../data/project_icon_service.dart';
import '../data/mcp_ai_setup_service.dart';
import '../data/project_repository.dart';
import '../data/pub_environment_service.dart';
import '../data/process_runner.dart';
import '../domain/models.dart';
import '../domain/build_history_models.dart';
import '../domain/project_models.dart';
import 'console_window_service.dart';
import 'mcp_control_server.dart';
import 'status_menu_service.dart';
import '../data/apk_signing_service.dart';
import '../data/apk_install_service.dart';
import '../data/build_directory_watcher.dart';
import '../data/signing_info_service.dart';

part 'local_distribution.dart';

final dioProvider = Provider<Dio>(
  (ref) => Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(minutes: 30),
    ),
  ),
);

final packageInfoProvider = FutureProvider<PackageInfo>((ref) async {
  return await PackageInfo.fromPlatform();
});

final pubEnvironmentServiceProvider = Provider<PubEnvironmentService>(
  (ref) => PubEnvironmentService(),
);

final mcpControlServerProvider = Provider<McpControlServer>((ref) {
  final server = McpControlServer();
  ref.onDispose(() => unawaited(server.stop()));
  return server;
});

class McpServerRuntime {
  const McpServerRuntime({
    this.starting = false,
    this.running = false,
    this.port,
    this.error,
  });
  final bool starting;
  final bool running;
  final int? port;
  final String? error;
}

class McpServerRuntimeController extends Notifier<McpServerRuntime> {
  @override
  McpServerRuntime build() => const McpServerRuntime();
  void update(McpServerRuntime value) => state = value;
}

final mcpServerRuntimeProvider =
    NotifierProvider<McpServerRuntimeController, McpServerRuntime>(
      McpServerRuntimeController.new,
    );

final processRunnerProvider = Provider<ProcessRunner>((ref) {
  final runner = ProcessRunner();
  ref.onDispose(() => unawaited(runner.stopAll()));
  return runner;
});

final fvmServiceProvider = Provider<FvmService>(
  (ref) => FvmService(
    ref.watch(pubEnvironmentServiceProvider),
    onProgress: (message) {
      // 延迟读取，避免 Provider 构造阶段循环依赖。
      Future.microtask(() {
        ref.read(fvmControllerProvider.notifier).showStatus(message);
      });
    },
  ),
);

final flutterStartupLockServiceProvider = Provider<FlutterStartupLockService>(
  (ref) => FlutterStartupLockService(),
);

final localProjectServiceProvider = Provider<LocalProjectService>(
  (ref) => LocalProjectService(),
);

final pubPackageServiceProvider = Provider<PubPackageService>(
  (ref) => PubPackageService(ref.watch(dioProvider)),
);

final projectDependencyServiceProvider = Provider<ProjectDependencyService>(
  (ref) => const ProjectDependencyService(),
);

final flutterProjectCreationServiceProvider =
    Provider<FlutterProjectCreationService>(
      (ref) => FlutterProjectCreationService(
        ref.watch(fvmServiceProvider),
        ref.watch(processRunnerProvider),
        ref.watch(localProjectServiceProvider),
      ),
    );

final mcpAiSetupServiceProvider = Provider<McpAiSetupService>(
  (ref) => McpAiSetupService(),
);

final projectIconProvider = FutureProvider.autoDispose.family<String?, String>(
  (ref, projectPath) => ProjectIconService().findIcon(projectPath),
);

final externalOpenerProvider = Provider<ExternalOpener>(
  (ref) => const ExternalOpener(),
);

final storeReviewServiceProvider = Provider<StoreReviewService>(
  (ref) => StoreReviewService(),
);

final storeReviewCredentialsProvider = Provider<StoreReviewCredentials>(
  (ref) => StoreReviewCredentials(),
);

final distributionServiceProvider = Provider<DistributionService>(
  (ref) => DistributionService(),
);

final buildDirectoryWatcherProvider = Provider<BuildDirectoryWatcher>((ref) {
  final watcher = BuildDirectoryWatcher();
  ref.onDispose(() => watcher.dispose());
  return watcher;
});

final apkSigningServiceProvider = Provider<ApkSigningService>(
  (ref) => ApkSigningService(ref.watch(processRunnerProvider)),
);

final buildNotificationServiceProvider = Provider<BuildNotificationService>(
  (ref) => const BuildNotificationService(),
);

final apkInstallServiceProvider = Provider<ApkInstallService>(
  (ref) => ApkInstallService(
    ref.watch(processRunnerProvider),
    ref.watch(pubEnvironmentServiceProvider),
  ),
);

final signingInfoServiceProvider = Provider<SigningInfoService>(
  (ref) => SigningInfoService(ref.watch(processRunnerProvider)),
);

final apkSigningControllerProvider =
    NotifierProvider<ApkSigningController, ApkSigningState>(
      ApkSigningController.new,
    );

final signingPreferencesStoreProvider = Provider<SigningPreferencesStore>(
  (ref) => SigningPreferencesStore(),
);
final signingPreferencesProvider =
    NotifierProvider<SigningPreferencesController, SigningPreferences>(
      SigningPreferencesController.new,
    );

class SigningPreferencesController extends Notifier<SigningPreferences> {
  Future<void> _pending = Future.value();
  @override
  SigningPreferences build() =>
      ref.read(signingPreferencesStoreProvider).load();
  Future<void> update({bool? rememberChoice, bool? replaceSource}) {
    final task = _pending.then((_) async {
      final next = state.copyWith(
        rememberChoice: rememberChoice,
        replaceSource: replaceSource,
      );
      await ref.read(signingPreferencesStoreProvider).save(next);
      if (ref.mounted) state = next;
    });
    _pending = task.then((_) {}, onError: (Object error) {});
    return task;
  }
}

class ApkSigningState {
  const ApkSigningState({
    this.unsignedApks = const [],
    this.signedApks = const [],
    this.signingInProgress = false,
    this.signingStatus = '',
  });

  final List<ApkInfo> unsignedApks;
  final List<SignedApkInfo> signedApks;
  final bool signingInProgress;
  final String signingStatus;

  ApkSigningState copyWith({
    List<ApkInfo>? unsignedApks,
    List<SignedApkInfo>? signedApks,
    bool? signingInProgress,
    String? signingStatus,
  }) => ApkSigningState(
    unsignedApks: unsignedApks ?? this.unsignedApks,
    signedApks: signedApks ?? this.signedApks,
    signingInProgress: signingInProgress ?? this.signingInProgress,
    signingStatus: signingStatus ?? this.signingStatus,
  );
}

class ApkSigningController extends Notifier<ApkSigningState> {
  @override
  ApkSigningState build() => const ApkSigningState();

  void addUnsignedApks(List<ApkInfo> apks) {
    final existing = state.unsignedApks.map((a) => a.path).toSet();
    final newApks = apks.where((a) => !existing.contains(a.path)).toList();
    state = state.copyWith(unsignedApks: [...state.unsignedApks, ...newApks]);
  }

  void updateApkOutputName(String path, String outputName) {
    state = state.copyWith(
      unsignedApks: state.unsignedApks.map((apk) {
        return apk.path == path ? apk.copyWith(outputName: outputName) : apk;
      }).toList(),
    );
  }

  void removeUnsignedApk(String path) {
    state = state.copyWith(
      unsignedApks: state.unsignedApks.where((a) => a.path != path).toList(),
    );
  }

  void clearUnsignedApks() {
    state = state.copyWith(unsignedApks: const []);
  }

  void clearSignedApks() {
    state = state.copyWith(signedApks: const [], signingStatus: '');
  }

  Future<void> signSelectedApks({
    required String jksPath,
    required String password,
    required String keyAlias,
    String? outputDir,
    String outputNamePrefix = '',
    String outputNameSuffix = '_signed',
    required List<String> selectedPaths,
    Future<bool> Function(int count)? chooseSourceHandling,
  }) async {
    if (selectedPaths.isEmpty) return;

    final service = ref.read(apkSigningServiceProvider);
    final signingOutputDir = outputDir?.trim().isNotEmpty == true
        ? outputDir!.trim()
        : service.defaultOutputDirectory;

    final apksToSign = state.unsignedApks
        .where((a) => selectedPaths.contains(a.path))
        .toList();
    if (apksToSign.isEmpty) return;

    state = state.copyWith(
      signingInProgress: true,
      signingStatus: '正在签名...',
      signedApks: [...state.signedApks],
    );

    final results = <SignedApkInfo>[];
    final total = apksToSign.length;

    for (var i = 0; i < total; i++) {
      final apk = apksToSign[i];
      state = state.copyWith(
        signingStatus: '签名中 (${i + 1}/$total): ${apk.name}',
      );

      final result = await service.signApk(
        apkPath: apk.path,
        jksPath: jksPath,
        password: password,
        keyAlias: keyAlias,
        outputDir: signingOutputDir,
        customBaseName: apk.outputName.isEmpty ? null : apk.outputName,
        outputNamePrefix: outputNamePrefix,
        outputNameSuffix: outputNameSuffix,
      );
      results.add(result);
    }

    final successful = results.where((result) => result.success).length;
    String? handlingError;
    if (successful > 0 && chooseSourceHandling != null) {
      try {
        final replace = await chooseSourceHandling(successful);
        if (replace) {
          for (var i = 0; i < results.length; i++) {
            if (results[i].success) {
              results[i] = await service.replaceOriginal(results[i]);
            }
          }
        }
      } on Object catch (error) {
        handlingError = '，源文件处理未完成，已保留签名产物：$error';
      }
    }

    state = state.copyWith(
      signingInProgress: false,
      signingStatus:
          '签名完成: ${results.where((r) => r.success).length}/$total 成功'
          '${handlingError ?? ''}'
          '${results.any((r) => r.sourceReplacementError != null) ? '，部分源文件未能覆盖，请查看结果' : ''}',
      signedApks: [...state.signedApks, ...results],
    );
  }
}

final environmentDiagnosticsServiceProvider =
    Provider<EnvironmentDiagnosticsService>(
      (ref) => EnvironmentDiagnosticsService(
        ref.watch(pubEnvironmentServiceProvider),
        ref.watch(fvmServiceProvider),
      ),
    );

final pgyerServiceProvider = Provider<PgyerService>(
  (ref) => PgyerService(ref.watch(dioProvider)),
);

final firServiceProvider = Provider<FirService>(
  (ref) => FirService(ref.watch(dioProvider)),
);

final projectRepositoryProvider = Provider<ProjectRepository>(
  (ref) => ProjectRepository(),
);

final buildHistoryRepositoryProvider = Provider<BuildHistoryRepository>(
  (ref) => BuildHistoryRepository(),
);

final flutterCommandServiceProvider = Provider<FlutterCommandService>(
  (ref) => FlutterCommandService(
    ref.watch(fvmServiceProvider),
    ref.watch(processRunnerProvider),
  ),
);

final nativeAndroidServiceProvider = Provider<NativeAndroidService>(
  (ref) => NativeAndroidService(
    ref.watch(flutterCommandServiceProvider),
    ref.watch(processRunnerProvider),
    ref.watch(pubEnvironmentServiceProvider),
    ref.watch(apkInstallServiceProvider),
    ref.watch(apkSigningServiceProvider),
  ),
);

final flutterDeviceMonitorProvider = Provider<FlutterDeviceMonitor>((ref) {
  final monitor = FlutterDeviceMonitor(ref.watch(fvmServiceProvider));
  ref.onDispose(() => unawaited(monitor.dispose()));
  return monitor;
});

final customCommandParserProvider = Provider<CustomCommandParser>(
  (ref) => CustomCommandParser(),
);

final releaseServiceProvider = Provider<FlutterReleaseService>(
  (ref) => FlutterReleaseService(
    ref.watch(dioProvider),
    ref.watch(pubEnvironmentServiceProvider),
  ),
);

final fvmControllerProvider = NotifierProvider<FvmController, FvmState>(
  FvmController.new,
);

// Run mode is independent of packaging mode, with Debug as the default for
// every project. Keep each project's choice for this app session.
class ProjectRunModes extends Notifier<Map<String, ProjectRunMode>> {
  @override
  Map<String, ProjectRunMode> build() => const {};

  void select(String path, ProjectRunMode mode) =>
      state = {...state, path: mode};
}

final projectRunModesProvider =
    NotifierProvider<ProjectRunModes, Map<String, ProjectRunMode>>(
      ProjectRunModes.new,
    );

/// A confirmation belongs to this request, even if the same file is retried.
class DistributionUpload {
  DistributionUpload._(this.filePath);

  final String filePath;
  final _token = CancelToken();
  final _finished = Completer<void>();

  Future<void> get finished => _finished.future;
}

class FvmController extends Notifier<FvmState> {
  final ProjectCommandLogBuffer _commandLogs = ProjectCommandLogBuffer();
  final Map<String, ({String projectPath, String label})> _activeCommandTasks =
      {};
  final Set<String> _stoppingCommandTasks = {};
  final Set<String> _closedConsoleTabIds = {};
  final Set<String> _closingConsoleTabIds = {};
  final Map<String, String> _consoleModes = {};
  final Map<String, ProjectRunMode> _activeRunModes = {};
  final Map<String, int> _mcpRuntimeCursors = {};
  final Map<String, int> _mcpLogResetCursors = {};
  McpControlServer get _mcpControlServer => ref.read(mcpControlServerProvider);
  Future<void> _mcpSyncOperations = Future.value();
  String? _mainBuildConsoleProjectPath;

  bool get selectedProjectCommandRunning =>
      activeTasksForSelectedProject.isNotEmpty;

  bool get selectedProjectBuildConsoleVisible =>
      state.buildConsoleVisible &&
      _mainBuildConsoleProjectPath == state.selectedManagedProjectPath;

  bool selectedTaskActive(String kind) {
    final path = state.selectedManagedProjectPath;
    return path != null &&
        _activeCommandTasks.containsKey(
          kind == 'run'
              ? _runTaskId(path, state.selectedDeviceId)
              : _taskId(kind, path),
        );
  }

  List<({String id, String label})> get activeTasksForSelectedProject {
    final path = state.selectedManagedProjectPath;
    if (path == null) return const [];
    return _activeCommandTasks.entries
        .where((entry) => entry.value.projectPath == path)
        .map((entry) => (id: entry.key, label: entry.value.label))
        .toList(growable: false);
  }

  List<({String id, String label})> _tasksForProject(String projectPath) =>
      _activeCommandTasks.entries
          .where((entry) => entry.value.projectPath == projectPath)
          .map((entry) => (id: entry.key, label: entry.value.label))
          .toList(growable: false);

  @override
  FvmState build() => const FvmState();

  Future<void> initialize() async {
    StartupLog.write('initialize.enter', {'loading': state.loading});
    if (state.loading) return;
    state = state.copyWith(loading: true, errorMessage: null);
    await StatusMenuService.instance.initialize(
      _openConsoleWindow,
      onRunProjectAction: _runProjectActionFromConsole,
    );
    try {
      await ConsoleWindowService.instance
          .registerMainHandler((call) async {
            final arguments =
                call.arguments as Map<dynamic, dynamic>? ?? const {};
            switch (call.method) {
              case 'inspectStartupLock':
                return (await inspectProjectStartupLock(
                  arguments['projectPath'] as String,
                )).toJson();
              case 'stopStartupLock':
                return (await stopProjectStartupLock(
                  arguments['projectPath'] as String,
                  FlutterLockReport.fromJson(arguments['report'] as Map),
                  force: arguments['force'] == true,
                )).toJson();
              case 'stopCommand':
                final taskId = arguments['taskId'] as String?;
                if (taskId != null) {
                  await stopProjectCommand(taskId);
                  if (arguments['waitForExit'] == true) {
                    await waitForProjectCommandExit(taskId);
                  }
                }
                return null;
              case 'clearCommandLog':
                final tabId =
                    arguments['tabId'] as String? ??
                    arguments['projectPath'] as String?;
                if (tabId != null) {
                  _clearCommandLogFor(
                    state.consoleTabs.any((tab) => tab.id == tabId)
                        ? tabId
                        : _tabIdForProjectFallback(tabId),
                  );
                }
                return null;
              case 'runProjectAction':
                final projectPath = arguments['projectPath'] as String?;
                final action = arguments['action'] as String?;
                if (projectPath != null && action != null) {
                  await _runProjectActionFromConsole(
                    projectPath,
                    action,
                    tabId: arguments['tabId'] as String?,
                  );
                }
                return null;
              case 'consoleReady':
                final projectPath = arguments['projectPath'] as String?;
                if (projectPath != null) {
                  ConsoleWindowService.instance.markReady(
                    projectPath,
                    windowId: arguments['windowId'] as String?,
                  );
                }
                return null;
            }
          })
          .timeout(const Duration(seconds: 3));
    } on MissingPluginException {
      // Widget tests do not load desktop window plugins.
    } on WindowChannelException {
      // 独立控制台通道失败不能阻断 FVM 配置加载与环境检测。
    } on TimeoutException {
      // 原生通道未响应时继续加载主界面，避免一直显示未安装 FVM。
    }
    state = state.copyWith(loading: true, errorMessage: null);
    final fvm = ref.read(fvmServiceProvider);
    try {
      final environment = ref.read(pubEnvironmentServiceProvider);
      await environment.load();
      StartupLog.write('initialize.settings.loaded');
      try {
        await ref
            .read(buildHistoryRepositoryProvider)
            .recoverInterruptedSessions();
      } on Object {
        // 构建历史恢复失败不应阻断 App 初始化，原文件保留供后续恢复。
      }
      final projects = await ref.read(projectRepositoryProvider).load();
      state = state.copyWith(
        useDomesticMirror: environment.useDomesticMirror,
        mirrorId: environment.mirrorId,
        autoOpenConsoleWindow: environment.autoOpenConsoleWindow,
        showMainWindowConsole: environment.showMainWindowConsole,
        showConsoleQuickCommands: environment.showConsoleQuickCommands,
        buildOpensConsoleWindow: environment.buildOpensConsoleWindow,
        mcpServerEnabled: environment.mcpServerEnabled,
        mcpServerPort: environment.mcpServerPort,
        mcpServerToken: environment.mcpServerToken,
        managedProjects: projects,
        selectedManagedProjectPath:
            state.selectedManagedProjectPath ?? projects.firstOrNull?.path,
        projectBuildTarget: projects.firstOrNull == null
            ? state.projectBuildTarget
            : projects.first.lastBuildTarget,
        projectBuildMode:
            projects.firstOrNull?.lastBuildMode ?? state.projectBuildMode,
        selectedDeviceId: projects.firstOrNull?.selectedDeviceId,
        selectedAndroidFlavors:
            projects.firstOrNull?.selectedFlavors ?? const [],
        cleanBeforeBuild: projects.firstOrNull?.cleanBeforeBuild ?? false,
        androidTargetPlatform:
            projects.firstOrNull?.androidTargetPlatform ?? 'android-arm64',
      );
      unawaited(_syncMcpControlServer());
      final version = await fvm.detect();
      StartupLog.write('initialize.fvm.result', {'version': version});
      state = state.copyWith(
        fvmInstalled: version != null,
        fvmVersion: version,
      );
      final native = _selectedManagedProject?.isNativeAndroid == true;
      if (version != null) {
        unawaited(refreshInstalled(startDeviceMonitoring: !native));
      }
      if (native || version == null) {
        unawaited(_startDeviceMonitoringAfterDelay());
      }
      unawaited(_refreshReleaseMetadata(showNotice: true));
    } catch (error) {
      StartupLog.write('initialize.error', {'error': error.toString()});
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
      _publishStatusMenu();
    }
  }

  Future<void> _refreshReleaseMetadata({bool showNotice = false}) async {
    try {
      final results = await Future.wait<Object?>([
        ref.read(releaseServiceProvider).fetchReleases(),
        ref.read(releaseServiceProvider).fetchLatestFvmVersion(),
      ]);
      final releases = results[0] as List<FlutterRelease>;
      final latestStable = releases
          .where((release) => release.channel == ReleaseChannel.stable)
          .firstOrNull;
      state = state.copyWith(
        releases: releases,
        latestFvmVersion: results[1] as String?,
        latestFlutterVersion: latestStable?.version,
      );
      _syncUpdateState(showNotice: showNotice);
      _publishStatusMenu();
    } catch (_) {
      // 网络版本信息不应该阻塞首次启动；失败后用户刷新或下次启动再试。
    }
  }

  Future<void> refreshInstalled({
    bool includeCacheSize = false,
    bool startDeviceMonitoring = true,
  }) async {
    final fvm = ref.read(fvmServiceProvider);
    try {
      final futures = <Future<Object?>>[
        fvm.listInstalled(),
        fvm.globalVersion(),
        if (includeCacheSize) fvm.cacheSizeBytes(),
      ];
      final results = await Future.wait<Object?>(futures);
      final installed = [...results[0] as List<InstalledSdk>]
        ..sort(_compareInstalledSdks);
      state = state.copyWith(
        installed: installed,
        globalVersion: results[1] as String?,
        fvmCacheSizeBytes: includeCacheSize
            ? results[2] as int
            : state.fvmCacheSizeBytes,
        errorMessage: null,
      );
      _publishStatusMenu();
      if (startDeviceMonitoring) unawaited(_startDeviceMonitoringAfterDelay());
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> _startDeviceMonitoringAfterDelay() async {
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await _startDeviceMonitoring();
  }

  void selectChannel(ReleaseChannel channel) {
    state = state.copyWith(selectedChannel: channel, releaseDisplayLimit: 30);
  }

  void loadMoreReleases() {
    state = state.copyWith(releaseDisplayLimit: state.releaseDisplayLimit + 30);
  }

  Future<void> installFvm() async {
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在安装 FVM…',
    );
    try {
      await ref
          .read(fvmServiceProvider)
          .install(
            onOutput: (message) =>
                state = state.copyWith(statusMessage: message.trim()),
          );
      final version = await ref.read(fvmServiceProvider).detect();
      if (version == null) throw Exception('FVM 安装完成，但仍无法检测到可执行文件');
      state = state.copyWith(
        fvmInstalled: true,
        fvmVersion: version,
        statusMessage: 'FVM 安装完成',
      );
      await refreshInstalled();
      _syncUpdateState();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> selectLocalFvmDirectory({bool chooseFile = false}) async {
    try {
      final directory = chooseFile
          ? (await openFile(
              confirmButtonText: '选择 fvm 程序',
              acceptedTypeGroups: [
                if (Platform.isWindows)
                  const XTypeGroup(
                    label: 'FVM 可执行文件',
                    extensions: ['exe', 'bat', 'cmd'],
                  ),
                const XTypeGroup(label: '全部文件'),
              ],
            ))?.path
          : await getDirectoryPath(confirmButtonText: '使用此文件夹');
      if (directory == null) return;
      state = state.copyWith(
        loading: true,
        errorMessage: null,
        statusMessage: '正在验证本地 FVM…',
      );
      final fvm = ref.read(fvmServiceProvider);
      final version = await fvm.useLocalDirectory(directory);
      // 同步可执行路径，保证本次会话立刻可用（不必重启）。
      final confirmed = await fvm.detect();
      final resolvedVersion = (confirmed?.trim().isNotEmpty ?? false)
          ? confirmed!.trim()
          : (version.trim().isEmpty ? '已配置' : version.trim());
      state = state.copyWith(
        fvmInstalled: true,
        fvmVersion: resolvedVersion,
        statusMessage: '已使用本地 FVM $resolvedVersion',
      );
      try {
        await refreshInstalled();
      } on Object catch (error) {
        // SDK 列表失败不影响“已识别 FVM”本身。
        state = state.copyWith(
          statusMessage: '已使用本地 FVM $resolvedVersion',
          errorMessage: _message(error),
        );
      }
      _syncUpdateState();
    } catch (error) {
      state = state.copyWith(
        errorMessage: _message(error),
        statusMessage: null,
      );
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> updateFvm() async {
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在更新 FVM…',
    );
    try {
      await ref
          .read(fvmServiceProvider)
          .update(
            onOutput: (message) =>
                state = state.copyWith(statusMessage: message.trim()),
          );
      final version = await ref.read(fvmServiceProvider).detect();
      state = state.copyWith(
        fvmInstalled: true,
        fvmVersion: version,
        statusMessage: 'FVM 已更新至 $version',
      );
      await refreshInstalled();
      _syncUpdateState();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> download(FlutterRelease release) async {
    if (!_ensureFvmReady('安装 Flutter ${release.version}')) return;
    state = state.copyWith(
      activeVersion: release.version,
      downloadProgress: 0,
      downloadReceivedBytes: 0,
      downloadTotalBytes: 0,
      downloadBytesPerSecond: 0,
      downloadPhase: '准备下载',
      errorMessage: null,
      statusMessage: '正在下载 Flutter ${release.version}',
    );
    try {
      final cache = await ref.read(fvmServiceProvider).cachePath();
      await ref
          .read(releaseServiceProvider)
          .downloadAndInstall(
            release: release,
            fvmCachePath: cache,
            onProgress: (progress, received, total, speed, phase) =>
                state = state.copyWith(
                  downloadProgress: progress,
                  downloadReceivedBytes: received,
                  downloadTotalBytes: total,
                  downloadBytesPerSecond: speed,
                  downloadPhase: phase,
                ),
          );
      state = state.copyWith(statusMessage: 'Flutter ${release.version} 安装完成');
      await refreshInstalled();
      _syncUpdateState();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(activeVersion: null, downloadProgress: 0);
    }
  }

  void cancelDownload() => ref.read(releaseServiceProvider).cancel();

  Future<void> installRequiredFlutterVersion([String? requestedVersion]) async {
    if (!_ensureFvmReady('安装 Flutter SDK') || state.activeVersion != null) {
      return;
    }
    final version = requestedVersion?.trim().isNotEmpty == true
        ? requestedVersion!.trim()
        : state.latestFlutterVersion;
    final stableReleases =
        state.releases
            .where((release) => release.channel == ReleaseChannel.stable)
            .toList()
          ..sort((a, b) => b.releaseDate.compareTo(a.releaseDate));
    final release = version == null
        ? stableReleases.firstOrNull
        : state.releases.where((item) => item.version == version).firstOrNull;
    if (release == null) {
      state = state.copyWith(
        errorMessage: version == null
            ? '暂时无法获取推荐 Flutter 版本，请检查网络后重新诊断。'
            : '版本列表中未找到 Flutter $version，请刷新版本信息后重试。',
      );
      return;
    }

    await download(release);
    final installed = state.installedByRelease[release.version];
    if (installed != null && state.globalVersion == null) {
      await setGlobal(installed.name);
    }
  }

  Future<void> registerCreatedProject(FlutterProject inspected) async {
    final project = inspected.copyWith(
      lastBuildTarget: _defaultBuildTarget(inspected),
    );
    final projects = await ref
        .read(projectRepositoryProvider)
        .upsert(state.managedProjects, project);
    state = state.copyWith(
      managedProjects: projects,
      selectedManagedProjectPath: project.path,
      selectedAndroidFlavors: project.selectedFlavors,
      projectBuildTarget: project.lastBuildTarget,
      projectBuildMode: project.lastBuildMode,
      cleanBeforeBuild: project.cleanBeforeBuild,
      androidTargetPlatform: project.androidTargetPlatform,
      selectedConsoleTabId: null,
      commandLog: '',
      commandRunning: false,
      activeCommand: null,
      devices: const [],
      selectedDeviceId: null,
      errorMessage: null,
      statusMessage: '已创建并添加项目 ${project.displayName}',
    );
    _publishStatusMenu();
    unawaited(_startDeviceMonitoring());
  }

  Future<void> addManagedProject() async {
    try {
      final service = ref.read(localProjectServiceProvider);
      final path = await service.chooseDirectory();
      if (path != null) await _addProjectFromPath(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> addProjectByDragDrop(String path) => _addProjectFromPath(path);

  Future<void> _addProjectFromPath(String path) async {
    try {
      // 检查是否已经是管理的项目
      final existing = state.managedProjects
          .where((project) => project.path == path)
          .firstOrNull;
      if (existing != null) {
        // 如果已存在，只选中它
        await selectManagedProject(path);
        state = state.copyWith(
          statusMessage: '项目 ${existing.displayName} 已存在，已切换到该项目',
        );
        return;
      }

      state = state.copyWith(
        loading: true,
        errorMessage: null,
        statusMessage: '正在读取项目信息…',
      );

      final service = ref.read(localProjectServiceProvider);
      final inspected = await service.inspectProject(path);
      final project = inspected.copyWith(
        lastBuildTarget: _defaultBuildTarget(inspected),
      );
      final projects = await ref
          .read(projectRepositoryProvider)
          .upsert(state.managedProjects, project);
      state = state.copyWith(
        managedProjects: projects,
        selectedManagedProjectPath: project.path,
        selectedDeviceId: _availableProjectDevice(project),
        selectedAndroidFlavors: project.selectedFlavors,
        projectBuildTarget: project.lastBuildTarget,
        projectBuildMode: project.lastBuildMode,
        cleanBeforeBuild: project.cleanBeforeBuild,
        androidTargetPlatform: project.androidTargetPlatform,
        statusMessage: '已添加项目 ${project.displayName}',
      );
      _publishStatusMenu();
      unawaited(_startDeviceMonitoring());
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> selectManagedProject(String path) async {
    final current = state.managedProjects
        .where((project) => project.path == path)
        .firstOrNull;
    if (current != null) {
      final updated = current.copyWith(
        lastOpened: DateTime.now(),
        selectedDeviceId: _availableProjectDevice(current),
      );
      final projects = await ref
          .read(projectRepositoryProvider)
          .upsert(state.managedProjects, updated);
      state = state.copyWith(
        managedProjects: projects,
        selectedManagedProjectPath: path,
        selectedDeviceId: _availableProjectDevice(updated),
        selectedAndroidFlavors: updated.selectedFlavors,
        projectBuildTarget: updated.lastBuildTarget,
        projectBuildMode: updated.lastBuildMode,
        cleanBeforeBuild: updated.cleanBeforeBuild,
        androidTargetPlatform: updated.androidTargetPlatform,
        selectedConsoleTabId: state.consoleTabs
            .where((tab) => tab.projectPath == path)
            .lastOrNull
            ?.id,
        commandLog: _commandLogs.logFor(
          state.consoleTabs
                  .where((tab) => tab.projectPath == path)
                  .lastOrNull
                  ?.id ??
              '',
        ),
        commandRunning: _hasActiveTasks(path),
        activeCommand: _activeLabels(path),
      );
      _publishStatusMenu();
      _syncDeviceSource();
    }
  }

  Future<void> refreshManagedProject() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    ref.invalidate(projectIconProvider(path));
    state = state.copyWith(loading: true, errorMessage: null);
    try {
      final service = ref.read(localProjectServiceProvider);
      final inspected = await service.inspectProject(path);
      final info = await service.readProjectInfo(path);
      final previous = state.managedProjects
          .where((item) => item.path == path)
          .firstOrNull;
      final bugly = (previous?.bugly ?? inspected.bugly).copyWith(
        bundleId: inspected.isNativeAndroid
            ? info.bundleId ?? ''
            : previous?.bugly.bundleId ?? inspected.bugly.bundleId,
        version: info.version ?? '',
        buildNo: info.buildNo ?? '',
      );
      final project = previous == null
          ? inspected.copyWith(bugly: bugly)
          : inspected.copyWith(
              alias: previous.alias,
              tags: previous.tags,
              sortOrder: previous.sortOrder,
              bugly: bugly,
              pgyer: previous.pgyer,
              fir: previous.fir,
              selectedDeviceId: previous.selectedDeviceId,
              nativeRunFlavor:
                  inspected.androidFlavors.contains(previous.nativeRunFlavor)
                  ? previous.nativeRunFlavor
                  : null,
              selectedFlavors: previous.selectedFlavors
                  .where(inspected.androidFlavors.contains)
                  .toList(),
              lastBuildMode: previous.lastBuildMode,
              lastBuildTarget: previous.lastBuildTarget,
              cleanBeforeBuild: previous.cleanBeforeBuild,
              androidTargetPlatform: previous.androidTargetPlatform,
              useCustomCommands: previous.useCustomCommands,
              customCommandCode: previous.customCommandCode,
            );
      final projects = await ref
          .read(projectRepositoryProvider)
          .upsert(state.managedProjects, project);
      state = state.copyWith(
        managedProjects: projects,
        selectedAndroidFlavors: state.selectedAndroidFlavors
            .where(project.androidFlavors.contains)
            .toList(),
        projectBuildTarget: project.lastBuildTarget,
        projectBuildMode: project.lastBuildMode,
        cleanBeforeBuild: project.cleanBeforeBuild,
        androidTargetPlatform: project.androidTargetPlatform,
        statusMessage: '项目信息已刷新',
      );
      _publishStatusMenu();
      _syncDeviceSource();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> removeManagedProject(String path) async {
    final projects = await ref
        .read(projectRepositoryProvider)
        .remove(state.managedProjects, path);
    state = state.copyWith(
      managedProjects: projects,
      selectedManagedProjectPath: projects.firstOrNull?.path,
      selectedDeviceId: projects.firstOrNull?.selectedDeviceId,
      selectedAndroidFlavors: projects.firstOrNull?.selectedFlavors ?? const [],
      projectBuildTarget: projects.firstOrNull == null
          ? state.projectBuildTarget
          : projects.first.lastBuildTarget,
      projectBuildMode:
          projects.firstOrNull?.lastBuildMode ?? state.projectBuildMode,
      cleanBeforeBuild: projects.firstOrNull?.cleanBeforeBuild ?? false,
      androidTargetPlatform:
          projects.firstOrNull?.androidTargetPlatform ?? 'android-arm64',
      statusMessage: '项目记录已移除（本地文件未删除）',
    );
    _publishStatusMenu();
    _syncDeviceSource();
  }

  Future<void> relocateManagedProject(FlutterProject missingProject) async {
    try {
      final service = ref.read(localProjectServiceProvider);
      final path = await service.chooseDirectory();
      if (path == null) return;
      final inspected = await service.inspectProject(path);
      if (inspected.isNativeAndroid != missingProject.isNativeAndroid) {
        throw Exception('新目录与原项目类型不一致，请选择相同类型的项目');
      }
      final relocated = inspected.copyWith(
        alias: missingProject.alias,
        tags: missingProject.tags,
        sortOrder: missingProject.sortOrder,
        bugly: inspected.isNativeAndroid
            ? inspected.bugly
            : missingProject.bugly,
        pgyer: missingProject.pgyer,
        fir: missingProject.fir,
        selectedDeviceId: missingProject.selectedDeviceId,
        nativeRunFlavor:
            inspected.androidFlavors.contains(missingProject.nativeRunFlavor)
            ? missingProject.nativeRunFlavor
            : null,
        selectedFlavors: missingProject.selectedFlavors
            .where(inspected.androidFlavors.contains)
            .toList(),
        lastBuildMode: missingProject.lastBuildMode,
        lastBuildTarget: missingProject.lastBuildTarget,
        cleanBeforeBuild: missingProject.cleanBeforeBuild,
        androidTargetPlatform: missingProject.androidTargetPlatform,
        useCustomCommands: missingProject.useCustomCommands,
        customCommandCode: missingProject.customCommandCode,
        pathExists: true,
      );
      final projects = await ref
          .read(projectRepositoryProvider)
          .relocate(state.managedProjects, missingProject.path, relocated);
      state = state.copyWith(
        managedProjects: projects,
        selectedManagedProjectPath: relocated.path,
        selectedDeviceId: relocated.selectedDeviceId,
        selectedAndroidFlavors: relocated.selectedFlavors,
        projectBuildMode: relocated.lastBuildMode,
        projectBuildTarget: relocated.lastBuildTarget,
        cleanBeforeBuild: relocated.cleanBeforeBuild,
        androidTargetPlatform: relocated.androidTargetPlatform,
        statusMessage: '项目已重新定位到 ${relocated.path}',
      );
      _publishStatusMenu();
      _syncDeviceSource();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  void toggleAndroidFlavor(String flavor) {
    final selected = [...state.selectedAndroidFlavors];
    selected.contains(flavor) ? selected.remove(flavor) : selected.add(flavor);
    state = state.copyWith(selectedAndroidFlavors: selected);
    _updateSelectedProject(
      (project) => project.copyWith(selectedFlavors: selected),
    );
  }

  void selectAndroidRunFlavor(String flavor) {
    final project = _selectedManagedProject;
    if (project == null ||
        !project.isNativeAndroid ||
        !project.androidFlavors.contains(flavor)) {
      return;
    }
    _updateSelectedProject((p) => p.copyWith(nativeRunFlavor: flavor));
  }

  void selectProjectBuildMode(ProjectBuildMode mode) {
    state = state.copyWith(projectBuildMode: mode);
    _updateSelectedProject((project) => project.copyWith(lastBuildMode: mode));
  }

  void selectProjectBuildTarget(ProjectBuildTarget target) {
    state = state.copyWith(projectBuildTarget: target);
    _updateSelectedProject(
      (project) => project.copyWith(lastBuildTarget: target),
    );
  }

  void setCleanBeforeBuild(bool value) {
    state = state.copyWith(cleanBeforeBuild: value);
    _updateSelectedProject(
      (project) => project.copyWith(cleanBeforeBuild: value),
    );
  }

  void setAndroidTargetPlatform(String value) {
    state = state.copyWith(androidTargetPlatform: value);
    _updateSelectedProject(
      (project) => project.copyWith(androidTargetPlatform: value),
    );
  }

  void setUseCustomCommands(bool value) {
    _updateSelectedProject(
      (project) => project.copyWith(useCustomCommands: value),
    );
  }

  Future<void> saveCustomCommandCode(String code) async {
    _updateSelectedProject(
      (project) => project.copyWith(customCommandCode: code),
      persist: false,
    );
    await ref.read(projectRepositoryProvider).save(state.managedProjects);
    state = state.copyWith(statusMessage: '自定义构建工作流已保存');
  }

  void updateBuglyConfig(BuglyUploadConfig config) {
    _updateSelectedProject((project) => project.copyWith(bugly: config));
  }

  Future<void> chooseBuglyJar() async {
    try {
      final path = await ref.read(localProjectServiceProvider).chooseBuglyJar();
      if (path == null) return;
      final project = _selectedManagedProject;
      if (project != null) {
        updateBuglyConfig(project.bugly.copyWith(jarPath: path));
      }
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  /// 从项目文件中重新读取 Bundle ID、Version、Build No，
  /// 覆盖 Bugly 配置中的对应字段（保留手动填写的 appId / appKey / jarPath）。
  Future<void> refreshBuglyFromProject() async {
    final project = _selectedManagedProject;
    if (project == null) return;
    try {
      final info = await ref
          .read(localProjectServiceProvider)
          .readProjectInfo(project.path);
      updateBuglyConfig(
        project.bugly.copyWith(
          bundleId: info.bundleId ?? project.bugly.bundleId,
          version: info.version ?? project.bugly.version,
          buildNo: info.buildNo ?? project.bugly.buildNo,
        ),
      );
      state = state.copyWith(
        statusMessage:
            '已从项目读取：'
            '${info.bundleId ?? "-"} / ${info.version ?? "-"} / ${info.buildNo ?? "-"}',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> updateProjectBuildVersion(String version, String buildNo) async {
    final project = _selectedManagedProject;
    if (project == null) return;
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在更新项目版本…',
    );
    try {
      final androidSynchronized = await ref
          .read(localProjectServiceProvider)
          .updateProjectVersion(
            project.path,
            version: version,
            buildNo: buildNo,
            expectedAndroidModule: project.nativeAndroidModule,
          );
      final updated = project.copyWith(
        bugly: project.bugly.copyWith(
          version: version.trim(),
          buildNo: buildNo.trim(),
        ),
      );
      final projects = await ref
          .read(projectRepositoryProvider)
          .upsert(state.managedProjects, updated);
      state = state.copyWith(
        managedProjects: projects,
        statusMessage: project.isNativeAndroid
            ? '已更新 Android 版本 ${version.trim()}（${buildNo.trim()}）'
            : '版本已更新为 ${version.trim()}+${buildNo.trim()}'
                  '${androidSynchronized ? '，已同步 Android Gradle' : ''}',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> saveBuglyConfig() async {
    final project = _selectedManagedProject;
    if (project == null) return;
    try {
      final projects = await ref
          .read(projectRepositoryProvider)
          .upsert(state.managedProjects, project);
      state = state.copyWith(
        managedProjects: projects,
        statusMessage: 'Bugly 上传配置已保存',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> projectClean() {
    final project = _selectedManagedProject;
    if (project != null && project.isNativeAndroid) {
      return _runProjectCommands(
        [AndroidVariant.clean(project)],
        label: 'Gradle Clean',
        useGradle: true,
      );
    }
    return _runProjectCommand(const ['clean'], label: 'Flutter Clean');
  }

  Future<void> clearProjectBuildDirectory() async {
    final project = _selectedManagedProject;
    if (project == null || !project.pathExists || selectedTaskActive('build')) {
      return;
    }
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在清理 ${project.displayName} 的 build 目录…',
    );
    try {
      final deleted = await ref
          .read(localProjectServiceProvider)
          .clearBuildDirectory(
            project.path,
            expectedBuildDirectory: project.buildDirectory,
          );
      state = state.copyWith(
        statusMessage: deleted ? '已清理项目 build 目录' : '项目中没有 build 目录',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> projectPubGet() =>
      _runProjectCommand(const ['pub', 'get'], label: 'Pub Get');

  Future<void> openProjectDevTools({String? runTaskId}) async {
    if (!_ensureFlutterReady('打开 DevTools')) return;
    final path = state.selectedManagedProjectPath;
    if (path == null || _selectedManagedProject?.pathExists != true) return;
    const label = 'DevTools';
    final taskId = 'devtools:${DateTime.now().microsecondsSinceEpoch}:$path';
    final vmUri =
        state.vmServiceUris?[runTaskId ?? _activeRunTaskForProject(path)];
    _startCommandTask(taskId, path, label);
    state = state.copyWith(statusMessage: '正在浏览器中打开 DevTools…');
    try {
      final arguments = <String>[
        'devtools',
        '--launch-browser',
        '--port=0',
        ?vmUri,
      ];
      final code = await ref
          .read(flutterCommandServiceProvider)
          .runDart(
            taskId: taskId,
            projectPath: path,
            arguments: arguments,
            onOutput: (output) => _appendCommandLog(taskId, output),
          );
      if (code != 0 && !_stoppingCommandTasks.contains(taskId)) {
        throw Exception('$label 启动失败（退出码 $code）');
      }
      state = state.copyWith(statusMessage: '$label 已停止');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      _finishCommandTask(taskId);
    }
  }

  Future<void> runManagedProject() {
    final path = state.selectedManagedProjectPath;
    if (path == null) return Future.value();
    return _runOnDevice(path, state.selectedDeviceId);
  }

  Future<void> _runOnDevice(String path, String? deviceId) {
    final taskId = _runTaskId(path, deviceId);
    if (_activeCommandTasks.containsKey(taskId)) return Future.value();
    final mode =
        ref.read(projectRunModesProvider)[path] ?? ProjectRunMode.debug;
    final project = state.managedProjects
        .where((p) => p.path == path)
        .firstOrNull;
    if (project == null) return Future.value();
    AndroidVariant? variant;
    final List<String> arguments;
    if (project.isNativeAndroid) {
      if (deviceId == null || deviceId.isEmpty) {
        showError('请先选择 Android 设备');
        return Future.value();
      }
      try {
        variant = AndroidVariant.selected(
          project,
          [?project.runFlavor],
          mode.name,
          forRun: true,
        ).single;
        arguments = variant.task(project, ProjectBuildTarget.apk);
      } catch (error) {
        showError(error);
        return Future.value();
      }
    } else {
      final flavors = state.selectedManagedProjectPath == path
          ? state.selectedAndroidFlavors
          : project.selectedFlavors;
      arguments = [
        'run',
        '--${mode.name}',
        if (deviceId != null) ...['-d', deviceId],
        if (flavors.length == 1) ...['--flavor', flavors.single],
      ];
    }
    final deviceName = state.devices
        .where((device) => device['id'] == deviceId)
        .firstOrNull?['name'];
    _clearCommandLogFor(taskId);
    _removeRunMetadata(taskId);
    _activeRunModes[taskId] = mode;
    return _runProjectCommands(
      [arguments],
      label: variant == null
          ? '运行项目 · ${mode == ProjectRunMode.debug ? 'Debug' : 'Release'}'
          : '运行原生安卓 · ${variant.name}',
      useGradle: project.isNativeAndroid,
      runVariant: variant,
      taskKind: 'run',
      projectPath: path,
      runDeviceId: deviceId,
      runDeviceName: deviceName ?? deviceId ?? '自动选择',
    ).whenComplete(() {
      if (!_activeCommandTasks.containsKey(taskId)) {
        _removeRunMetadata(taskId);
      }
    });
  }

  void selectProjectRunMode(ProjectRunMode mode) {
    final path = state.selectedManagedProjectPath;
    if (path == null || selectedTaskActive('run')) return;
    ref.read(projectRunModesProvider.notifier).select(path, mode);
  }

  String? get _selectedRunTaskId {
    final path = state.selectedManagedProjectPath;
    return path == null ? null : _runTaskId(path, state.selectedDeviceId);
  }

  Future<void> stopSelectedRun() async {
    final taskId = _selectedRunTaskId;
    if (taskId != null) await stopProjectCommand(taskId);
  }

  bool _isAndroidProject(String? path) =>
      state.managedProjects.any((p) => p.path == path && p.isNativeAndroid);

  bool get selectedRunSupportsHotActions =>
      _selectedManagedProject?.isNativeAndroid != true &&
      _activeRunModes[_selectedRunTaskId] != ProjectRunMode.release;

  Future<void> hotReloadManagedProject() =>
      _sendRuntimeCommand(_selectedRunTaskId, reload: true);

  Future<void> hotRestartManagedProject() =>
      _sendRuntimeCommand(_selectedRunTaskId, reload: false);

  Future<void> rerunManagedProject() async {
    final path = state.selectedManagedProjectPath;
    if (path != null) await _rerunOnDevice(path, state.selectedDeviceId);
  }

  Future<void> _rerunOnDevice(String path, String? deviceId) async {
    final taskId = _runTaskId(path, deviceId);
    if (state.selectedManagedProjectPath == path &&
        _consoleTabById(taskId) != null) {
      selectConsoleTab(taskId);
    }
    _clearCommandLogFor(taskId);
    if (_activeCommandTasks.containsKey(taskId)) {
      _appendCommandLog(taskId, '\n[正在结束当前进程并重新运行]\n');
      if (_isAndroidProject(path)) {
        await stopProjectCommand(taskId);
      } else {
        await ref.read(flutterCommandServiceProvider).stop(taskId);
      }
      for (var attempt = 0; attempt < 50; attempt++) {
        if (!_activeCommandTasks.containsKey(taskId)) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (_activeCommandTasks.containsKey(taskId)) {
        state = state.copyWith(errorMessage: '当前运行进程未能及时结束，请稍后重试');
        return;
      }
    }
    state = state.copyWith(errorMessage: null, statusMessage: '正在重新运行项目…');
    if (path == state.selectedManagedProjectPath &&
        deviceId == state.selectedDeviceId) {
      await runManagedProject();
    } else {
      await _runOnDevice(path, deviceId);
    }
  }

  Future<void> _sendRuntimeCommand(
    String? taskId, {
    required bool reload,
  }) async {
    if (taskId == null ||
        !_activeCommandTasks.containsKey(taskId) ||
        _stoppingCommandTasks.contains(taskId)) {
      return;
    }
    if (_isAndroidProject(_activeCommandTasks[taskId]?.projectPath)) {
      showStatus('原生安卓项目请使用重新运行');
      return;
    }
    if (_activeRunModes[taskId] == ProjectRunMode.release) {
      showStatus('Release 模式不支持热重载或热重启，请使用重新运行');
      return;
    }
    try {
      if (!reload && _consoleTabById(taskId) != null) selectConsoleTab(taskId);
      _clearCommandLogFor(taskId);
      final service = ref.read(flutterCommandServiceProvider);
      reload
          ? await service.hotReload(taskId)
          : await service.hotRestart(taskId);
      if (!_activeCommandTasks.containsKey(taskId) ||
          _stoppingCommandTasks.contains(taskId)) {
        return;
      }
      final action = reload ? '热重载' : '项目热重启';
      _appendCommandLog(taskId, '\n[$action 已触发]\n');
      state = state.copyWith(statusMessage: '$action 命令已发送');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> buildManagedProject() {
    final project = _selectedManagedProject;
    if (project == null) return Future.value();
    if (project.isNativeAndroid) {
      try {
        final variants = AndroidVariant.selected(
          project,
          state.selectedAndroidFlavors,
          state.projectBuildMode.name,
        );
        final target = state.projectBuildTarget;
        return _runProjectCommands(
          [
            if (state.cleanBeforeBuild) AndroidVariant.clean(project),
            for (final variant in variants) variant.task(project, target),
          ],
          label: variants.length > 1
              ? '批量构建 ${variants.length} 个渠道'
              : '构建 ${target == ProjectBuildTarget.apk ? 'APK' : 'AAB'} · ${variants.single.name}',
          taskKind: 'build',
          useGradle: true,
          buildFlavors: variants
              .map((v) => v.flavor)
              .where((v) => v.isNotEmpty)
              .toList(),
        );
      } catch (error) {
        showError(error);
        return Future.value();
      }
    }
    final target = state.projectBuildTarget.name;
    final isAndroid =
        state.projectBuildTarget == ProjectBuildTarget.apk ||
        state.projectBuildTarget == ProjectBuildTarget.appbundle;
    final flavors = isAndroid && state.selectedAndroidFlavors.isNotEmpty
        ? state.selectedAndroidFlavors.map<String?>((value) => value).toList()
        : <String?>[null];
    final commands = flavors.map((flavor) {
      final arguments = <String>[
        'build',
        target,
        '--${state.projectBuildMode.name}',
      ];
      if (flavor != null) arguments.addAll(['--flavor', flavor]);
      if (state.projectBuildTarget == ProjectBuildTarget.apk) {
        arguments.addAll(['--target-platform', state.androidTargetPlatform]);
      }
      return arguments;
    }).toList();
    if (project.bugly.enabled) {
      final validationError = _validateBuglyBuild(project, flavors);
      if (validationError != null) {
        state = state.copyWith(errorMessage: validationError);
        return Future.value();
      }
    }
    final prefixCount = state.cleanBeforeBuild ? 2 : 0;
    final workflow = <List<String>>[
      if (state.cleanBeforeBuild) ...[
        const ['clean'],
        const ['pub', 'get'],
      ],
      ...commands,
    ];
    return _runProjectCommands(
      workflow,
      label: flavors.length > 1 ? '批量构建 ${flavors.length} 个渠道' : '构建 $target',
      taskKind: 'build',
      afterEach: project.bugly.enabled
          ? (index) async {
              if (index >= prefixCount) {
                await _uploadBuglySymbols(
                  project,
                  flavors[index - prefixCount]!,
                );
              }
            }
          : null,
    );
  }

  Future<void> runCustomBuildWorkflow() async {
    if (!_ensureFlutterReady('运行自定义构建工作流')) return;
    final project = _selectedManagedProject;
    if (project == null ||
        !project.pathExists ||
        selectedTaskActive('workflow')) {
      return;
    }
    try {
      final commands = ref
          .read(customCommandParserProvider)
          .parse(
            project.customCommandCode,
            flavors: state.selectedAndroidFlavors,
            variables: {
              'version': project.bugly.version,
              'buildNo': project.bugly.buildNo,
              'bundleId': project.bugly.bundleId,
              'projectPath': project.path,
              'targetPlatform': state.androidTargetPlatform,
            },
          );
      await _runEditableCommands(project, commands);
    } on FormatException catch (error) {
      state = state.copyWith(errorMessage: error.message);
    }
  }

  Future<void> _runEditableCommands(
    FlutterProject project,
    List<EditableCommand> commands,
  ) async {
    final taskId = _taskId('workflow', project.path);
    if (_activeCommandTasks.containsKey(taskId)) return;
    _clearCommandLogFor(taskId);
    _startCommandTask(taskId, project.path, '自定义构建工作流');
    var stoppedByUser = false;
    final buildStartedAt = DateTime.now();
    try {
      for (var index = 0; index < commands.length; index++) {
        final command = commands[index];
        _updateCommandTaskLabel(
          taskId,
          '自定义工作流（${index + 1}/${commands.length}）',
        );
        final service = ref.read(flutterCommandServiceProvider);
        final distribution = ref.read(distributionServiceProvider);
        final naming =
            command.executable == 'flutter' &&
                BuildArtifactNaming.supportsCommand(command.arguments)
            ? await distribution.buildArtifactNaming(
                project.path,
                command.arguments,
              )
            : null;
        final buildStartedAt = DateTime.now();
        final code = command.executable == 'flutter'
            ? await service.run(
                taskId: taskId,
                projectPath: project.path,
                arguments: command.arguments,
                onOutput: (output) => _appendCommandLog(taskId, output),
              )
            : await service.runExternal(
                taskId: taskId,
                executable: command.executable,
                workingDirectory: project.path,
                arguments: command.arguments,
                displayArguments: _maskSensitiveArguments(command.arguments),
                onOutput: (output) => _appendCommandLog(taskId, output),
              );
        if (_stoppingCommandTasks.contains(taskId)) {
          stoppedByUser = true;
          state = state.copyWith(statusMessage: '自定义构建工作流已停止');
          break;
        }
        if (code != 0 && !_stoppingCommandTasks.contains(taskId)) {
          throw Exception('${command.executable} 执行失败（退出码 $code）');
        }
        if (naming != null) {
          await _publishVersionedArtifacts(
            taskId,
            project.path,
            naming,
            buildStartedAt,
          );
        }
        _appendCommandLog(taskId, '\n${List.filled(72, '─').join()}\n\n');
      }
      if (!stoppedByUser) {
        state = state.copyWith(statusMessage: '自定义构建工作流完成');
        if (commands.any(
          (command) =>
              command.executable == 'flutter' &&
              command.arguments.isNotEmpty &&
              command.arguments.first == 'build',
        )) {
          await _notifyBuildCompleted(project, buildStartedAt);
        }
      }
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      _finishCommandTask(taskId);
    }
  }

  List<String> _maskSensitiveArguments(List<String> arguments) {
    final masked = [...arguments];
    final index = masked.indexOf('-appkey');
    if (index >= 0 && index + 1 < masked.length) masked[index + 1] = '********';
    return masked;
  }

  Future<void> _runProjectCommand(
    List<String> arguments, {
    required String label,
    String taskKind = 'operation',
  }) => _runProjectCommands([arguments], label: label, taskKind: taskKind);

  Future<ProjectDependencySnapshot> updateProjectDependencies(
    ProjectDependencySnapshot snapshot, {
    required List<ProjectDependency> additions,
    required Set<String> removals,
  }) async {
    final path = snapshot.projectPath;
    if (_activeCommandTasks.entries.any(
      (entry) =>
          entry.value.projectPath == path && !entry.key.startsWith('run::'),
    )) {
      throw StateError('该项目有命令正在执行，请等待完成后再保存依赖');
    }
    ProjectDependencySnapshot? saved;
    try {
      await _runProjectCommands(
        const [
          ['pub', 'get'],
        ],
        label: '依赖管理 · Pub Get',
        projectPath: path,
        rethrowErrors: true,
        beforeRun: () async {
          saved = await ref
              .read(projectDependencyServiceProvider)
              .save(snapshot, additions: additions, removals: removals);
        },
      );
      return saved!;
    } catch (error) {
      if (saved != null) throw DependencySyncException(saved!, _message(error));
      rethrow;
    }
  }

  Future<void> stopDependencySync(String projectPath) async {
    final taskId = _taskId('operation', projectPath);
    if (_activeCommandTasks.containsKey(taskId)) {
      await stopProjectCommand(taskId);
    }
  }

  Future<void> _publishVersionedArtifacts(
    String taskId,
    String projectPath,
    BuildArtifactNaming naming,
    DateTime startedAt,
  ) async {
    final paths = await ref
        .read(distributionServiceProvider)
        .publishBuildArtifacts(projectPath, naming, startedAt);
    for (final path in paths) {
      _appendCommandLog(taskId, '\n[版本化分发包] $path\n');
    }
    if (paths.isEmpty) {
      _appendCommandLog(taskId, '\n[未找到本次构建的最终安装包，未重命名旧产物]\n');
    }
  }

  Future<void> _runProjectCommands(
    List<List<String>> commands, {
    required String label,
    String taskKind = 'operation',
    Future<void> Function(int index)? afterEach,
    String? projectPath,
    Future<void> Function()? beforeRun,
    bool rethrowErrors = false,
    String? runDeviceId,
    String? runDeviceName,
    bool useGradle = false,
    AndroidVariant? runVariant,
    List<String>? buildFlavors,
  }) async {
    final path = projectPath ?? state.selectedManagedProjectPath;
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (!useGradle && !_ensureFlutterReady(label, project: project)) {
      if (rethrowErrors) {
        throw StateError(state.errorMessage ?? 'Flutter 环境未就绪');
      }
      return;
    }
    if (path == null || project == null || !project.pathExists) {
      if (rethrowErrors) throw StateError('项目不存在或未加入项目管理');
      return;
    }
    final taskId = taskKind == 'run'
        ? _runTaskId(path, runDeviceId)
        : _taskId(taskKind, path);
    if (_activeCommandTasks.containsKey(taskId)) {
      if (rethrowErrors) throw StateError('该项目有命令正在执行');
      return;
    }
    if (taskKind == 'build') _clearCommandLogFor(taskId);
    final commandPrefix = useGradle
        ? NativeAndroidService.wrapper
        : 'fvm flutter';
    final buildSession = taskKind == 'build'
        ? BuildSession(
            id: 'build-${DateTime.now().microsecondsSinceEpoch}',
            projectPath: path,
            taskId: taskId,
            label: label,
            commands: commands
                .map((arguments) => '$commandPrefix ${arguments.join(' ')}')
                .toList(growable: false),
            target: state.projectBuildTarget.name,
            mode: state.projectBuildMode.name,
            flavors: buildFlavors ?? [...state.selectedAndroidFlavors],
            startedAt: DateTime.now(),
            flutterVersion: useGradle
                ? null
                : project.fvmVersion ?? state.globalVersion,
            status: BuildSessionStatus.running,
          )
        : null;
    final previousConsoleTab = state.selectedConsoleTabId;
    final previousConsoleLog = state.commandLog;
    _startCommandTask(
      taskId,
      path,
      label,
      deviceId: runDeviceId,
      deviceName: runDeviceName,
    );
    if (projectPath != null && state.selectedManagedProjectPath != path) {
      state = state.copyWith(
        selectedConsoleTabId: previousConsoleTab,
        commandLog: previousConsoleLog,
      );
    }
    var stoppedByUser = false;
    var failed = false;
    int? lastExitCode;
    try {
      // 先注册任务再异步写历史，避免快速连点时重复启动同一批渠道。
      if (buildSession != null) {
        try {
          await ref
              .read(buildHistoryRepositoryProvider)
              .startSession(buildSession);
        } catch (error) {
          _appendCommandLog(taskId, '\n[构建历史记录启动失败：${_message(error)}]\n');
        }
      }
      if (beforeRun != null) await beforeRun();
      for (var index = 0; index < commands.length; index++) {
        if (_stoppingCommandTasks.contains(taskId)) {
          stoppedByUser = true;
          break;
        }
        _updateCommandTaskLabel(
          taskId,
          commands.length == 1
              ? label
              : '$label（${index + 1}/${commands.length}）',
        );
        final naming = BuildArtifactNaming.supportsCommand(commands[index])
            ? await ref
                  .read(distributionServiceProvider)
                  .buildArtifactNaming(path, commands[index])
            : null;
        final buildStartedAt = DateTime.now();
        void writeOutput(String output) => _appendCommandLog(taskId, output);
        final code = useGradle
            ? await ref
                  .read(nativeAndroidServiceProvider)
                  .run(
                    project: project,
                    taskId: taskId,
                    arguments: commands[index],
                    runVariant: runVariant,
                    deviceId: runDeviceId,
                    stopped: () => _stoppingCommandTasks.contains(taskId),
                    onOutput: writeOutput,
                  )
            : await ref
                  .read(flutterCommandServiceProvider)
                  .run(
                    taskId: taskId,
                    projectPath: path,
                    arguments: commands[index],
                    onOutput: writeOutput,
                  );
        lastExitCode = code;
        if (_stoppingCommandTasks.contains(taskId)) {
          stoppedByUser = true;
          state = state.copyWith(statusMessage: '$label 已停止');
          break;
        }
        if (code != 0 && !_stoppingCommandTasks.contains(taskId)) {
          throw Exception(_commandFailureMessage(label, path, code));
        }
        if (naming != null) {
          await _publishVersionedArtifacts(
            taskId,
            path,
            naming,
            buildStartedAt,
          );
        }
        if (afterEach != null) await afterEach(index);
        if (index < commands.length - 1) {
          _appendCommandLog(taskId, '\n${List.filled(72, '─').join()}\n\n');
        }
      }
      if (stoppedByUser && rethrowErrors) throw StateError('$label 已停止');
      if (!stoppedByUser) {
        state = state.copyWith(statusMessage: '$label 完成');
        if (buildSession != null) {
          await _notifyBuildCompleted(project, buildSession.startedAt);
        }
      }
    } catch (error) {
      if (useGradle && _stoppingCommandTasks.contains(taskId)) {
        stoppedByUser = true;
        state = state.copyWith(statusMessage: '$label 已停止');
        return;
      }
      if (useGradle) _appendCommandLog(taskId, '\n[${_message(error)}]\n');
      failed = true;
      state = state.copyWith(errorMessage: _message(error));
      if (rethrowErrors) rethrow;
    } finally {
      if (buildSession != null) {
        await _completeBuildSession(
          buildSession,
          stoppedByUser: stoppedByUser,
          failed: failed,
          exitCode: lastExitCode,
        );
      }
      _finishCommandTask(taskId);
    }
  }

  Future<void> _notifyBuildCompleted(
    FlutterProject project,
    DateTime startedAt,
  ) async {
    try {
      final artifacts = await ref
          .read(distributionServiceProvider)
          .scanArtifacts(project.path);
      final fresh = artifacts
          .where(
            (artifact) => !artifact.modified.isBefore(
              startedAt.subtract(const Duration(seconds: 2)),
            ),
          )
          .toList();
      // Prefer the common parent of this batch's outputs; never use the
      // currently selected project, which may change during an async build.
      var directory = fresh.isEmpty
          ? Directory(project.buildDirectory)
          : File(fresh.first.path).parent;
      for (final artifact in fresh.skip(1)) {
        final parent = File(artifact.path).parent.absolute.path;
        while (parent != directory.absolute.path &&
            !parent.startsWith(
              '${directory.absolute.path}${Platform.pathSeparator}',
            )) {
          if (directory.parent.path == directory.path) break;
          directory = directory.parent;
        }
      }
      if (!await directory.exists()) directory = Directory(project.path);
      final delivered = await ref
          .read(buildNotificationServiceProvider)
          .completed(
            projectName: project.displayName,
            directory: directory.absolute.path,
          );
      if (!delivered && Platform.isMacOS) {
        _appendCommandLog(
          _taskId('build', project.path),
          '\n[未发送构建通知：请在系统设置中允许 Flutter Manager 发送通知]\n',
        );
      }
    } catch (error) {
      // Build results remain successful if notification/scanning is unavailable.
      _appendCommandLog(
        _taskId('build', project.path),
        '\n[构建通知不可用：${_message(error)}]\n',
      );
    }
  }

  Future<void> _completeBuildSession(
    BuildSession session, {
    required bool stoppedByUser,
    required bool failed,
    required int? exitCode,
  }) async {
    try {
      final status = stoppedByUser
          ? BuildSessionStatus.stopped
          : failed
          ? BuildSessionStatus.failed
          : BuildSessionStatus.success;
      final artifacts = status == BuildSessionStatus.success
          ? await ref
                .read(distributionServiceProvider)
                .scanArtifacts(session.projectPath)
          : const <DistributionArtifact>[];
      final earliestModified = session.startedAt.subtract(
        const Duration(seconds: 2),
      );
      final records = artifacts
          .where((artifact) => !artifact.modified.isBefore(earliestModified))
          .toList()
          .asMap()
          .entries
          .map(
            (entry) => BuildArtifactRecord(
              id: '${session.id}-artifact-${entry.key}',
              buildSessionId: session.id,
              projectPath: session.projectPath,
              path: entry.value.path,
              name: entry.value.name,
              type: entry.value.type.name,
              platform: entry.value.platformLabel,
              size: entry.value.size,
              modified: entry.value.modified,
              source: 'build',
              fingerprint:
                  '${entry.value.path}|${entry.value.size}|'
                  '${entry.value.modified.millisecondsSinceEpoch}',
            ),
          )
          .toList(growable: false);
      await ref
          .read(buildHistoryRepositoryProvider)
          .completeSession(
            sessionId: session.id,
            status: status,
            finishedAt: DateTime.now(),
            exitCode: exitCode,
            artifacts: records,
          );
      if (status == BuildSessionStatus.success) {
        _appendCommandLog(
          session.taskId,
          '\n[已记录构建历史，关联 ${records.length} 个新产物]\n',
        );
      }
    } catch (error) {
      _appendCommandLog(session.taskId, '\n[保存构建历史失败：${_message(error)}]\n');
    }
  }

  bool _ensureFvmReady(String action) {
    if (state.fvmInstalled) return true;
    state = state.copyWith(
      errorMessage: '未检测到 FVM，$action 需要先安装或选择本地 FVM。请点击“环境诊断”完成配置。',
    );
    return false;
  }

  bool _ensureFlutterReady(String action, {FlutterProject? project}) {
    if ((project ?? _selectedManagedProject)?.isNativeAndroid == true) {
      showError('原生安卓项目不支持 $action');
      return false;
    }
    if (!_ensureFvmReady(action)) return false;
    if (state.installed.isEmpty) {
      state = state.copyWith(
        errorMessage: '尚未安装 Flutter SDK，$action 无法执行。请点击“环境诊断”安装推荐版本。',
      );
      return false;
    }
    final requiredVersion = (project ?? _selectedManagedProject)?.fvmVersion
        ?.trim();
    if (requiredVersion != null &&
        requiredVersion.isNotEmpty &&
        !state.installed.any(
          (sdk) =>
              sdk.name == requiredVersion ||
              sdk.flutterVersion == requiredVersion,
        )) {
      state = state.copyWith(
        errorMessage: '当前项目需要 Flutter $requiredVersion，但该版本尚未安装。请点击“环境诊断”完成安装。',
      );
      return false;
    }
    return true;
  }

  void _appendCommandLog(String tabId, String output) {
    if (_closedConsoleTabIds.contains(tabId)) return;
    final trimmed = _commandLogs.append(tabId, output);
    final tab = _consoleTabById(tabId);
    if (tab != null) {
      _bumpMcpRuntimeCursor(tab.projectPath, logReset: trimmed);
    }
    // 主窗口只显示选中标签的内容，其它标签只写缓冲/独立窗口。
    if (state.selectedConsoleTabId == tabId) {
      state = state.copyWith(commandLog: _commandLogs.logFor(tabId));
    }
    final tail = _commandLogs.tailFor(tabId);
    if (tab != null &&
        tab.id.startsWith('run::') &&
        !_isAndroidProject(tab.projectPath)) {
      _updateRunDeviceName(tab, tail);
      _parseVmServiceUri(tab.id, tail);
    }
    _syncConsoleWindow(tabId);
  }

  ConsoleTabInfo? _consoleTabById(String tabId) {
    for (final tab in state.consoleTabs) {
      if (tab.id == tabId) return tab;
    }
    return null;
  }

  String _tabIdForProjectFallback(String projectPath) {
    final selected = state.selectedConsoleTabId;
    final selectedTab = selected == null ? null : _consoleTabById(selected);
    if (selectedTab != null && selectedTab.projectPath == projectPath) {
      return selectedTab.id;
    }
    final tab = state.consoleTabs
        .where((item) => item.projectPath == projectPath)
        .lastOrNull;
    return tab?.id ?? _taskId('run', projectPath);
  }

  void selectConsoleTab(String tabId) {
    final tab = _consoleTabById(tabId);
    if (tab == null) return;
    final project = state.managedProjects
        .where((item) => item.path == tab.projectPath)
        .firstOrNull;
    final projectChanged =
        project != null && state.selectedManagedProjectPath != tab.projectPath;
    state = state.copyWith(
      selectedManagedProjectPath: projectChanged
          ? tab.projectPath
          : state.selectedManagedProjectPath,
      selectedDeviceId: projectChanged
          ? _availableProjectDevice(project)
          : state.selectedDeviceId,
      selectedAndroidFlavors: projectChanged
          ? project.selectedFlavors
          : state.selectedAndroidFlavors,
      projectBuildTarget: projectChanged
          ? project.lastBuildTarget
          : state.projectBuildTarget,
      projectBuildMode: projectChanged
          ? project.lastBuildMode
          : state.projectBuildMode,
      cleanBeforeBuild: projectChanged
          ? project.cleanBeforeBuild
          : state.cleanBeforeBuild,
      androidTargetPlatform: projectChanged
          ? project.androidTargetPlatform
          : state.androidTargetPlatform,
      commandRunning: projectChanged
          ? _hasActiveTasks(tab.projectPath)
          : state.commandRunning,
      activeCommand: projectChanged
          ? _activeLabels(tab.projectPath)
          : state.activeCommand,
      selectedConsoleTabId: tabId,
      commandLog: _commandLogs.logFor(tabId),
    );
    if (projectChanged) {
      _publishStatusMenu();
      _syncDeviceSource();
    }
  }

  Future<void> closeConsoleTab(String tabId) async {
    final tab = _consoleTabById(tabId);
    if (tab == null || !_closingConsoleTabIds.add(tabId)) return;
    try {
      if (tab.running) {
        await stopProjectCommand(tabId);
        await waitForProjectCommandExit(tabId);
      }
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
      return;
    } finally {
      _closingConsoleTabIds.remove(tabId);
    }
    if (_consoleTabById(tabId) != null) _removeConsoleTabs({tabId});
  }

  void clearStoppedConsoleTabs() {
    final stoppedIds = {
      for (final tab in state.consoleTabs)
        if (!tab.running &&
            !_activeCommandTasks.containsKey(tab.id) &&
            !_closingConsoleTabIds.contains(tab.id))
          tab.id,
    };
    if (stoppedIds.isNotEmpty) _removeConsoleTabs(stoppedIds);
  }

  void _removeConsoleTabs(Set<String> tabIds) {
    final selected = state.selectedConsoleTabId;
    final selectionRemoved = tabIds.contains(selected);
    final tabs = <ConsoleTabInfo>[];
    var replacementIndex = 0;
    for (final tab in state.consoleTabs) {
      if (tabIds.contains(tab.id)) {
        _closedConsoleTabIds.add(tab.id);
        _commandLogs.remove(tab.id);
        _bumpMcpRuntimeCursor(tab.projectPath, logReset: true);
        _removeRunMetadata(tab.id);
        unawaited(ConsoleWindowService.instance.close(tab.id));
      } else {
        tabs.add(tab);
      }
      if (tab.id == selected) replacementIndex = tabs.length;
    }
    final nextSelected = selectionRemoved && tabs.isNotEmpty
        ? tabs[replacementIndex.clamp(0, tabs.length - 1)].id
        : null;
    state = state.copyWith(
      consoleTabs: tabs,
      selectedConsoleTabId: selectionRemoved ? null : selected,
      commandLog: selectionRemoved ? '' : state.commandLog,
    );
    if (nextSelected != null) selectConsoleTab(nextSelected);
  }

  Future<void> openConsoleTabWindow(String tabId) async {
    final tab = _consoleTabById(tabId);
    if (tab == null) return;
    try {
      await ConsoleWindowService.instance.openOrFocus(
        windowKey: tabId,
        projectPath: tab.projectPath,
        projectTitle: _consoleWindowTitle(tab),
        commandLog: _commandLogs.logFor(tabId),
        tasks: _serializedTasks(
          tab.projectPath,
          onlyTaskId: tab.id.startsWith('run::') ? tab.id : null,
        ),
        showQuickCommands: state.showConsoleQuickCommands,
        consoleMode: _consoleMode(tab),
        buildTarget: _projectBuildTarget(tab.projectPath),
      );
      _syncConsoleWindow(tabId);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  void _ensureConsoleTab({
    required String tabId,
    required String projectPath,
    required String title,
    required String kind,
    String? deviceId,
    String? deviceName,
  }) {
    _closedConsoleTabIds.remove(tabId);
    final existing = state.consoleTabs;
    final index = existing.indexWhere((item) => item.id == tabId);
    final tab = ConsoleTabInfo(
      id: tabId,
      projectPath: projectPath,
      title: title,
      kind: kind,
      deviceId: deviceId,
      deviceName: deviceName,
      running: true,
    );
    final tabs = [...existing];
    if (index >= 0) {
      tabs[index] = tab;
    } else {
      tabs.add(tab);
    }
    state = state.copyWith(consoleTabs: tabs, selectedConsoleTabId: tabId);
  }

  void _setConsoleTabRunning(String tabId, bool running) {
    final tabs = state.consoleTabs
        .map((tab) => tab.id == tabId ? tab.copyWith(running: running) : tab)
        .toList(growable: false);
    state = state.copyWith(consoleTabs: tabs);
  }

  String _commandFailureMessage(String label, String projectPath, int code) {
    final tail = _commandLogs
        .logFor(_tabIdForProjectFallback(projectPath))
        .toLowerCase();
    if (tail.contains('tls error') ||
        tail.contains('certificate') && tail.contains('pub.dev') ||
        tail.contains('failed to update packages') &&
            tail.contains('pub.dev')) {
      return '$label 失败（退出码 $code）：访问 pub.dev 出现 TLS/证书错误。'
          '请在“环境配置”里切换到国内镜像，或检查 Windows 证书、代理和系统时间后重试。';
    }
    return '$label 失败（退出码 $code）';
  }

  String _projectTitle(String projectPath) =>
      state.managedProjects
          .where((project) => project.path == projectPath)
          .firstOrNull
          ?.displayName ??
      '控制台';

  String _consoleWindowTitle(ConsoleTabInfo tab) => [
    _projectTitle(tab.projectPath),
    tab.deviceName,
    tab.title,
  ].nonNulls.join(' · ');

  String _consoleMode(ConsoleTabInfo tab) {
    if (_isAndroidProject(tab.projectPath)) {
      return tab.kind == 'build' ? 'androidBuild' : 'androidRun';
    }
    return tab.id.startsWith('run::')
        ? 'run'
        : _consoleModes[tab.projectPath] ?? 'run';
  }

  List<Map<String, String>> _serializedTasks(
    String projectPath, {
    String? onlyTaskId,
  }) => _tasksForProject(projectPath)
      .where((task) => onlyTaskId == null || task.id == onlyTaskId)
      .map(
        (task) => {
          'id': task.id,
          'label': task.label,
          'supportsHotActions':
              '${!_isAndroidProject(projectPath) && _activeRunModes[task.id] != ProjectRunMode.release}',
        },
      )
      .toList(growable: false);

  String _projectBuildTarget(String projectPath) {
    if (state.selectedManagedProjectPath == projectPath) {
      return state.projectBuildTarget.name;
    }
    return state.managedProjects
            .where((project) => project.path == projectPath)
            .firstOrNull
            ?.lastBuildTarget
            .name ??
        ProjectBuildTarget.apk.name;
  }

  void _syncConsoleWindow(String tabId) {
    if (!ConsoleWindowService.instance.isTracking(tabId)) return;
    final tab = _consoleTabById(tabId);
    if (tab == null) return;
    unawaited(
      ConsoleWindowService.instance.sync(
        windowKey: tabId,
        projectPath: tab.projectPath,
        projectTitle: _consoleWindowTitle(tab),
        commandLog: _commandLogs.logFor(tabId),
        tasks: _serializedTasks(
          tab.projectPath,
          onlyTaskId: tab.id.startsWith('run::') ? tab.id : null,
        ),
        showQuickCommands: state.showConsoleQuickCommands,
        consoleMode: _consoleMode(tab),
        buildTarget: _projectBuildTarget(tab.projectPath),
      ),
    );
  }

  Future<void> _openConsoleWindow(String projectPath) async {
    await openConsoleTabWindow(_tabIdForProjectFallback(projectPath));
  }

  Future<void> openSelectedProjectConsole() async {
    final tabId = state.selectedConsoleTabId;
    if (tabId != null) {
      await openConsoleTabWindow(tabId);
      return;
    }
    final path = state.selectedManagedProjectPath;
    if (path != null) await _openConsoleWindow(path);
  }

  Future<void> _runProjectActionFromConsole(
    String projectPath,
    String action, {
    String? tabId,
  }) async {
    if (state.selectedManagedProjectPath != projectPath) {
      await selectManagedProject(projectPath);
    }
    final runTab = tabId != null && tabId.startsWith('run::')
        ? _consoleTabById(tabId)
        : null;
    final Future<void>? command = switch (action) {
      'run' =>
        runTab == null
            ? runManagedProject()
            : _runOnDevice(projectPath, runTab.deviceId),
      'hotReload' => _sendRuntimeCommand(
        runTab?.id ?? _activeRunTaskForProject(projectPath),
        reload: true,
      ),
      'hotRestart' => _sendRuntimeCommand(
        runTab?.id ?? _activeRunTaskForProject(projectPath),
        reload: false,
      ),
      'rerun' =>
        runTab == null
            ? rerunManagedProject()
            : _rerunOnDevice(projectPath, runTab.deviceId),
      'stopRun' => stopSelectedRun(),
      'pubGet' => projectPubGet(),
      'clean' => projectClean(),
      'devtools' => openProjectDevTools(runTaskId: runTab?.id),
      'openBuildOutput' => openBuildOutput(),
      'openApkOutput' => openProjectApkFolder(),
      'packageWindowsInstaller' => packageWindowsInstaller(),
      _ => null,
    };
    if (command != null) unawaited(command);
  }

  Future<void> setAutoOpenConsoleWindow(bool enabled) async {
    await ref
        .read(pubEnvironmentServiceProvider)
        .setAutoOpenConsoleWindow(enabled);
    state = state.copyWith(autoOpenConsoleWindow: enabled);
  }

  Future<void> setShowMainWindowConsole(bool enabled) async {
    await ref
        .read(pubEnvironmentServiceProvider)
        .setShowMainWindowConsole(enabled);
    state = state.copyWith(showMainWindowConsole: enabled);
  }

  Future<void> setShowConsoleQuickCommands(bool enabled) async {
    await ref
        .read(pubEnvironmentServiceProvider)
        .setShowConsoleQuickCommands(enabled);
    state = state.copyWith(showConsoleQuickCommands: enabled);
    for (final project in state.managedProjects) {
      _syncConsoleWindow(project.path);
    }
  }

  Future<void> setBuildOpensConsoleWindow(bool enabled) async {
    await ref
        .read(pubEnvironmentServiceProvider)
        .setBuildOpensConsoleWindow(enabled);
    state = state.copyWith(
      buildOpensConsoleWindow: enabled,
      buildConsoleVisible: enabled ? false : state.buildConsoleVisible,
    );
    if (enabled) _mainBuildConsoleProjectPath = null;
  }

  Future<void> setMcpServerEnabled(bool enabled) async {
    await ref.read(pubEnvironmentServiceProvider).setMcpServerEnabled(enabled);
    state = state.copyWith(mcpServerEnabled: enabled);
    await _syncMcpControlServer();
  }

  Future<void> setMcpServerPort(int port) async {
    final normalized = port.clamp(1024, 65535);
    await ref.read(pubEnvironmentServiceProvider).setMcpServerPort(normalized);
    state = state.copyWith(mcpServerPort: normalized);
    await _syncMcpControlServer();
  }

  Future<void> resetMcpServerToken() async {
    final environment = ref.read(pubEnvironmentServiceProvider);
    await environment.resetMcpServerToken();
    state = state.copyWith(mcpServerToken: environment.mcpServerToken);
    await _syncMcpControlServer();
  }

  Future<void> exportMcpSkill() async {
    try {
      final source = _mcpSkillDirectory();
      if (source == null) {
        throw Exception('未找到项目内 Skill：codex_skills/flutter-manager-mcp');
      }
      final downloads = _downloadsDirectory();
      await downloads.create(recursive: true);
      final outputPath =
          '${downloads.path}${Platform.pathSeparator}flutter-manager-mcp-skill.zip';
      final output = File(outputPath);
      if (await output.exists()) await output.delete();
      final encoder = ZipFileEncoder();
      encoder.create(outputPath);
      encoder.addDirectory(source, includeDirName: true);
      encoder.close();
      await ref.read(localProjectServiceProvider).revealFile(outputPath);
      state = state.copyWith(statusMessage: 'MCP Skill 已导出：$outputPath');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Directory? _mcpSkillDirectory() {
    final candidates = <Directory>[
      Directory(
        '${Directory.current.path}${Platform.pathSeparator}codex_skills'
        '${Platform.pathSeparator}flutter-manager-mcp',
      ),
      Directory(
        '${File(Platform.resolvedExecutable).parent.path}'
        '${Platform.pathSeparator}codex_skills'
        '${Platform.pathSeparator}flutter-manager-mcp',
      ),
      Directory(
        '${File(Platform.resolvedExecutable).parent.parent.path}'
        '${Platform.pathSeparator}codex_skills'
        '${Platform.pathSeparator}flutter-manager-mcp',
      ),
    ];
    return candidates.where((directory) => directory.existsSync()).firstOrNull;
  }

  Directory _downloadsDirectory() {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty) {
      return Directory('$home${Platform.pathSeparator}Downloads');
    }
    return Directory.current;
  }

  Future<bool> ensureMcpServerRunning() async {
    if (!state.mcpServerEnabled) {
      await setMcpServerEnabled(true);
    } else {
      await _syncMcpControlServer();
    }
    final runtime = ref.read(mcpServerRuntimeProvider);
    return runtime.running &&
        runtime.port == state.mcpServerPort &&
        runtime.error == null;
  }

  Future<void> retryMcpServer() => _syncMcpControlServer();

  Future<void> _syncMcpControlServer() {
    final result = _mcpSyncOperations.then((_) => _applyMcpControlServer());
    _mcpSyncOperations = result.then((_) {}, onError: (Object error) {});
    return result;
  }

  Future<void> _applyMcpControlServer() async {
    if (!ref.mounted) return;
    final runtime = ref.read(mcpServerRuntimeProvider.notifier);
    final server = _mcpControlServer;
    if (!state.mcpServerEnabled) {
      await server.stop();
      if (ref.mounted) runtime.update(const McpServerRuntime());
      return;
    }
    final port = state.mcpServerPort;
    runtime.update(
      McpServerRuntime(
        starting: true,
        running: server.isRunning,
        port: server.activePort,
      ),
    );
    try {
      await server.start(
        port: port,
        token: state.mcpServerToken,
        onToolCall: _handleMcpToolCall,
      );
      if (!ref.mounted) return;
      runtime.update(McpServerRuntime(running: true, port: server.activePort));
      state = state.copyWith(
        statusMessage: 'MCP 控制接口已启动：127.0.0.1:$port',
        errorMessage: state.errorMessage?.startsWith('MCP 控制接口') == true
            ? null
            : state.errorMessage,
      );
    } catch (error) {
      if (!ref.mounted) return;
      final message = McpControlServer.describeStartFailure(error, port);
      runtime.update(
        McpServerRuntime(
          running: server.isRunning,
          port: server.activePort,
          error: message,
        ),
      );
      state = state.copyWith(errorMessage: 'MCP 控制接口：$message');
    }
  }

  final _mcpOperations = McpOperations();

  String _mcpRequired(Map<String, dynamic> args, String key) {
    final value = args[key];
    if (value is! String || value.trim().isEmpty) {
      throw ArgumentError('缺少参数：$key');
    }
    return value;
  }

  T _mcpEnum<T extends Enum>(List<T> values, Object? value, String key) =>
      values.where((v) => v.name == value).firstOrNull ??
      (throw ArgumentError('无效 $key：$value'));

  Map<String, dynamic> _mcpMap(Object? value) =>
      value == null ? {} : (value as Map).cast<String, dynamic>();

  final _mcpSecretValues = <String>{};
  void _mcpRememberSecrets(Object? value, [String key = '']) {
    if (value is Map) {
      value.forEach((k, v) => _mcpRememberSecrets(v, k.toString()));
    } else if (RegExp(
          'token|password|apiKey|appKey',
          caseSensitive: false,
        ).hasMatch(key) &&
        value is String &&
        value.isNotEmpty) {
      _mcpSecretValues.add(value);
    }
  }

  String _mcpSafeError(Object error) {
    if (!ref.mounted) return '应用会话已结束';
    for (final project in state.managedProjects) {
      _mcpRememberSecrets(project.toMap());
    }
    final environment = ref.read(pubEnvironmentServiceProvider);
    _mcpSecretValues.addAll(
      [
        environment.globalPgyerApiKey,
        environment.globalFirApiToken,
        state.mcpServerToken,
      ].where((s) => s.isNotEmpty),
    );
    var result = _message(error);
    for (final secret in _mcpSecretValues) {
      result = result.replaceAll(secret, '[redacted]');
    }
    return result;
  }

  Object? _mcpRedact(Object? value) {
    if (value is Map) {
      return value.map(
        (key, v) => MapEntry(
          key.toString(),
          RegExp(
                'token|password|apiKey|appKey',
                caseSensitive: false,
              ).hasMatch(key.toString())
              ? (v is String && v.isNotEmpty ? '[configured]' : '')
              : _mcpRedact(v),
        ),
      );
    }
    if (value is List) return value.map(_mcpRedact).toList();
    if (value is String) {
      var text = value;
      for (final secret in _mcpSecretValues) {
        text = text.replaceAll(secret, '[redacted]');
      }
      return text;
    }
    return value;
  }

  Map<String, dynamic> _mcpProgress() => {
    'statusMessage': _mcpRedact(state.statusMessage),
    'pgyer': {
      'progress': state.pgyerUploadProgress,
      'phase': state.pgyerUploadPhase,
      'url': state.pgyerUploadResult,
    },
    'fir': {
      'progress': state.firUploadProgress,
      'phase': state.firUploadPhase,
      'url': state.firUploadResult,
    },
    'downloadProgress': state.downloadProgress,
  };

  Future<Map<String, dynamic>> _handleExtendedMcp(
    String tool,
    Map<String, dynamic> args,
  ) async {
    if (tool == 'sdk_action' && args['action'] == 'cancel_download') {
      cancelDownload();
      _mcpOperations.requestCancellation('sdk_action', null);
      return {'cancelRequested': true};
    }
    _mcpRememberSecrets(args);
    for (final project in state.managedProjects) {
      _mcpRememberSecrets(project.toMap());
    }
    if (tool == 'get_capabilities') {
      return {
        'apiVersion': 2,
        'platform': Platform.operatingSystem,
        'commands': [
          ...mcpExtendedCommands,
          'list_projects',
          'get_current_project',
          'select_project',
          'list_devices',
          'pub_get',
          'clean',
          'devtools',
          'hot_reload',
          'hot_restart',
          'list_running_projects',
          'wait_for_runtime_change',
          'build',
          'run',
          'rerun',
          'stop',
          'read_console',
          'get_runtime_status',
        ],
        'packaging': {'macos': Platform.isMacOS, 'windows': Platform.isWindows},
      };
    }
    if (tool == 'get_operation') {
      final job = _mcpOperations.get(_mcpRequired(args, 'operationId'));
      return {
        ...job,
        if (job['status'] == 'running') 'progress': _mcpProgress(),
      };
    }
    if (tool == 'list_operations') return {'operations': _mcpOperations.list()};
    if (tool == 'get_environment') {
      return {
        'fvmInstalled': state.fvmInstalled,
        'fvmVersion': state.fvmVersion,
        'globalVersion': state.globalVersion,
        'mirrorId': state.mirrorId,
        'settings': {
          'autoOpenConsoleWindow': state.autoOpenConsoleWindow,
          'showMainWindowConsole': state.showMainWindowConsole,
          'showConsoleQuickCommands': state.showConsoleQuickCommands,
          'buildOpensConsoleWindow': state.buildOpensConsoleWindow,
        },
        'installed': state.installed
            .map(
              (s) => {
                'name': s.name,
                'flutterVersion': s.flutterVersion,
                'directory': s.directory,
              },
            )
            .toList(),
        'releases': state.releases.map((r) => {'version': r.version}).toList(),
      };
    }
    if (tool == 'list_android_devices') {
      final devices = await ref.read(apkInstallServiceProvider).listDevices();
      return {
        'devices': devices
            .map((d) => {'id': d.id, 'status': d.status, 'model': d.model})
            .toList(),
      };
    }
    if (tool == 'get_project_config' ||
        tool == 'scan_artifacts' ||
        tool == 'build_history') {
      final path = await _mcpProjectPath(args);
      final project = state.managedProjects.firstWhere((p) => p.path == path);
      if (tool == 'get_project_config') {
        return {
          'project': _mcpRedact({
            ...project.toMap(),
            'customCommandCode': project.customCommandCode.isEmpty
                ? ''
                : '[configured]',
          }),
        };
      }
      if (tool == 'scan_artifacts') {
        final artifacts = await ref
            .read(distributionServiceProvider)
            .scanArtifacts(path);
        return {
          'artifacts': artifacts
              .map(
                (a) => {
                  'path': a.path,
                  'name': a.name,
                  'type': a.type.name,
                  'size': a.size,
                  'modified': a.modified.toIso8601String(),
                },
              )
              .toList(),
        };
      }
      final history = await ref.read(buildHistoryRepositoryProvider).load();
      return {
        'sessions': history
            .sessionsForProject(path)
            .map((s) => _mcpRedact(s.toMap()))
            .toList(),
        'artifacts': history.artifacts
            .where((a) => a.projectPath == path)
            .map((a) => a.toMap())
            .toList(),
      };
    }
    if (state.loading ||
        _activeCommandTasks.keys.any((id) => !id.startsWith('run::'))) {
      throw StateError('已有构建或维护任务执行中，请等待完成');
    }
    final projectPath =
        args['projectPath'] as String? ?? state.selectedManagedProjectPath;
    return _mcpOperations.start(tool, projectPath, () async {
      state = state.copyWith(errorMessage: null);
      final result = await _executeExtendedMcp(tool, args);
      if (state.errorMessage != null) {
        throw StateError(_mcpSafeError(state.errorMessage!));
      }
      return (_mcpRedact(result) as Map).cast<String, dynamic>();
    }, describeError: _mcpSafeError);
  }

  Future<Map<String, dynamic>> _executeExtendedMcp(
    String tool,
    Map<String, dynamic> args,
  ) async {
    const global = {
      'sdk_action',
      'environment_action',
      'settings',
      'create_project',
      'parse_log',
      'sign_apk',
      'signing_info',
      'install_apk',
    };
    if (!global.contains(tool) &&
        !(tool == 'project_action' && args['action'] == 'add')) {
      await _selectMcpProject(args);
    }
    switch (tool) {
      case 'configure_project':
        _applyMcpBuildOptions(args);
        if (args.containsKey('deviceId')) {
          selectDevice(args['deviceId'] as String?);
        }
        if (args.containsKey('runMode')) {
          selectProjectRunMode(
            _mcpEnum(ProjectRunMode.values, args['runMode'], 'runMode'),
          );
        }
        final project = _selectedManagedProject!;
        _updateSelectedProject(
          (p) => p.copyWith(
            pgyer: args.containsKey('pgyer')
                ? PgyerConfig.fromMap({
                    ...p.pgyer.toMap(),
                    ..._mcpMap(args['pgyer']),
                  })
                : p.pgyer,
            fir: args.containsKey('fir')
                ? FirConfig.fromMap({...p.fir.toMap(), ..._mcpMap(args['fir'])})
                : p.fir,
            bugly: args.containsKey('bugly')
                ? BuglyUploadConfig.fromMap({
                    ...p.bugly.toMap(),
                    ..._mcpMap(args['bugly']),
                  })
                : p.bugly,
          ),
        );
        if (args.containsKey('customCommandCode')) {
          await saveCustomCommandCode(args['customCommandCode'] as String);
        }
        if (args.containsKey('useCustomCommands')) {
          setUseCustomCommands(args['useCustomCommands'] as bool);
        }
        await ref.read(projectRepositoryProvider).save(state.managedProjects);
        return {'projectPath': project.path, 'configured': true};
      case 'build':
        _applyMcpBuildOptions(args);
        await buildManagedProject();
        return {'projectPath': state.selectedManagedProjectPath};
      case 'custom_workflow':
        await runCustomBuildWorkflow();
      case 'update_version':
        await updateProjectBuildVersion(
          _mcpRequired(args, 'version'),
          _mcpRequired(args, 'buildNo'),
        );
      case 'package_macos':
        final architectures = (args['architectures'] as List? ?? ['arm64'])
            .map(
              (a) => switch (a) {
                'arm64' => MacosPackageArchitecture.appleSilicon,
                'x86_64' => MacosPackageArchitecture.intel,
                _ => throw ArgumentError('不支持的架构：$a'),
              },
            )
            .toList();
        if (!Platform.isMacOS) throw StateError('DMG 只能在 macOS 生成');
        if (architectures.isEmpty) throw ArgumentError('architectures 不能为空');
        await packageMacosDmgs(architectures);
      case 'package_windows':
        if (!Platform.isWindows) throw StateError('Windows 安装包只能在 Windows 生成');
        await packageWindowsInstaller(
          innoCompilerPath: args['innoCompilerPath'] as String?,
          rethrowInnoCompilerNotFound: true,
        );
      case 'upload_pgyer':
      case 'upload_fir':
        final file = _mcpRequired(args, 'filePath');
        if (!File(file).existsSync()) throw ArgumentError('安装包不存在');
        if (!['apk', 'ipa'].contains(file.split('.').last.toLowerCase())) {
          throw ArgumentError('分发上传仅支持 APK / IPA');
        }
        final pgyer = tool == 'upload_pgyer';
        if ((pgyer ? pgyerUpload : firUpload) != null) {
          throw StateError('该渠道已有上传任务');
        }
        final upload = pgyer ? uploadToPgyer(file) : uploadToFir(file);
        // Keep the original request even if the user cancels and retries.
        final request = pgyer ? pgyerUpload : firUpload;
        await upload;
        if (request?._token.isCancelled == true) {
          _mcpOperations.requestCancellation(tool, null);
          return {};
        }
        final url = pgyer ? state.pgyerUploadResult : state.firUploadResult;
        if (url == null) throw StateError(state.errorMessage ?? '上传未完成');
        return {'downloadUrl': url};
      case 'upload_bugly':
        final project = _selectedManagedProject!;
        final flavor = _mcpRequired(args, 'flavor');
        final error = _validateBuglyBuild(project, [flavor]);
        if (error != null) throw ArgumentError(error);
        await _uploadBuglySymbols(project, flavor);
      case 'install_apk':
        final device = _mcpRequired(args, 'deviceId');
        final service = ref.read(apkInstallServiceProvider);
        if (!(await service.listDevices()).any(
          (d) => d.id == device && d.available,
        )) {
          throw ArgumentError('设备不在线');
        }
        await service.install(
          apkPath: _mcpRequired(args, 'filePath'),
          deviceId: device,
        );
      case 'sign_apk':
        final service = ref.read(apkSigningServiceProvider);
        final config = await service.loadConfig();
        _mcpRememberSecrets(config.toMap());
        final result = await service.signApk(
          apkPath: _mcpRequired(args, 'filePath'),
          jksPath: args['jksPath'] as String? ?? config.jksPath,
          password: args['password'] as String? ?? config.password,
          keyAlias: args['keyAlias'] as String? ?? config.keyAlias,
          outputDir:
              args['outputDirectory'] as String? ??
              (config.outputDirectory.isEmpty
                  ? service.defaultOutputDirectory
                  : config.outputDirectory),
          customBaseName: args['outputName'] as String?,
        );
        if (!result.success) throw StateError(result.errorMessage ?? '签名失败');
        return {'outputPath': result.outputPath, 'success': true};
      case 'signing_info':
        final file = _mcpRequired(args, 'filePath');
        final service = ref.read(signingInfoServiceProvider);
        final info = file.toLowerCase().endsWith('.apk')
            ? await service.extractFromApk(file)
            : await service.extractFromJks(
                file,
                password: args['password'] as String?,
              );
        return {
          'filePath': info.filePath,
          if (info.keystorePasswordOmitted) 'keystorePasswordOmitted': true,
          'alias': info.certificateAlias,
          'sha1': info.sha1,
          'sha256': info.sha256,
          'md5': info.md5,
          'subject': info.subject,
          'issuer': info.issuer,
        };
      case 'project_action':
        final action = _mcpRequired(args, 'action');
        final path =
            args['projectPath'] as String? ?? state.selectedManagedProjectPath!;
        switch (action) {
          case 'add':
            await addProjectByDragDrop(_mcpRequired(args, 'projectPath'));
          case 'remove':
            await removeManagedProject(path);
          case 'refresh':
            await refreshManagedProject();
          case 'rename':
            await renameManagedProject(path, args['alias'] as String? ?? '');
          case 'tags':
            await updateProjectTags(
              path,
              (args['tags'] as List).cast<String>(),
            );
          case 'sdk':
            await setManagedProjectFvmVersion(
              path,
              _mcpRequired(args, 'version'),
            );
          case 'clear_build':
            await clearProjectBuildDirectory();
          default:
            throw ArgumentError('未知 project action：$action');
        }
      case 'file_action':
        switch (_mcpRequired(args, 'action')) {
          case 'project_folder':
            await openProjectFolder();
          case 'build_folder':
            await openBuildOutput();
          case 'vscode':
            await openInVSCode();
          case 'android_studio':
            await openInAndroidStudio();
          case 'android_project':
            await openAndroidProjectInAndroidStudio();
          case 'ios_project':
            await openIosProjectInXcode();
          case 'macos_project':
            await openMacosProjectInXcode();
          case 'windows_project':
            await openWindowsProjectInVisualStudio();
          case 'reveal':
            await ref
                .read(localProjectServiceProvider)
                .revealFile(_mcpRequired(args, 'filePath'));
          default:
            throw ArgumentError('未知 file action');
        }
      case 'console_action':
        switch (_mcpRequired(args, 'action')) {
          case 'open':
            await openSelectedProjectConsole();
          case 'clear':
            clearCommandLog();
          case 'select':
            selectConsoleTab(_mcpRequired(args, 'tabId'));
          case 'close':
            await closeConsoleTab(_mcpRequired(args, 'tabId'));
          default:
            throw ArgumentError('未知 console action');
        }
      case 'sdk_action':
        final version = args['version'] as String?;
        switch (_mcpRequired(args, 'action')) {
          case 'refresh':
            await refreshInstalled();
          case 'install_fvm':
            await installFvm();
          case 'update_fvm':
            await updateFvm();
          case 'install':
            await installRequiredFlutterVersion(_mcpRequired(args, 'version'));
          case 'set_global':
            await setGlobal(_mcpRequired(args, 'version'));
          case 'remove':
            final sdk = state.installed
                .where((s) => s.name == version)
                .firstOrNull;
            if (sdk == null) throw ArgumentError('SDK 不存在');
            await removeFlutterVersion(sdk);
          case 'cache_size':
            await refreshFvmCacheSize();
          case 'clear_unused_cache':
            await clearUnusedFvmCache();
          case 'open_fvm':
            await openFvmDirectory();
          case 'open_global':
            await openGlobalFlutterDirectory();
          case 'system_path':
            await setSystemFlutterPath(
              type: args['pathType'] as String? ?? 'default',
              versionOrPath: args['versionOrPath'] as String?,
            );
          default:
            throw ArgumentError('未知 sdk action');
        }
      case 'environment_action':
        switch (_mcpRequired(args, 'action')) {
          case 'set_mirror':
            await setMirror(_mcpRequired(args, 'mirrorId'));
          case 'test_mirror':
            await testMirror(_mcpRequired(args, 'mirrorId'));
          case 'test_all':
            await testAllMirrors();
          case 'fastest_mirror':
            await switchToFastestAvailableMirror();
          case 'diagnose':
            final report = await ref
                .read(environmentDiagnosticsServiceProvider)
                .run(state: state);
            return {
              'items': report.items
                  .map(
                    (i) => {
                      'level': i.level.name,
                      'title': i.title,
                      'detail': i.detail,
                      'suggestion': i.suggestion,
                    },
                  )
                  .toList(),
            };
          default:
            throw ArgumentError('未知 environment action');
        }
      case 'settings':
        if (args.containsKey('autoOpenConsoleWindow')) {
          await setAutoOpenConsoleWindow(args['autoOpenConsoleWindow'] as bool);
        }
        if (args.containsKey('showMainWindowConsole')) {
          await setShowMainWindowConsole(args['showMainWindowConsole'] as bool);
        }
        if (args.containsKey('showConsoleQuickCommands')) {
          await setShowConsoleQuickCommands(
            args['showConsoleQuickCommands'] as bool,
          );
        }
        if (args.containsKey('buildOpensConsoleWindow')) {
          await setBuildOpensConsoleWindow(
            args['buildOpensConsoleWindow'] as bool,
          );
        }
        if (args.containsKey('pgyerApiKey')) {
          await setGlobalPgyerApiKey(args['pgyerApiKey'] as String);
        }
        if (args.containsKey('firApiToken')) {
          await setGlobalFirApiToken(args['firApiToken'] as String);
        }
        if (args.containsKey('innoCompilerPath')) {
          await setInnoCompilerPath(args['innoCompilerPath'] as String);
        }
      case 'dependencies':
        final path = state.selectedManagedProjectPath!;
        final service = ref.read(projectDependencyServiceProvider);
        final snapshot = await service.load(path);
        if (args.containsKey('additions') || args.containsKey('removals')) {
          await updateProjectDependencies(
            snapshot,
            additions: (args['additions'] as List? ?? []).map((v) {
              final d = _mcpMap(v);
              return ProjectDependency(
                name: _mcpRequired(d, 'name'),
                constraint: _mcpRequired(d, 'constraint'),
                development: d['development'] == true,
              );
            }).toList(),
            removals: (args['removals'] as List? ?? []).cast<String>().toSet(),
          );
        }
        final updated = await service.load(path);
        return {
          'dependencies': updated.dependencies
              .map((d) => {'name': d.name, 'development': d.development})
              .toList(),
        };
      case 'parse_log':
        final lines = await LogParser().parseFile(
          _mcpRequired(args, 'filePath'),
          isEncrypted: args['isEncrypted'] as bool? ?? true,
        );
        return {'lines': lines.take(1000).toList(), 'totalLines': lines.length};
      case 'create_project':
        final options = ProjectCreationOptions(
          name: _mcpRequired(args, 'name'),
          parentDirectory: _mcpRequired(args, 'parentDirectory'),
          directoryName: _mcpRequired(args, 'directoryName'),
          organization: args['organization'] as String? ?? 'com.example',
          platforms:
              (args['platforms'] as List? ??
                      ['android', 'ios', 'web', 'macos', 'windows', 'linux'])
                  .cast<String>(),
          template: _mcpEnum(
            FlutterProjectTemplate.values,
            args['template'] ?? 'app',
            'template',
          ),
          sdkDirectory: args['sdkDirectory'] as String?,
          sdkVersion: args['sdkVersion'] as String?,
        );
        final project = await ref
            .read(flutterProjectCreationServiceProvider)
            .create(
              options,
              onOutput: (s) => _appendCommandLog('create-flutter-project', s),
            );
        await registerCreatedProject(project);
        return {'project': _mcpProjectJson(project)};
      default:
        throw ArgumentError('未知 MCP 操作：$tool');
    }
    return {'completed': true, 'statusMessage': state.statusMessage};
  }

  void _applyMcpBuildOptions(Map<String, dynamic> args) {
    final project = _selectedManagedProject!;
    if (project.isNativeAndroid &&
        (args['mode'] == 'profile' ||
            args.containsKey('androidTargetPlatform') ||
            args['useCustomCommands'] == true)) {
      throw ArgumentError('原生安卓只支持 Gradle Debug/Release，目标架构由 Gradle 配置决定');
    }
    if (args.containsKey('target')) {
      final supported = switch (args['target']) {
        'apk' || 'appbundle' => project.hasAndroid,
        'ios' => project.hasIos && Platform.isMacOS,
        'macos' => project.hasMacos && Platform.isMacOS,
        'windows' => project.hasWindows && Platform.isWindows,
        _ => false,
      };
      if (!supported) throw ArgumentError('当前项目或系统不支持指定构建平台');
    }
    if (args.containsKey('androidTargetPlatform')) {
      final parts = (args['androidTargetPlatform'] as String).split(',');
      if (parts.isEmpty ||
          parts.any(
            (v) => !{'android-arm', 'android-arm64', 'android-x64'}.contains(v),
          )) {
        throw ArgumentError('无效 Android 目标架构');
      }
    }
    final pgyer = _mcpMap(args['pgyer']);
    if (pgyer.containsKey('installType')) {
      _mcpEnum(PgyerInstallType.values, pgyer['installType'], 'installType');
    }

    final mode = args.containsKey('mode')
        ? _mcpEnum(ProjectBuildMode.values, args['mode'], 'mode')
        : null;
    final target = args.containsKey('target')
        ? _mcpEnum(ProjectBuildTarget.values, args['target'], 'target')
        : null;
    final flavors = args['flavors'] == null
        ? null
        : (args['flavors'] as List).cast<String>();
    if (flavors != null &&
        flavors.any(
          (f) => !_selectedManagedProject!.androidFlavors.contains(f),
        )) {
      throw ArgumentError('项目不存在指定渠道');
    }
    if (mode != null) selectProjectBuildMode(mode);
    if (target != null) selectProjectBuildTarget(target);
    if (flavors != null) {
      state = state.copyWith(selectedAndroidFlavors: flavors);
      _updateSelectedProject((p) => p.copyWith(selectedFlavors: flavors));
    }
    if (args.containsKey('cleanBeforeBuild')) {
      setCleanBeforeBuild(args['cleanBeforeBuild'] as bool);
    }
    if (args.containsKey('androidTargetPlatform')) {
      setAndroidTargetPlatform(args['androidTargetPlatform'] as String);
    }
  }

  Future<Map<String, dynamic>> _handleMcpToolCall(
    String tool,
    Map<String, dynamic> arguments,
  ) async {
    _mcpRememberSecrets(arguments);
    for (final project in state.managedProjects) {
      _mcpRememberSecrets(project.toMap());
    }
    final environment = ref.read(pubEnvironmentServiceProvider);
    _mcpSecretValues.addAll(
      [
        environment.globalPgyerApiKey,
        environment.globalFirApiToken,
        state.mcpServerToken,
      ].where((value) => value.isNotEmpty),
    );
    try {
      return (_mcpRedact(await _dispatchMcpToolCall(tool, arguments)) as Map)
          .cast<String, dynamic>();
    } on Object catch (error) {
      throw Exception(_mcpSafeError(error));
    }
  }

  Future<Map<String, dynamic>> _dispatchMcpToolCall(
    String tool,
    Map<String, dynamic> arguments,
  ) async {
    if (mcpExtendedCommands.contains(tool)) {
      return _handleExtendedMcp(tool, arguments);
    }
    if (_mcpOperations.busy &&
        !{
          'list_projects',
          'get_current_project',
          'read_console',
          'list_running_projects',
          'get_runtime_status',
          'wait_for_runtime_change',
          'stop',
          'hot_reload',
          'hot_restart',
        }.contains(tool)) {
      throw StateError('已有 MCP 操作执行中，请先查询 get_operation');
    }
    switch (tool) {
      case 'list_projects':
        return {
          'projects': state.managedProjects.map(_mcpProjectJson).toList(),
        };
      case 'get_current_project':
        final project = _selectedManagedProject;
        return {'project': project == null ? null : _mcpProjectJson(project)};
      case 'select_project':
        final path = await _mcpProjectPath(arguments, requireExisting: false);
        await selectManagedProject(path);
        return {
          'projectPath': path,
          'project': _selectedManagedProject == null
              ? null
              : _mcpProjectJson(_selectedManagedProject!),
        };
      case 'list_devices':
        await _selectMcpProject(arguments);
        if (state.devices.isEmpty && !state.devicesLoading) {
          unawaited(loadDevices());
        }
        return {
          'projectPath': state.selectedManagedProjectPath,
          'devices': state.devices,
          'selectedDeviceId': state.selectedDeviceId,
          'loading': state.devicesLoading,
        };
      case 'run':
        await _selectMcpProject(arguments);
        _applyMcpRunOptions(arguments);
        unawaited(runManagedProject());
        _openMcpConsole(arguments);
        return _mcpCommandStarted('run');
      case 'rerun':
        await _selectMcpProject(arguments);
        _applyMcpRunOptions(arguments);
        _openMcpConsole(arguments);
        unawaited(rerunManagedProject());
        return _mcpCommandStarted('rerun');
      case 'hot_reload':
        return _mcpSendRuntimeCommand(arguments, reload: true);
      case 'hot_restart':
        return _mcpSendRuntimeCommand(arguments, reload: false);
      case 'pub_get':
        await _selectMcpProject(arguments);
        if (_selectedManagedProject?.isNativeAndroid == true) {
          throw Exception('原生安卓项目不使用 Pub Get');
        }
        unawaited(projectPubGet());
        return _mcpCommandStarted('pub_get');
      case 'clean':
        await _selectMcpProject(arguments);
        unawaited(projectClean());
        return _mcpCommandStarted('clean');
      case 'build':
        return _handleExtendedMcp('build', arguments);
      case 'devtools':
        await _selectMcpProject(arguments);
        if (_selectedManagedProject?.isNativeAndroid == true) {
          throw Exception('原生安卓项目不使用 Flutter DevTools');
        }
        unawaited(openProjectDevTools());
        return _mcpCommandStarted('devtools');
      case 'stop':
        final taskId = arguments['taskId'] as String?;
        final projectPath = await _mcpProjectPath(arguments);
        final resolvedTaskId =
            taskId ?? _tasksForProject(projectPath).firstOrNull?.id;
        if (resolvedTaskId == null) {
          return {'stopped': false, 'message': '当前项目没有正在运行的命令'};
        }
        await stopProjectCommand(resolvedTaskId);
        if (resolvedTaskId.startsWith('build::')) {
          _mcpOperations.requestCancellation('build', projectPath);
        } else if (resolvedTaskId.startsWith('workflow::')) {
          _mcpOperations.requestCancellation('custom_workflow', projectPath);
        }
        return {
          'stopped': true,
          'taskId': resolvedTaskId,
          'projectPath': projectPath,
        };
      case 'read_console':
        final projectPath = await _mcpProjectPath(arguments);
        return {
          'projectPath': projectPath,
          'tasks': _serializedTasks(projectPath),
          ..._mcpConsoleSnapshot(projectPath, arguments),
        };
      case 'list_running_projects':
        final projectPaths = _activeCommandTasks.values
            .map((task) => task.projectPath)
            .toSet();
        return {
          'projects': projectPaths
              .map((path) => _mcpRuntimeSnapshot(path, const {'tailChars': 0}))
              .toList(growable: false),
        };
      case 'get_runtime_status':
        final projectPath = await _mcpProjectPath(arguments);
        return _mcpRuntimeSnapshot(projectPath, arguments);
      case 'wait_for_runtime_change':
        return _mcpWaitForRuntimeChange(arguments);
      default:
        throw Exception('未知 MCP 工具：$tool');
    }
  }

  Future<Map<String, dynamic>> _mcpSendRuntimeCommand(
    Map<String, dynamic> arguments, {
    required bool reload,
  }) async {
    await _selectMcpProject(arguments);
    final projectPath = state.selectedManagedProjectPath!;
    if (_isAndroidProject(projectPath)) {
      throw Exception('原生安卓项目不支持热重载或热重启，请重新运行');
    }
    final taskId = _activeRunTaskForProject(projectPath);
    if (taskId == null || _stoppingCommandTasks.contains(taskId)) {
      throw Exception('当前项目没有可执行热重载或热重启的 Flutter Run');
    }
    if (_activeRunModes[taskId] == ProjectRunMode.release) {
      throw Exception('Release 模式不支持热重载或热重启，请重新运行项目');
    }
    if (!reload && _consoleTabById(taskId) != null) selectConsoleTab(taskId);
    _clearCommandLogFor(taskId);
    final service = ref.read(flutterCommandServiceProvider);
    reload ? await service.hotReload(taskId) : await service.hotRestart(taskId);
    final action = reload ? 'hot_reload' : 'hot_restart';
    final label = reload ? '热重载' : '热重启';
    if (_activeCommandTasks.containsKey(taskId) &&
        !_stoppingCommandTasks.contains(taskId)) {
      _appendCommandLog(taskId, '\n[$label 已由 MCP 触发]\n');
    }
    return {
      'action': action,
      'sent': true,
      'projectPath': projectPath,
      'taskId': taskId,
      'cursor': _mcpRuntimeCursor(projectPath),
    };
  }

  Map<String, dynamic> _mcpRuntimeSnapshot(
    String projectPath,
    Map<String, dynamic> arguments,
  ) {
    final project = state.managedProjects
        .where((item) => item.path == projectPath)
        .firstOrNull;
    final runTaskId = _activeRunTaskForProject(projectPath);
    return {
      'projectPath': projectPath,
      'project': project == null ? null : _mcpProjectJson(project),
      'running': _hasActiveTasks(projectPath),
      'flutterRunActive': runTaskId != null && project?.isNativeAndroid != true,
      if (project?.isNativeAndroid == true)
        'androidRunActive': runTaskId != null,
      'tasks': _serializedTasks(projectPath),
      'vmServiceUri': state.vmServiceUris?[runTaskId],
      'cursor': _mcpRuntimeCursor(projectPath),
      ..._mcpConsoleSnapshot(projectPath, arguments, defaultTailChars: 4000),
    };
  }

  Map<String, dynamic> _mcpConsoleSnapshot(
    String projectPath,
    Map<String, dynamic> arguments, {
    int? defaultTailChars,
  }) {
    final log = _commandLogs.logForProject(
      projectPath,
      state.consoleTabs
          .where((tab) => tab.projectPath == projectPath)
          .map((tab) => tab.id),
    );
    final requestedAfter = arguments['afterLogLength'] as int?;
    final requestedTail = arguments['tailChars'] as int? ?? defaultTailChars;
    var start = 0;
    var truncated = false;
    if (requestedAfter != null) {
      final resetCursor = _mcpLogResetCursors[projectPath];
      final afterCursor = arguments['afterCursor'] as int?;
      final offsetInvalid =
          resetCursor != null &&
          (afterCursor == null || afterCursor < resetCursor);
      if (!offsetInvalid &&
          requestedAfter >= 0 &&
          requestedAfter <= log.length) {
        start = requestedAfter;
      } else {
        truncated = true;
      }
    } else if (requestedTail != null) {
      final tailChars = requestedTail.clamp(0, 20000);
      start = (log.length - tailChars).clamp(0, log.length);
    }
    if (log.length - start > 20000) {
      start = log.length - 20000;
      truncated = true;
    }
    return {
      'log': log.substring(start),
      'logStart': start,
      'logLength': log.length,
      'logTruncated': truncated,
    };
  }

  Future<Map<String, dynamic>> _mcpWaitForRuntimeChange(
    Map<String, dynamic> arguments,
  ) async {
    final projectPath = await _mcpProjectPath(arguments);
    final initialCursor = _mcpRuntimeCursor(projectPath);
    final afterCursor = arguments['afterCursor'] as int? ?? initialCursor;
    final initialLogLength = _commandLogs
        .logForProject(
          projectPath,
          state.consoleTabs
              .where((tab) => tab.projectPath == projectPath)
              .map((tab) => tab.id),
        )
        .length;
    final afterLogLength =
        arguments['afterLogLength'] as int? ?? initialLogLength;
    final timeoutMs = (arguments['timeoutMs'] as int? ?? 15000).clamp(
      1000,
      30000,
    );
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    while (_mcpRuntimeCursor(projectPath) == afterCursor &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    final cursor = _mcpRuntimeCursor(projectPath);
    return {
      'changed': cursor != afterCursor,
      'timedOut': cursor == afterCursor,
      ..._mcpRuntimeSnapshot(projectPath, {
        ...arguments,
        'afterLogLength': afterLogLength,
        'afterCursor': afterCursor,
      }),
    };
  }

  int _mcpRuntimeCursor(String projectPath) =>
      _mcpRuntimeCursors[projectPath] ?? 0;

  void _bumpMcpRuntimeCursor(String projectPath, {bool logReset = false}) {
    final cursor = _mcpRuntimeCursor(projectPath) + 1;
    _mcpRuntimeCursors[projectPath] = cursor;
    if (logReset) _mcpLogResetCursors[projectPath] = cursor;
  }

  Map<String, dynamic> _mcpCommandStarted(String action) {
    final path = state.selectedManagedProjectPath;
    return {
      'action': action,
      'projectPath': path,
      'tasks': path == null ? const [] : _serializedTasks(path),
      'message': '$action 已发起',
    };
  }

  Future<void> _selectMcpProject(Map<String, dynamic> arguments) async {
    final path = await _mcpProjectPath(arguments);
    if (state.selectedManagedProjectPath != path) {
      await selectManagedProject(path);
    }
  }

  void _applyMcpRunOptions(Map<String, dynamic> arguments) {
    final deviceId = (arguments['deviceId'] as String?)?.trim();
    final flavor = (arguments['flavor'] as String?)?.trim();
    final project = _selectedManagedProject;
    if (project != null && project.isNativeAndroid) {
      final selected = deviceId?.isNotEmpty == true
          ? deviceId
          : state.selectedDeviceId;
      if (selected == null || selected.isEmpty) {
        throw ArgumentError('请先选择 Android 设备');
      }
      if (flavor != null && flavor.isNotEmpty) {
        if (!project.androidFlavors.contains(flavor)) {
          throw ArgumentError('项目不存在指定渠道');
        }
        selectAndroidRunFlavor(flavor);
      } else if (project.androidFlavors.isNotEmpty &&
          project.runFlavor == null) {
        throw ArgumentError('请指定一个 Android 运行渠道');
      }
      state = state.copyWith(selectedDeviceId: selected);
      return;
    }
    state = state.copyWith(
      selectedDeviceId: deviceId?.isNotEmpty == true
          ? deviceId
          : state.selectedDeviceId,
      selectedAndroidFlavors: flavor?.isNotEmpty == true
          ? [flavor!]
          : state.selectedAndroidFlavors,
    );
  }

  void _openMcpConsole(Map<String, dynamic> arguments) {
    final openConsole = arguments['openConsole'] as bool? ?? true;
    final path = state.selectedManagedProjectPath;
    if (openConsole && path != null) {
      unawaited(openConsoleTabWindow(_runTaskId(path, state.selectedDeviceId)));
    }
  }

  Future<String> _mcpProjectPath(
    Map<String, dynamic> arguments, {
    bool requireExisting = true,
  }) async {
    final requested = (arguments['projectPath'] as String?)?.trim();
    final path = requested?.isNotEmpty == true
        ? requested!
        : state.selectedManagedProjectPath;
    if (path == null) throw Exception('未选择项目，请传入 projectPath');
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (project == null) throw Exception('项目不在管理列表中：$path');
    if (requireExisting && !project.pathExists) {
      throw Exception('项目目录不存在：$path');
    }
    return path;
  }

  Map<String, dynamic> _mcpProjectJson(FlutterProject project) => {
    'name': project.name,
    'displayName': project.displayName,
    'alias': project.alias,
    'path': project.path,
    'pathExists': project.pathExists,
    'fvmVersion': project.fvmVersion,
    'isNativeAndroid': project.isNativeAndroid,
    if (project.isNativeAndroid)
      'nativeAndroidModule': project.nativeAndroidModule,
    if (project.isNativeAndroid) ...{
      'androidFlavors': project.androidFlavors,
      'runFlavor': project.runFlavor,
      'selectedFlavors': project.selectedFlavors,
    },
    'hasAndroid': project.hasAndroid,
    'hasIos': project.hasIos,
    'hasMacos': project.hasMacos,
    'hasWindows': project.hasWindows,
  };

  static final _vmServiceUriPattern = RegExp(
    r'(?:Dart VM service.*?(?:at:|on)|Observatory listening on)\s*(https?://\S+)',
    caseSensitive: false,
  );

  void _parseVmServiceUri(String taskId, String output) {
    final match = _vmServiceUriPattern.allMatches(output).lastOrNull;
    final uri = match?.group(1)?.replaceAll(RegExp(r'[,\s]+$'), '');
    if (uri == null || uri.isEmpty || state.vmServiceUris?[taskId] == uri) {
      return;
    }
    final uris = Map<String, String>.of(state.vmServiceUris ?? {});
    uris[taskId] = uri;
    state = state.copyWith(vmServiceUris: uris);
  }

  String _taskId(String kind, String projectPath) => '$kind::$projectPath';

  String _runTaskId(String projectPath, String? deviceId) => deviceId == null
      ? _taskId('run', projectPath)
      : 'run::device::${jsonEncode([projectPath, deviceId])}';

  String? _activeRunTaskForProject(String projectPath) {
    final selected = _selectedRunTaskId;
    if (_activeCommandTasks[selected]?.projectPath == projectPath) {
      return selected;
    }
    final focused = state.selectedConsoleTabId;
    if (focused != null &&
        focused.startsWith('run::') &&
        _activeCommandTasks[focused]?.projectPath == projectPath) {
      return focused;
    }
    return _tasksForProject(
      projectPath,
    ).where((task) => task.id.startsWith('run::')).lastOrNull?.id;
  }

  void _removeRunMetadata(String taskId) {
    _activeRunModes.remove(taskId);
    if (state.vmServiceUris?.containsKey(taskId) != true) return;
    final uris = Map<String, String>.of(state.vmServiceUris!)..remove(taskId);
    state = state.copyWith(vmServiceUris: uris);
  }

  static final _launchDevicePattern = RegExp(
    r'^Launching .+ on (.+) in (?:debug|profile|release) mode\.\.\.',
    multiLine: true,
  );

  void _updateRunDeviceName(ConsoleTabInfo tab, String output) {
    if (tab.deviceId != null || tab.deviceName != '自动选择') return;
    final deviceName = _launchDevicePattern.firstMatch(output)?.group(1);
    if (deviceName == null) return;
    state = state.copyWith(
      consoleTabs: [
        for (final item in state.consoleTabs)
          item.id == tab.id ? item.copyWith(deviceName: deviceName) : item,
      ],
    );
  }

  bool _hasActiveTasks(String projectPath) =>
      _activeCommandTasks.values.any((task) => task.projectPath == projectPath);

  String? _activeLabels(String projectPath) {
    final labels = _activeCommandTasks.values
        .where((task) => task.projectPath == projectPath)
        .map((task) => task.label)
        .toList();
    return labels.isEmpty ? null : labels.join('、');
  }

  void _startCommandTask(
    String taskId,
    String projectPath,
    String label, {
    String? deviceId,
    String? deviceName,
  }) {
    final isBuildTask =
        taskId.startsWith('build::') || taskId.startsWith('workflow::');
    final isRunTask =
        taskId.startsWith('run::') || taskId.startsWith('devtools:');
    final kind = isBuildTask
        ? 'build'
        : isRunTask
        ? 'run'
        : 'operation';
    _consoleModes[projectPath] = isBuildTask ? 'build' : 'run';
    _activeCommandTasks[taskId] = (projectPath: projectPath, label: label);
    _ensureConsoleTab(
      tabId: taskId,
      projectPath: projectPath,
      title: label,
      kind: kind,
      deviceId: deviceId,
      deviceName: deviceName,
    );
    _appendCommandLog(taskId, '\n▶ $label\n');
    _syncSelectedCommandState();
    state = state.copyWith(errorMessage: null, statusMessage: '$label 已启动');
    if (isBuildTask) {
      if (state.buildOpensConsoleWindow) {
        unawaited(openConsoleTabWindow(taskId));
      } else if (state.selectedManagedProjectPath == projectPath) {
        _mainBuildConsoleProjectPath = projectPath;
        state = state.copyWith(buildConsoleVisible: true);
      }
    } else if (isRunTask && state.autoOpenConsoleWindow) {
      unawaited(openConsoleTabWindow(taskId));
    }
  }

  void _updateCommandTaskLabel(String taskId, String label) {
    final task = _activeCommandTasks[taskId];
    if (task == null) return;
    _activeCommandTasks[taskId] = (projectPath: task.projectPath, label: label);
    final tabs = state.consoleTabs
        .map((tab) => tab.id == taskId ? tab.copyWith(title: label) : tab)
        .toList(growable: false);
    state = state.copyWith(consoleTabs: tabs);
    _bumpMcpRuntimeCursor(task.projectPath);
    _syncConsoleWindow(taskId);
  }

  void _finishCommandTask(String taskId) {
    final task = _activeCommandTasks.remove(taskId);
    final stopped = _stoppingCommandTasks.remove(taskId);
    _removeRunMetadata(taskId);
    _setConsoleTabRunning(taskId, false);
    _syncSelectedCommandState();
    if (stopped) {
      _clearCommandLogFor(taskId);
    } else if (task != null) {
      _bumpMcpRuntimeCursor(task.projectPath);
      _syncConsoleWindow(taskId);
    }
  }

  void _syncSelectedCommandState() {
    final path = state.selectedManagedProjectPath;
    state = state.copyWith(
      commandRunning: path != null && _hasActiveTasks(path),
      activeCommand: path == null ? null : _activeLabels(path),
    );
    _publishStatusMenu();
  }

  void _publishStatusMenu() {
    final selectedProject = state.managedProjects
        .where((project) => project.path == state.selectedManagedProjectPath)
        .firstOrNull;
    final processes = _activeCommandTasks.entries
        .map((entry) {
          final project = state.managedProjects
              .where((project) => project.path == entry.value.projectPath)
              .firstOrNull;
          return <String, String>{
            'projectPath': entry.value.projectPath,
            'projectName':
                project?.displayName ?? _folderName(entry.value.projectPath),
            'processName': _statusProcessName(entry.key),
          };
        })
        .toList(growable: false);
    unawaited(
      StatusMenuService.instance.update(
        fvmVersion: state.fvmVersion ?? '未检测到',
        flutterVersion:
            selectedProject?.fvmVersion ?? state.globalFlutterVersion ?? '未检测到',
        projects: state.managedProjects
            .map(
              (project) => <String, String>{
                'projectPath': project.path,
                'projectName': project.displayName,
                if (project.isNativeAndroid) ...{
                  'isNativeAndroid': 'true',
                  'runActive': _activeCommandTasks
                      .containsKey(
                        _runTaskId(
                          project.path,
                          project.path == state.selectedManagedProjectPath
                              ? state.selectedDeviceId
                              : project.selectedDeviceId,
                        ),
                      )
                      .toString(),
                },
              },
            )
            .toList(growable: false),
        processes: processes,
      ),
    );
  }

  String _statusProcessName(String taskId) {
    if (taskId.startsWith('run::')) return 'Run';
    if (taskId.startsWith('devtools:')) return 'DevTools';
    if (taskId.startsWith('build::')) return 'Build';
    if (taskId.startsWith('workflow::')) return 'Workflow';
    return 'Command';
  }

  String _folderName(String path) {
    final segments = path.split(Platform.pathSeparator);
    return segments.where((segment) => segment.isNotEmpty).lastOrNull ?? path;
  }

  Future<void> stopProjectCommand(String taskId) async {
    if (!_activeCommandTasks.containsKey(taskId)) return;
    final firstStop = _stoppingCommandTasks.add(taskId);
    state = state.copyWith(statusMessage: '正在停止命令…');
    try {
      await ref
          .read(flutterCommandServiceProvider)
          .stop(
            taskId,
            gracefulFlutterRun:
                taskId.startsWith('run::') &&
                !_isAndroidProject(_activeCommandTasks[taskId]?.projectPath),
          );
    } catch (_) {
      if (firstStop) _stoppingCommandTasks.remove(taskId);
      rethrow;
    }
  }

  Future<void> waitForProjectCommandExit(String taskId) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      if (!_activeCommandTasks.containsKey(taskId) &&
          !ref.read(flutterCommandServiceProvider).isRunning(taskId)) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw Exception('命令尚未完全结束，已保留控制台窗口，请稍后重试');
  }

  Future<FlutterLockReport> inspectProjectStartupLock(
    String projectPath,
  ) async {
    if (!state.managedProjects.any((project) => project.path == projectPath)) {
      throw Exception('项目已移除，请重新选择项目');
    }
    final sdk = await ref
        .read(fvmServiceProvider)
        .projectFlutterSdkPath(projectPath);
    return ref.read(flutterStartupLockServiceProvider).inspect(sdk);
  }

  Future<FlutterLockReport> stopProjectStartupLock(
    String projectPath,
    FlutterLockReport approved, {
    required bool force,
  }) async {
    final current = await inspectProjectStartupLock(projectPath);
    if (current.sdkPath != approved.sdkPath) {
      throw Exception('项目的 Flutter SDK 已变更，请重新检查后操作');
    }
    return ref
        .read(flutterStartupLockServiceProvider)
        .stop(approved, force: force);
  }

  Future<void> rerunProjectAfterUnlock(String projectPath, {String? tabId}) =>
      _runProjectActionFromConsole(projectPath, 'rerun', tabId: tabId);

  void clearCommandLog() {
    final tabId = state.selectedConsoleTabId;
    if (tabId != null) {
      _clearCommandLogFor(tabId);
      return;
    }
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    _clearCommandLogFor(_tabIdForProjectFallback(path));
  }

  void _clearCommandLogFor(String tabId) {
    final hadLog = _commandLogs.logFor(tabId).isNotEmpty;
    _commandLogs.clear(tabId);
    final tab = _consoleTabById(tabId);
    if (tab != null) _bumpMcpRuntimeCursor(tab.projectPath, logReset: hadLog);
    if (state.selectedConsoleTabId == tabId) {
      state = state.copyWith(commandLog: '');
    }
    _syncConsoleWindow(tabId);
  }

  void clearStatus() => state = state.copyWith(statusMessage: null);
  void clearError() => state = state.copyWith(errorMessage: null);
  void showStatus(String message) =>
      state = state.copyWith(statusMessage: message, errorMessage: null);
  void showError(Object error) =>
      state = state.copyWith(errorMessage: _message(error));

  Future<void> openProjectApkFolder() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref.read(localProjectServiceProvider).openApkOutput(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openBuildOutput() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref
          .read(localProjectServiceProvider)
          .openBuildOutput(path, state.projectBuildTarget.name);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> packageMacosDmg(MacosPackageArchitecture architecture) async {
    await packageMacosDmgs([architecture]);
  }

  Future<void> packageMacosDmgs(
    List<MacosPackageArchitecture> architectures,
  ) async {
    final project = _selectedManagedProject;
    if (project == null || state.loading || selectedTaskActive('build')) return;
    final targets = architectures.toSet().toList();
    if (targets.isEmpty) return;
    _consoleModes[project.path] = 'build';
    if (state.buildOpensConsoleWindow) {
      unawaited(_openConsoleWindow(project.path));
    } else {
      _mainBuildConsoleProjectPath = project.path;
      state = state.copyWith(buildConsoleVisible: true);
    }
    _clearCommandLogFor(_taskId('build', project.path));
    state = state.copyWith(
      loading: true,
      statusMessage: '正在打包 DMG…',
      errorMessage: null,
    );
    final generated = <String>[];
    try {
      final service = ref.read(localProjectServiceProvider);
      for (final architecture in targets) {
        state = state.copyWith(
          statusMessage:
              '正在打包 DMG（${generated.length + 1}/${targets.length}）：${architecture.machineName}…',
        );
        generated.add(
          await service.packageMacosDmg(
            project.path,
            project.name,
            architecture,
          ),
        );
      }
      state = state.copyWith(
        statusMessage: '已生成 ${generated.length} 个 DMG：${generated.join('、')}',
      );
      await service.revealFile(generated.last);
    } catch (error) {
      state = state.copyWith(
        statusMessage: generated.isEmpty
            ? null
            : '已生成 ${generated.length} 个 DMG：${generated.join('、')}',
        errorMessage: _message(error),
      );
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> packageWindowsInstaller({
    String? innoCompilerPath,
    bool rethrowInnoCompilerNotFound = false,
  }) async {
    final project = _selectedManagedProject;
    if (project == null) return;
    _consoleModes[project.path] = 'build';
    if (state.buildOpensConsoleWindow) {
      unawaited(_openConsoleWindow(project.path));
    } else {
      _mainBuildConsoleProjectPath = project.path;
      state = state.copyWith(buildConsoleVisible: true);
    }
    state = state.copyWith(
      loading: true,
      statusMessage: '正在生成 Windows 安装包…',
      errorMessage: null,
    );
    try {
      final environment = ref.read(pubEnvironmentServiceProvider);
      final savedCompilerPath = environment.innoCompilerPath;
      String? compilerPath;
      if (innoCompilerPath?.trim().isNotEmpty == true) {
        compilerPath = innoCompilerPath!.trim();
      } else if (savedCompilerPath.isNotEmpty &&
          File(savedCompilerPath).existsSync()) {
        compilerPath = savedCompilerPath;
      }
      final installerPath = await ref
          .read(localProjectServiceProvider)
          .packageWindowsInnoSetup(
            projectPath: project.path,
            appNameHint: project.displayName,
            innoCompilerPath: compilerPath,
            onOutput: (output) =>
                _appendCommandLog(_taskId('operation', project.path), output),
          );
      state = state.copyWith(statusMessage: 'Windows 安装包已生成：$installerPath');
      await ref.read(localProjectServiceProvider).revealFile(installerPath);
    } on InnoCompilerNotFoundException catch (error) {
      state = state.copyWith(loading: false);
      if (rethrowInnoCompilerNotFound) rethrow;
      state = state.copyWith(errorMessage: _message(error));
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> openProjectFolder() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    await openProjectFolderAt(path);
  }

  Future<void> openProjectFolderAt(String path) async {
    try {
      await ref.read(localProjectServiceProvider).openProjectFolder(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openInAndroidStudio() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    await openInAndroidStudioAt(path);
  }

  Future<void> openInAndroidStudioAt(String path) async {
    try {
      await ref.read(localProjectServiceProvider).openInAndroidStudio(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openAndroidProjectInAndroidStudio() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref
          .read(localProjectServiceProvider)
          .openAndroidModuleInAndroidStudio(path);
      state = state.copyWith(statusMessage: '已在 Android Studio 中打开安卓工程');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openIosProjectInXcode() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref.read(localProjectServiceProvider).openIosProjectInXcode(path);
      state = state.copyWith(statusMessage: '已在 Xcode 中打开 iOS 工程');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openMacosProjectInXcode() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref.read(localProjectServiceProvider).openMacosProjectInXcode(path);
      state = state.copyWith(statusMessage: '已在 Xcode 中打开 macOS 工程');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openWindowsProjectInVisualStudio() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    try {
      await ref
          .read(localProjectServiceProvider)
          .openWindowsProjectInVisualStudio(path);
      state = state.copyWith(statusMessage: '已在 Visual Studio 中打开 Windows 工程');
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openInVSCode() async {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    await openInVSCodeAt(path);
  }

  Future<void> openInVSCodeAt(String path) async {
    try {
      await ref.read(localProjectServiceProvider).openInVSCode(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> renameManagedProject(String path, String alias) async {
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (project == null) return;
    final normalizedAlias = alias.trim();
    final updated = project.copyWith(alias: normalizedAlias);
    final projects = await ref
        .read(projectRepositoryProvider)
        .upsert(state.managedProjects, updated);
    state = state.copyWith(
      managedProjects: projects,
      statusMessage: normalizedAlias.isEmpty
          ? '已恢复显示项目原名 ${project.name}'
          : '项目备注名称已更新为 $normalizedAlias',
    );
    _publishStatusMenu();
  }

  Future<void> updateProjectTags(String path, List<String> tags) async {
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (project == null) return;
    final updated = project.copyWith(tags: tags);
    final projects = await ref
        .read(projectRepositoryProvider)
        .upsert(state.managedProjects, updated);
    state = state.copyWith(managedProjects: projects, statusMessage: '项目标签已更新');
    _publishStatusMenu();
  }

  Future<void> addProjectTag(String path, String tag) async {
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (project == null) return;
    if (project.tags.contains(tag)) return;
    final updated = project.copyWith(tags: [...project.tags, tag]);
    final projects = await ref
        .read(projectRepositoryProvider)
        .upsert(state.managedProjects, updated);
    state = state.copyWith(managedProjects: projects);
    _publishStatusMenu();
  }

  Future<void> removeProjectTag(String path, String tag) async {
    final project = state.managedProjects
        .where((item) => item.path == path)
        .firstOrNull;
    if (project == null) return;
    final updated = project.copyWith(
      tags: project.tags.where((t) => t != tag).toList(),
    );
    final projects = await ref
        .read(projectRepositoryProvider)
        .upsert(state.managedProjects, updated);
    state = state.copyWith(managedProjects: projects);
    _publishStatusMenu();
  }

  Future<void> loadDevices() async {
    await _startDeviceMonitoring();
  }

  String? _androidDeviceProject;
  Timer? _androidDeviceTimer;
  void Function()? _unregisterDeviceTimer;
  int _deviceGeneration = 0;

  void _syncDeviceSource() {
    final selected = _selectedManagedProject;
    final desired = selected?.isNativeAndroid == true ? selected!.path : null;
    if (desired != _androidDeviceProject || selected == null) {
      unawaited(_startDeviceMonitoring());
    }
  }

  Future<void> _monitorAndroidDevices(String path, int generation) async {
    bool current() =>
        ref.mounted &&
        generation == _deviceGeneration &&
        state.selectedManagedProjectPath == path;
    var busy = false;
    Future<void> refresh({bool initial = false}) async {
      if (busy || !current()) return;
      busy = true;
      try {
        final devices = await ref.read(apkInstallServiceProvider).listDevices();
        if (!current()) return;
        _applyDevices([
          for (final device in devices)
            if (device.available)
              {
                'id': device.id,
                'name': device.displayName,
                'platform': 'android',
              },
        ]);
      } catch (error) {
        if (current()) {
          state = state.copyWith(
            devices: const [],
            devicesLoading: false,
            errorMessage: initial ? _message(error) : state.errorMessage,
          );
        }
      } finally {
        busy = false;
      }
    }

    await refresh(initial: true);
    if (!current()) return;
    final timer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(refresh()),
    );
    _androidDeviceTimer = timer;
    _unregisterDeviceTimer = ref.onDispose(timer.cancel);
  }

  Future<void> _startDeviceMonitoring() async {
    if (!ref.mounted) return;
    final path = state.selectedManagedProjectPath;
    final generation = ++_deviceGeneration;
    _androidDeviceTimer?.cancel();
    _unregisterDeviceTimer?.call();
    _unregisterDeviceTimer = null;
    final previous = _androidDeviceProject;
    _androidDeviceProject = _isAndroidProject(path) ? path : null;
    if (previous != _androidDeviceProject) {
      _devicesDiscovered = false;
      state = state.copyWith(devices: const [], devicesLoading: path != null);
    }
    final monitor = ref.read(flutterDeviceMonitorProvider);
    if (path == null) {
      state = state.copyWith(devices: const [], devicesLoading: false);
      return monitor.stop();
    }
    if (_androidDeviceProject != null) {
      await monitor.stop();
      if (generation != _deviceGeneration || !ref.mounted) return;
      return _monitorAndroidDevices(path, generation);
    }
    if (!monitor.isRunning) {
      state = state.copyWith(devicesLoading: true);
    }
    await monitor.start(
      projectPath: path,
      onDevices: (devices) {
        if (ref.mounted && _androidDeviceProject == null) {
          _applyDevices(devices);
        }
      },
      onError: (error) {
        if (!ref.mounted || _androidDeviceProject != null) return;
        final fallbackPath = state.selectedManagedProjectPath;
        if (fallbackPath != null) {
          unawaited(_loadDevicesOnce(fallbackPath));
        }
      },
    );
  }

  bool _loadingDevicesOnce = false;

  Future<void> _loadDevicesOnce(String path) async {
    if (_loadingDevicesOnce) return;
    _loadingDevicesOnce = true;
    try {
      final devices = await ref.read(fvmServiceProvider).listDevices(path);
      if (ref.mounted && state.selectedManagedProjectPath == path) {
        _applyDevices(devices);
      }
    } catch (error) {
      if (ref.mounted && state.selectedManagedProjectPath == path) {
        state = state.copyWith(
          devicesLoading: false,
          errorMessage: _message(error),
        );
      }
    } finally {
      _loadingDevicesOnce = false;
    }
  }

  bool _devicesDiscovered = false;

  String? _availableProjectDevice(FlutterProject project) {
    final id = project.selectedDeviceId;
    if (project.isNativeAndroid != (_androidDeviceProject != null)) return id;
    // An empty list during startup is not yet a completed discovery.
    if (!_devicesDiscovered && state.devices.isEmpty) return id;
    return state.devices.any((device) => device['id'] == id) ? id : null;
  }

  void _applyDevices(List<Map<String, String>> devices) {
    _devicesDiscovered = true;
    final selected = state.selectedDeviceId;
    final available = devices.any((device) => device['id'] == selected);
    if (!state.devicesLoading &&
        (available || selected == null) &&
        state.devices.length == devices.length &&
        devices.asMap().entries.every(
          (entry) => mapEquals(state.devices[entry.key], entry.value),
        )) {
      return;
    }
    state = state.copyWith(
      devices: devices,
      devicesLoading: false,
      selectedDeviceId: available ? selected : null,
    );
    if (selected != null && !available) {
      _updateSelectedProject(
        (project) => project.copyWith(selectedDeviceId: null),
      );
    }
  }

  void selectDevice(String? deviceId) {
    state = state.copyWith(selectedDeviceId: deviceId);
    _updateSelectedProject(
      (project) => project.copyWith(selectedDeviceId: deviceId),
    );
  }

  Future<void> setManagedProjectFvmVersion(
    String projectPath,
    String version,
  ) async {
    if (_isAndroidProject(projectPath)) {
      showError('原生安卓项目不使用 FVM');
      return;
    }
    if (!_ensureFvmReady('切换项目 Flutter 版本')) return;
    if (_hasActiveTasks(projectPath)) {
      state = state.copyWith(errorMessage: '项目存在正在运行的命令，请先结束后再切换 Flutter 版本。');
      return;
    }
    if (version.isNotEmpty &&
        !state.installed.any((sdk) => sdk.name == version)) {
      state = state.copyWith(errorMessage: 'Flutter $version 尚未安装，无法切换。');
      return;
    }
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: version.isEmpty
          ? '正在移除项目 FVM 配置…'
          : '正在为项目设置 Flutter $version…',
    );
    try {
      final fvm = ref.read(fvmServiceProvider);
      if (version.isEmpty) {
        // 移除 FVM 版本（删除 .fvmrc 或 .fvm 目录）
        await fvm.removeProjectVersion(projectPath);
      } else {
        await fvm.setProjectVersion(projectPath: projectPath, version: version);
      }
      // 刷新项目列表
      final projects = state.managedProjects.map((p) {
        if (p.path != projectPath) return p;
        return p.copyWith(fvmVersion: version.isEmpty ? null : version);
      }).toList();
      await ref.read(projectRepositoryProvider).save(projects);
      state = state.copyWith(
        managedProjects: projects,
        statusMessage: version.isEmpty
            ? '已移除 FVM 配置'
            : '项目 FVM 版本已设置为 $version',
      );
      _publishStatusMenu();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  String? _validateBuglyBuild(FlutterProject project, List<String?> flavors) {
    if (state.projectBuildTarget != ProjectBuildTarget.apk) {
      return 'Bugly 符号上传仅支持 Android APK 构建';
    }
    if (state.projectBuildMode != ProjectBuildMode.release) {
      return 'Bugly 符号上传需要选择 release 构建模式';
    }
    if (flavors.any((flavor) => flavor == null)) {
      return '启用 Bugly 上传时，请至少选择一个 Android 渠道';
    }
    final config = project.bugly;
    final requiredValues = {
      'Bugly JAR': config.jarPath,
      'App ID': config.appId,
      'App Key': config.appKey,
      'Bundle ID': config.bundleId,
      'Version': config.version,
      'Build No': config.buildNo,
    };
    for (final entry in requiredValues.entries) {
      if (entry.value.trim().isEmpty) return '请填写 ${entry.key}';
    }
    if (!File(config.jarPath).existsSync()) return 'Bugly JAR 文件不存在';
    return null;
  }

  Future<void> _uploadBuglySymbols(
    FlutterProject project,
    String flavor,
  ) async {
    final config = project.bugly;
    final arguments = [
      '-jar',
      config.jarPath,
      '-appid',
      config.appId,
      '-appkey',
      config.appKey,
      '-bundleid',
      config.bundleId,
      '-version',
      config.version,
      '-buildNo',
      config.buildNo,
      '-platform',
      'Android',
      '-inputSymbol',
      './build/app/intermediates/merged_native_libs/'
          '${flavor}Release/out/lib/arm64-v8a',
      '-inputMapping',
      './build/app/outputs/mapping/${flavor}Release/mapping.txt',
    ];
    final displayArguments = [...arguments];
    displayArguments[displayArguments.indexOf('-appkey') + 1] = '********';
    final taskId = _taskId('build', project.path);
    _appendCommandLog(taskId, '\n[开始上传 Bugly 符号：$flavor]\n');
    final code = await ref
        .read(flutterCommandServiceProvider)
        .runExternal(
          taskId: taskId,
          executable: 'java',
          workingDirectory: project.path,
          arguments: arguments,
          displayArguments: displayArguments,
          onOutput: (output) => _appendCommandLog(taskId, output),
        );
    if (code != 0) throw Exception('Bugly 上传失败：$flavor（退出码 $code）');
    _appendCommandLog(taskId, '\n✅ 上传完成: $flavor\n');
  }

  FlutterProject? get _selectedManagedProject {
    final path = state.selectedManagedProjectPath;
    if (path == null) return null;
    return state.managedProjects
        .where((project) => project.path == path)
        .firstOrNull;
  }

  void _updateSelectedProject(
    FlutterProject Function(FlutterProject project) update, {
    bool persist = true,
  }) {
    final path = state.selectedManagedProjectPath;
    if (path == null) return;
    _updateProjectByPath(path, update, persist: persist);
  }

  void _updateProjectByPath(
    String path,
    FlutterProject Function(FlutterProject project) update, {
    bool persist = true,
  }) {
    final projects = state.managedProjects
        .map((project) => project.path == path ? update(project) : project)
        .toList();
    state = state.copyWith(managedProjects: projects);
    _publishStatusMenu();
    if (persist) {
      unawaited(ref.read(projectRepositoryProvider).save(projects));
    }
  }

  ProjectBuildTarget _defaultBuildTarget(FlutterProject project) {
    if (project.hasAndroid) return ProjectBuildTarget.apk;
    if (project.hasMacos && Platform.isMacOS) return ProjectBuildTarget.macos;
    if (project.hasIos && Platform.isMacOS) return ProjectBuildTarget.ios;
    if (project.hasWindows && Platform.isWindows) {
      return ProjectBuildTarget.windows;
    }
    return ProjectBuildTarget.apk;
  }

  Future<void> setGlobal(String version) async {
    state = state.copyWith(loading: true, errorMessage: null);
    try {
      await ref.read(fvmServiceProvider).setGlobal(version);
      final updated = state.copyWith(globalVersion: version);
      state = updated.copyWith(
        statusMessage: '全局版本已切换为 ${updated.globalFlutterVersion}',
      );
      _publishStatusMenu();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  /// 将 FVM 管理的 Flutter SDK bin 目录设置到系统 PATH。
  ///
  /// [type] 可以是 'default'、'version'、'custom'。
  /// [versionOrPath] 当 type 为 'version' 时是版本号，为 'custom' 时是自定义路径。
  Future<void> setSystemFlutterPath({
    String type = 'default',
    String? versionOrPath,
  }) async {
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在设置系统 Flutter 环境变量…',
    );
    try {
      final fvm = ref.read(fvmServiceProvider);
      final env = ref.read(pubEnvironmentServiceProvider);

      // 获取 FVM 缓存路径
      final cachePath = await fvm.cachePath();

      String flutterBinPath;
      String displayName;

      if (type == 'custom') {
        // 自定义路径
        if (versionOrPath == null || versionOrPath.isEmpty) {
          throw Exception('请输入 Flutter bin 目录路径');
        }
        flutterBinPath = versionOrPath;
        displayName = flutterBinPath;

        // 验证路径是否存在
        final binDir = Directory(flutterBinPath);
        if (!await binDir.exists()) {
          throw Exception('目录不存在: $flutterBinPath');
        }
      } else if (type == 'version') {
        // 指定版本
        if (versionOrPath == null) {
          throw Exception('请选择一个 Flutter 版本');
        }
        flutterBinPath = versionOrPath;
        displayName = 'Flutter $versionOrPath';
      } else {
        // default 模式
        flutterBinPath = 'default';
        displayName = 'FVM Default';
      }

      // 设置系统环境变量
      await env.setSystemFlutterPath(
        fvmCachePath: cachePath,
        flutterBinPath: flutterBinPath,
        type: type,
      );

      state = state.copyWith(
        statusMessage: '已将 $displayName 添加到系统 PATH，新终端即可生效',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> removeFlutterVersion(InstalledSdk sdk) async {
    if (state.removingVersion != null || sdk.name == state.globalVersion) {
      return;
    }
    final removingMessage = '正在删除 Flutter ${sdk.releaseVersion}…';
    state = state.copyWith(
      removingVersion: sdk.name,
      errorMessage: null,
      statusMessage: removingMessage,
    );
    try {
      await ref.read(fvmServiceProvider).removeVersion(sdk.name);
      await refreshInstalled();
      _syncUpdateState();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(
        removingVersion: null,
        statusMessage: state.statusMessage == removingMessage
            ? null
            : state.statusMessage,
      );
    }
  }

  Future<void> refreshFvmCacheSize() async {
    if (!state.fvmInstalled || state.fvmCacheLoading) return;
    state = state.copyWith(fvmCacheLoading: true, errorMessage: null);
    try {
      final size = await ref.read(fvmServiceProvider).cacheSizeBytes();
      state = state.copyWith(
        fvmCacheSizeBytes: size,
        statusMessage: 'FVM 缓存大小已刷新',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(fvmCacheLoading: false);
    }
  }

  Future<void> clearUnusedFvmCache() async {
    if (!state.fvmInstalled || state.fvmCacheClearing) return;
    state = state.copyWith(
      fvmCacheClearing: true,
      errorMessage: null,
      statusMessage: '正在清理 FVM 缓存…',
    );
    try {
      final removedBytes = await ref
          .read(fvmServiceProvider)
          .clearInstalledFlutterCache();
      await refreshInstalled();
      _syncUpdateState();
      state = state.copyWith(
        fvmCacheSizeBytes: 0,
        statusMessage: removedBytes > 0
            ? '已清理 Flutter SDK bin/cache ${_formatBytes(removedBytes)}'
            : '没有可清理的 Flutter SDK bin/cache',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(fvmCacheClearing: false);
    }
  }

  Future<void> openFvmDirectory() async {
    try {
      await ref.read(fvmServiceProvider).openFvmDirectory();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openGlobalFlutterDirectory() async {
    try {
      await ref.read(fvmServiceProvider).openGlobalFlutterDirectory();
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> openInstalledFlutterDirectory(String path) async {
    try {
      await ref.read(fvmServiceProvider).openFlutterDirectory(path);
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    }
  }

  Future<void> useDomesticMirror() => setMirror('flutter-io');

  Future<void> restoreDefaultEnvironment() => setMirror('official');

  Future<void> setMirror(String mirrorId) async {
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      statusMessage: '正在切换下载源…',
    );
    try {
      await ref.read(pubEnvironmentServiceProvider).setMirror(mirrorId);
      state = state.copyWith(
        mirrorId: mirrorId,
        useDomesticMirror: mirrorId != 'official',
        statusMessage: '下载源已切换',
      );
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> testMirror(String mirrorId) async {
    final results = Map<String, int>.from(state.mirrorTestResults);
    results.remove(mirrorId);
    state = state.copyWith(mirrorTestResults: results);
    final ms = await ref
        .read(pubEnvironmentServiceProvider)
        .testMirror(mirrorId);
    results[mirrorId] = ms;
    state = state.copyWith(mirrorTestResults: Map.from(results));
  }

  Future<void> testAllMirrors() async {
    state = state.copyWith(mirrorTestResults: {});
    for (final mirror in PubEnvironmentService.mirrors) {
      final ms = await ref
          .read(pubEnvironmentServiceProvider)
          .testMirror(mirror.id);
      final results = Map<String, int>.from(state.mirrorTestResults);
      results[mirror.id] = ms;
      state = state.copyWith(mirrorTestResults: results);
    }
  }

  Future<bool> switchToFastestAvailableMirror() async {
    if (state.loading) return false;
    state = state.copyWith(
      loading: true,
      errorMessage: null,
      mirrorTestResults: {},
      statusMessage: '正在测试全部下载源…',
    );
    try {
      final environment = ref.read(pubEnvironmentServiceProvider);
      final latencies = await Future.wait(
        PubEnvironmentService.mirrors.map(
          (mirror) async =>
              MapEntry(mirror.id, await environment.testMirror(mirror.id)),
        ),
      );
      final results = Map<String, int>.fromEntries(latencies);
      state = state.copyWith(mirrorTestResults: results);
      final available = latencies.where((entry) => entry.value >= 0).toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      if (available.isEmpty) {
        state = state.copyWith(
          errorMessage: '所有 Pub 下载源都无法访问，请检查系统时间、代理、TLS 证书或防火墙。',
        );
        return false;
      }

      final fastest = available.first;
      await environment.setMirror(fastest.key);
      final option = PubEnvironmentService.mirrors
          .where((mirror) => mirror.id == fastest.key)
          .first;
      state = state.copyWith(
        mirrorId: fastest.key,
        useDomesticMirror: fastest.key != 'official',
        statusMessage: '已切换到 ${option.name}（${fastest.value}ms）',
      );
      return true;
    } catch (error) {
      state = state.copyWith(errorMessage: _message(error));
      return false;
    } finally {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> ignoreFvmUpdate() async {
    final version = state.latestFvmVersion;
    if (version == null) return;
    await ref.read(pubEnvironmentServiceProvider).ignoreFvmVersion(version);
    state = state.copyWith(
      hasFvmUpdate: false,
      updateNotice: null,
      statusMessage: '已忽略 FVM $version 更新提醒',
    );
  }

  Future<void> ignoreFlutterUpdate() async {
    final version = state.latestFlutterVersion;
    if (version == null) return;
    await ref.read(pubEnvironmentServiceProvider).ignoreFlutterVersion(version);
    state = state.copyWith(
      hasFlutterUpdate: false,
      updateNotice: null,
      statusMessage: '已忽略 Flutter $version 更新提醒',
    );
  }

  String _message(Object error) =>
      error.toString().replaceFirst('Exception: ', '');

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unitIndex = 0;
    while (value >= 1024 && unitIndex < units.length - 1) {
      value /= 1024;
      unitIndex++;
    }
    final digits = value >= 10 || unitIndex == 0 ? 0 : 1;
    return '${value.toStringAsFixed(digits)} ${units[unitIndex]}';
  }

  void _syncUpdateState({bool showNotice = false}) {
    final environment = ref.read(pubEnvironmentServiceProvider);
    final latestFvm = state.latestFvmVersion;
    final latestFlutter = state.latestFlutterVersion;
    final hasFvmUpdate =
        state.fvmInstalled &&
        latestFvm != null &&
        latestFvm != environment.ignoredFvmVersion &&
        state.fvmVersion != null &&
        _isNewer(latestFvm, state.fvmVersion!);
    final hasFlutterUpdate =
        latestFlutter != null &&
        latestFlutter != environment.ignoredFlutterVersion &&
        !state.installed.any((sdk) => sdk.flutterVersion == latestFlutter);
    final updates = <String>[
      if (hasFlutterUpdate) 'Flutter $latestFlutter',
      if (hasFvmUpdate) 'FVM $latestFvm',
    ];
    state = state.copyWith(
      hasFvmUpdate: hasFvmUpdate,
      hasFlutterUpdate: hasFlutterUpdate,
      updateNotice: showNotice && updates.isNotEmpty
          ? '发现新版本：${updates.join('、')}'
          : state.updateNotice,
    );
  }

  bool _isNewer(String latest, String current) {
    try {
      return Version.parse(latest) > Version.parse(current);
    } on FormatException {
      return latest != current;
    }
  }

  int _compareInstalledSdks(InstalledSdk left, InstalledSdk right) {
    final leftVersion = _tryParseVersion(left.flutterVersion);
    final rightVersion = _tryParseVersion(right.flutterVersion);
    if (leftVersion != null && rightVersion != null) {
      final byVersion = rightVersion.compareTo(leftVersion);
      return byVersion != 0 ? byVersion : left.name.compareTo(right.name);
    }
    if (leftVersion != null) return -1;
    if (rightVersion != null) return 1;
    return right.flutterVersion.compareTo(left.flutterVersion);
  }

  Version? _tryParseVersion(String value) {
    try {
      return Version.parse(value);
    } on FormatException {
      return null;
    }
  }

  FlutterProject? get selectedManagedProject => _selectedManagedProject;

  DistributionUpload? _pgyerUpload;
  DistributionUpload? _firUpload;

  // Requests can still be active at 0% (credentials) or 100% (server response).
  DistributionUpload? get pgyerUpload => _pgyerUpload;
  DistributionUpload? get firUpload => _firUpload;
  bool get pgyerFileSent =>
      state.pgyerUploadProgress >= PgyerService.fileSentProgress;
  bool get firFileSent => state.firUploadProgress >= 1;

  String get _effectivePgyerApiKey {
    final project = _selectedManagedProject;
    if (project != null && project.pgyer.apiKey.isNotEmpty) {
      return project.pgyer.apiKey;
    }
    return ref.read(pubEnvironmentServiceProvider).globalPgyerApiKey;
  }

  String get _effectiveFirApiToken {
    final project = _selectedManagedProject;
    if (project != null && project.fir.apiToken.isNotEmpty) {
      return project.fir.apiToken;
    }
    return ref.read(pubEnvironmentServiceProvider).globalFirApiToken;
  }

  Future<void> uploadToPgyer(String filePath) async {
    if (_pgyerUpload != null) return;
    final project = _selectedManagedProject;
    final apiKey = _effectivePgyerApiKey;
    if (apiKey.isEmpty) {
      state = state.copyWith(
        errorMessage: '请先配置蒲公英 API Key（可在设置页面配置全局 Key，或在项目中配置）',
      );
      return;
    }

    final upload = _pgyerUpload = DistributionUpload._(filePath);
    final token = upload._token;
    final unregister = ref.onDispose(token.cancel);
    state = state.copyWith(
      pgyerUploadProgress: 0,
      pgyerUploadPhase: '准备上传',
      pgyerUploadResult: null,
      statusMessage: null,
      errorMessage: null,
    );

    try {
      final result = await ref
          .read(pgyerServiceProvider)
          .uploadApp(
            apiKey: apiKey,
            filePath: filePath,
            installType: project?.pgyer.installType ?? PgyerInstallType.public,
            installPassword:
                project?.pgyer.installType == PgyerInstallType.password
                ? project?.pgyer.installPassword
                : null,
            updateDescription: project?.pgyer.updateDescription,
            cancelToken: token,
            onProgress: (progress, phase) {
              if (token.isCancelled || upload != _pgyerUpload) return;
              state = state.copyWith(
                pgyerUploadProgress: progress,
                pgyerUploadPhase: phase,
              );
            },
          );
      if (token.isCancelled || upload != _pgyerUpload) return;

      final pgyerShortcut = Uri.tryParse(
        result.downloadUrl,
      )?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
      if (project != null &&
          pgyerShortcut != null &&
          pgyerShortcut.isNotEmpty) {
        _updateProjectByPath(
          project.path,
          (current) => current.copyWith(
            pgyer: current.pgyer.copyWith(buildShortcutUrl: pgyerShortcut),
          ),
        );
      }

      state = state.copyWith(
        pgyerUploadProgress: 1.0,
        pgyerUploadPhase: '上传完成',
        pgyerUploadResult: result.downloadUrl,
        statusMessage: '蒲公英上传完成: ${result.buildName} ${result.buildVersion}',
      );
    } catch (error) {
      if (token.isCancelled || upload != _pgyerUpload) return;
      if (error is DioException && CancelToken.isCancel(error)) {
        cancelPgyerUpload(upload);
        return;
      }
      state = state.copyWith(
        pgyerUploadProgress: 0,
        pgyerUploadPhase: '',
        errorMessage: '蒲公英上传失败: ${_message(error)}',
      );
    } finally {
      unregister();
      if (upload == _pgyerUpload) _pgyerUpload = null;
      upload._finished.complete();
    }
  }

  void cancelPgyerUpload(DistributionUpload upload) {
    if (upload != _pgyerUpload) return;
    _pgyerUpload = null;
    upload._token.cancel();
    state = state.copyWith(
      pgyerUploadProgress: 0,
      pgyerUploadPhase: '',
      pgyerUploadResult: null,
      statusMessage: pgyerFileSent ? '已停止等待蒲公英发布结果，请在平台确认是否已发布' : '已取消蒲公英上传',
    );
  }

  void updatePgyerConfig(PgyerConfig config) {
    _updateSelectedProject((project) => project.copyWith(pgyer: config));
  }

  void clearPgyerUploadResult() {
    state = state.copyWith(
      pgyerUploadProgress: 0,
      pgyerUploadPhase: '',
      pgyerUploadResult: null,
    );
  }

  Future<void> uploadToFir(String filePath) async {
    if (_firUpload != null) return;
    final project = _selectedManagedProject;
    final apiToken = _effectiveFirApiToken;
    if (apiToken.isEmpty) {
      state = state.copyWith(
        errorMessage: '请先配置 fir.im API Token（可在设置页面配置全局 Token，或在项目中配置）',
      );
      return;
    }

    final appName = project?.fir.appName.isNotEmpty == true
        ? project!.fir.appName
        : project?.displayName ?? 'App';
    final bundleId = project?.fir.bundleId.isNotEmpty == true
        ? project!.fir.bundleId
        : project?.bugly.bundleId ?? '';
    if (bundleId.isEmpty) {
      state = state.copyWith(errorMessage: '请先配置 Bundle ID');
      return;
    }

    final upload = _firUpload = DistributionUpload._(filePath);
    final token = upload._token;
    final unregister = ref.onDispose(token.cancel);
    state = state.copyWith(
      firUploadProgress: 0,
      firUploadPhase: '准备上传',
      firUploadResult: null,
      statusMessage: null,
      errorMessage: null,
    );

    try {
      final result = await ref
          .read(firServiceProvider)
          .uploadApp(
            apiToken: apiToken,
            filePath: filePath,
            appName: appName,
            bundleId: bundleId,
            version: project?.bugly.version.isNotEmpty == true
                ? project!.bugly.version
                : '1.0.0',
            build: project?.bugly.buildNo.isNotEmpty == true
                ? project!.bugly.buildNo
                : '1',
            changelog: project?.fir.changelog,
            cancelToken: token,
            onProgress: (progress, phase) {
              if (token.isCancelled || upload != _firUpload) return;
              state = state.copyWith(
                firUploadProgress: progress,
                firUploadPhase: phase,
              );
            },
          );
      if (token.isCancelled || upload != _firUpload) return;

      final shortCode = Uri.tryParse(
        result.downloadUrl,
      )?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
      if (project != null && shortCode != null && shortCode.isNotEmpty) {
        _updateProjectByPath(
          project.path,
          (current) =>
              current.copyWith(fir: current.fir.copyWith(shortCode: shortCode)),
        );
      }

      state = state.copyWith(
        firUploadProgress: 1.0,
        firUploadPhase: '上传完成',
        firUploadResult: result.downloadUrl,
        statusMessage: 'fir.im 上传完成: ${result.appName} ${result.version}',
      );
    } catch (error) {
      if (token.isCancelled || upload != _firUpload) return;
      if (error is DioException && CancelToken.isCancel(error)) {
        cancelFirUpload(upload);
        return;
      }
      state = state.copyWith(
        firUploadProgress: 0,
        firUploadPhase: '',
        errorMessage: 'fir.im 上传失败: ${_message(error)}',
      );
    } finally {
      unregister();
      if (upload == _firUpload) _firUpload = null;
      upload._finished.complete();
    }
  }

  void cancelFirUpload(DistributionUpload upload) {
    if (upload != _firUpload) return;
    _firUpload = null;
    upload._token.cancel();
    state = state.copyWith(
      firUploadProgress: 0,
      firUploadPhase: '',
      firUploadResult: null,
      statusMessage: firFileSent
          ? '已停止等待 fir.im 上传结果，请在平台确认是否已上传'
          : '已取消 fir.im 上传',
    );
  }

  void updateFirConfig(FirConfig config) {
    _updateSelectedProject((project) => project.copyWith(fir: config));
  }

  void clearFirUploadResult() {
    state = state.copyWith(
      firUploadProgress: 0,
      firUploadPhase: '',
      firUploadResult: null,
    );
  }

  Future<void> setGlobalPgyerApiKey(String apiKey) async {
    await ref.read(pubEnvironmentServiceProvider).setGlobalPgyerApiKey(apiKey);
    if (ref.mounted) {
      ref.invalidate(
        globalDistributionConfiguredProvider(LocalDistributionChannel.pgyer),
      );
    }
  }

  Future<void> setGlobalFirApiToken(String apiToken) async {
    await ref
        .read(pubEnvironmentServiceProvider)
        .setGlobalFirApiToken(apiToken);
    if (ref.mounted) {
      ref.invalidate(
        globalDistributionConfiguredProvider(LocalDistributionChannel.fir),
      );
    }
  }

  Future<void> setInnoCompilerPath(String path) async {
    await ref.read(pubEnvironmentServiceProvider).setInnoCompilerPath(path);
  }
}
