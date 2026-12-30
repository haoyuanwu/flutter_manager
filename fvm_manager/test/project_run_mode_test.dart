import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_manager/src/app.dart';
import 'package:flutter_manager/src/data/apk_install_service.dart';
import 'package:flutter_manager/src/data/build_history_repository.dart';
import 'package:flutter_manager/src/data/local_project_service.dart';
import 'package:flutter_manager/src/data/native_android_service.dart';
import 'package:flutter_manager/src/data/flutter_command_service.dart';
import 'package:flutter_manager/src/data/fvm_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/project_repository.dart';
import 'package:flutter_manager/src/data/pub_environment_service.dart';
import 'package:flutter_manager/src/domain/models.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_manager/src/presentation/providers.dart';

class _Repository extends ProjectRepository {
  @override
  Future<void> save(List<FlutterProject> projects) async {}
}

class _NativeController extends FvmController {
  _NativeController(this.project);
  final FlutterProject project;
  @override
  FvmState build() => FvmState(
    autoOpenConsoleWindow: false,
    buildOpensConsoleWindow: false,
    selectedManagedProjectPath: project.path,
    managedProjects: [project],
    projectBuildTarget: ProjectBuildTarget.apk,
    selectedDeviceId: 'phone-1',
    devices: const [
      {'name': 'Pixel', 'id': 'phone-1', 'platform': 'android'},
    ],
  );

  @override
  Future<void> initialize() async {}
}

class _Controller extends FvmController {
  final openedTabs = <String>[];

  @override
  Future<void> openConsoleTabWindow(String tabId) async =>
      openedTabs.add(tabId);

  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    autoOpenConsoleWindow: false,
    buildOpensConsoleWindow: false,
    installed: const [
      InstalledSdk(
        name: 'stable',
        flutterVersion: '3.47.5',
        dartVersion: '3.13.5',
        directory: '/unused',
      ),
    ],
    managedProjects: [
      FlutterProject(
        name: 'demo',
        path: '/tmp/mode-test',
        lastOpened: DateTime(2026),
      ),
    ],
    selectedManagedProjectPath: '/tmp/mode-test',
    selectedDeviceId: 'device-id',
    devices: const [
      {'id': 'device-id', 'name': '手机', 'platform': 'android'},
      {'id': 'desktop-id', 'name': '桌面', 'platform': 'macos'},
    ],
    selectedAndroidFlavors: const ['prod'],
  );
  @override
  Future<void> initialize() async {}
}

class _Commands extends FlutterCommandService {
  _Commands() : super(FvmService(PubEnvironmentService()), ProcessRunner());
  final arguments = <List<String>>[];
  final completions = <Completer<int>>[];
  final outputs = <void Function(String)>[];
  final taskIds = <String>[];
  final stoppedTasks = <String>[];
  final secondStarted = Completer<void>();
  var hotCalls = 0;
  @override
  Future<int> run({
    required String taskId,
    required String projectPath,
    required List<String> arguments,
    required void Function(String) onOutput,
  }) {
    this.arguments.add(arguments);
    taskIds.add(taskId);
    outputs.add(onOutput);
    final completion = Completer<int>();
    completions.add(completion);
    if (completions.length == 2) secondStarted.complete();
    return completion.future;
  }

  @override
  Future<void> stop(String taskId, {bool gracefulFlutterRun = false}) async {
    stoppedTasks.add(taskId);
    completions[taskIds.lastIndexOf(taskId)].complete(0);
  }

  @override
  Future<void> hotReload(String taskId) async {
    hotCalls++;
  }

  @override
  Future<void> hotRestart(String taskId) async {
    hotCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('native Android', () {
    test('uses module tasks with and without product flavors', () {
      final project = FlutterProject(
        name: 'demo',
        path: '/demo',
        lastOpened: DateTime(2026),
        nativeAndroidModule: 'clients:phone',
        hasAndroid: true,
      );
      final variant = AndroidVariant.selected(project, [], 'release').single;
      expect(
        variant.task(project, ProjectBuildTarget.apk).first,
        ':clients:phone:assembleRelease',
      );
      expect(
        variant.task(project, ProjectBuildTarget.appbundle).first,
        ':clients:phone:bundleRelease',
      );
      expect(AndroidVariant.clean(project).first, ':clients:phone:clean');
      expect(
        variant
            .task(
              project.copyWith(nativeAndroidModule: ''),
              ProjectBuildTarget.apk,
            )
            .first,
        ':assembleRelease',
      );
      expect(
        () => variant.task(project, ProjectBuildTarget.macos),
        throwsException,
      );
      expect(
        () => const AndroidVariant(
          '',
          'profile',
        ).task(project, ProjectBuildTarget.apk),
        throwsException,
      );
      expect(
        () => const AndroidVariant(
          'missing',
          'debug',
        ).task(project, ProjectBuildTarget.apk),
        throwsException,
      );
    });

    test(
      'configured flavors require an explicit build choice, even for one channel',
      () {
        final project = FlutterProject(
          name: 'demo',
          path: '/demo',
          lastOpened: DateTime(2026),
          nativeAndroidModule: 'app',
          hasAndroid: true,
          androidFlavors: const ['store'],
        );
        expect(
          () => AndroidVariant.selected(project, [], 'release'),
          throwsA(predicate((e) => e.toString().contains('至少选择一个'))),
        );
        expect(
          () => const AndroidVariant(
            '',
            'release',
          ).task(project, ProjectBuildTarget.apk),
          throwsException,
        );
        final chosen = AndroidVariant.selected(project, [
          'store',
        ], 'release').single;
        expect(
          chosen.task(project, ProjectBuildTarget.apk).first,
          ':app:assembleStoreRelease',
        );
      },
    );

    testWidgets(
      'labels native projects and separates run flavor from multi-channel builds',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1400, 980);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final controller = _NativeController(
          FlutterProject(
            name: 'Native Demo',
            path: '/tmp/native-demo',
            lastOpened: DateTime(2026),
            nativeAndroidModule: 'app',
            hasAndroid: true,
            androidFlavors: const ['china', 'global'],
            androidBuildTypes: const ['debug', 'release'],
            bugly: const BuglyUploadConfig(
              bundleId: 'com.example.nativeapp',
              version: '2.1',
              buildNo: '17',
            ),
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              projectRepositoryProvider.overrideWithValue(_Repository()),
              fvmControllerProvider.overrideWith(() => controller),
            ],
            child: const FvmManagerApp(),
          ),
        );
        await tester.tap(find.text('项目管理'));
        await tester.pumpAndSettle();
        expect(find.text('原生安卓'), findsNWidgets(2));
        for (final label in [
          'Flutter Run',
          '项目 Flutter',
          '热重载',
          '热重启',
          'Pub Get',
          'DevTools',
          '管理依赖',
          '默认 Flutter',
        ]) {
          expect(find.text(label), findsNothing, reason: label);
        }
        expect(find.text('运行应用'), findsOneWidget);
        expect(find.text('versionName'), findsOneWidget);
        expect(find.text('versionCode'), findsOneWidget);
        expect(find.text('运行渠道'), findsOneWidget);
        expect(find.text('Gradle Clean'), findsOneWidget);
        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder);
          await tester.tap(finder);
          await tester.pumpAndSettle();
        }

        await tap(
          find.ancestor(
            of: find.text('请选择一个渠道'),
            matching: find.byType(DropdownButtonFormField<String>),
          ),
        );
        await tap(find.text('china').last);
        await tap(find.text('构建与打包'));
        expect(find.text('Android 目标架构'), findsNothing);
        expect(find.text('构建前执行 Gradle Clean'), findsOneWidget);
        expect(find.text('使用自定义 runCommand 工作流'), findsNothing);
        FilledButton buildButton() => tester.widget<FilledButton>(
          find.ancestor(
            of: find.text('开始构建'),
            matching: find.byWidgetPredicate((w) => w is FilledButton),
          ),
        );
        expect(find.text('请至少选择一个打包渠道'), findsOneWidget);
        expect(buildButton().onPressed, isNull);
        await tap(find.widgetWithText(FilterChip, 'global'));
        expect(buildButton().onPressed, isNotNull);
        expect(controller.selectedManagedProject!.runFlavor, 'china');
        await tap(find.widgetWithText(FilterChip, 'china'));
        expect(controller.selectedManagedProject!.selectedFlavors, [
          'global',
          'china',
        ]);
        expect(controller.selectedManagedProject!.runFlavor, 'china');
        expect(find.text('连续构建 2 个渠道'), findsOneWidget);
        await tap(find.widgetWithText(FilterChip, 'china'));
        await tap(find.widgetWithText(FilterChip, 'global'));
        expect(buildButton().onPressed, isNull);
        expect(controller.selectedManagedProject!.runFlavor, 'china');
        tester.view.physicalSize = const Size(980, 800);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    group('wrapper and ADB subprocesses', () {
      late Directory directory;
      late ProviderContainer container;
      late FvmController controller;
      late BuildHistoryRepository history;
      late File trace;
      FvmState state() => container.read(fvmControllerProvider);
      Future<void> waitForLog(String text) async {
        for (var retry = 0; retry < 150; retry++) {
          if (state().commandLog.contains(text)) return;
          if (state().errorMessage != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        fail('Missing $text, ${state().errorMessage} ${state().commandLog}');
      }

      setUp(() async {
        directory = await Directory.systemTemp.createTemp(
          'native android run ',
        );
        final path = directory.path;
        trace = File('$path/calls.txt');
        await File('$path/settings.gradle').writeAsString("include ':app'");
        await Directory('$path/app').create();
        await File('$path/app/build.gradle').writeAsString("""
android {
 defaultConfig { applicationId 'com.example.demo' }
 productFlavors { dev { } prod { } }
}
""");
        await File('$path/gradlew').writeAsString(r'''
set -e
echo "$1" >> calls.txt
echo "gradle $1"
case "$1" in
  :app:assembleProdDebug)
    d=app/build/outputs/apk/prod/debug
    mkdir -p "$d"
    echo 'simulated' > "$d/my package.apk"
    echo '{"variantName":"prodDebug","applicationId":"com.example.demo.prod.debug","elements":[{"filters":[],"outputFile":"my package.apk"}]}' > "$d/output-metadata.json"
    ;;
  :app:bundle*Release)
    d=app/build/outputs/bundle
    mkdir -p "$d"
    echo "$1" > "$d/$1.aab"
    ;;
esac
''');
        final adb = await File('$path/adb').writeAsString(r'''#!/bin/sh
echo "$*" >> "$(dirname "$0")/calls.txt"
if [ "$1" = devices ]; then
  echo "phone-1 device model:Pixel_8"
  echo "other unauthorized"
  exit 0
fi
[ "$1" = "-s" ] && [ "$2" = "phone-1" ] || exit 10
case "$3 $4" in
  "install -r") [ "$#" = 5 ] && [ -f "$5" ] || exit 11; echo "Success";;
  "shell cmd")
    [ "$5 $6" = "package resolve-activity" ] || exit 13
    if [ -f launcher.txt ]; then cat launcher.txt; exit 0; fi
    echo "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false"
    echo "com.example.demo.prod.debug/com.example.ui.EntryActivity"
    ;;
  "shell am")
    if [ "$5" = start ]; then
      case "$*" in
        *" -n com.example.demo.prod.debug/"*) echo "Status: ok";;
        *) echo "Error: Activity not started, unable to resolve Intent";;
      esac
    else
      [ "$5" = force-stop ] || exit 14
    fi
    ;;
  "shell pidof") echo "9876";;
  "logcat --pid=9876") echo "Logcat output from phone"; exec sleep 30;;
  *) exit 12;;
esac
''');
        await Process.run('chmod', ['+x', adb.path]);
        final project = await LocalProjectService().inspectProject(path);
        controller = _NativeController(project);
        history = BuildHistoryRepository(
          storageFile: File('$path/history.json'),
        );
        container = ProviderContainer(
          overrides: [
            fvmControllerProvider.overrideWith(() => controller),
            projectRepositoryProvider.overrideWithValue(_Repository()),
            buildHistoryRepositoryProvider.overrideWithValue(history),
            apkInstallServiceProvider.overrideWith(
              (ref) => ApkInstallService(
                ref.read(processRunnerProvider),
                ref.read(pubEnvironmentServiceProvider),
                adbExecutable: adb.path,
              ),
            ),
          ],
        );
        container.read(fvmControllerProvider);
      });
      tearDown(() async {
        await container.read(processRunnerProvider).stopAll();
        container.dispose();
        await directory.delete(recursive: true);
      });
      test(
        'runs one selected flavor and stops only its package and Logcat',
        () async {
          await controller.loadDevices();
          expect(state().devices.single['id'], 'phone-1');
          expect(state().fvmInstalled, isFalse);
          await controller.runManagedProject();
          expect(state().errorMessage, contains('渠道'));
          controller.selectAndroidRunFlavor('prod');
          controller.toggleAndroidFlavor('dev');
          await File(
            '${directory.path}/app/build/outputs/apk/dev/debug/output-metadata.json',
          ).create(recursive: true).then((file) => file.writeAsString('{'));
          final running = controller.runManagedProject();
          await waitForLog('Logcat output from phone');
          expect(state().commandLog, contains('gradle :app:assembleProdDebug'));
          expect(controller.selectedRunSupportsHotActions, isFalse);
          expect(state().commandLog, contains('com.example.demo.prod.debug'));
          await controller.stopSelectedRun();
          await running.timeout(const Duration(seconds: 6));
          expect(state().commandRunning, isFalse);
          expect(state().errorMessage, isNull);
          final calls = await trace.readAsString();
          expect(calls, contains('-s phone-1 install -r'));
          expect(
            calls,
            contains('-s phone-1 shell cmd package resolve-activity --brief'),
          );
          expect(
            calls.indexOf('install -r'),
            lessThan(calls.indexOf('resolve-activity')),
          );
          expect(
            calls.indexOf('resolve-activity'),
            lessThan(calls.indexOf('am start')),
          );
          expect(
            calls,
            contains(
              'android.intent.category.LAUNCHER -p com.example.demo.prod.debug',
            ),
          );
          expect(
            calls,
            contains(
              'android.intent.category.LAUNCHER -n com.example.demo.prod.debug/com.example.ui.EntryActivity',
            ),
          );
          expect(calls, contains('logcat --pid=9876'));
          expect(
            calls,
            contains(
              '-s phone-1 shell am force-stop com.example.demo.prod.debug',
            ),
          );
          expect(calls, isNot(contains('assembleDev')));
        },
      );
      test(
        'starts the resolved short activity alias for the installed variant',
        () async {
          await File(
            '${directory.path}/launcher.txt',
          ).writeAsString('com.example.demo.prod.debug/.LauncherAlias\r\n');
          controller.selectAndroidRunFlavor('prod');
          final running = controller.runManagedProject();
          await waitForLog('Logcat output from phone');
          await controller.stopSelectedRun();
          await running.timeout(const Duration(seconds: 6));
          expect(
            await trace.readAsString(),
            contains(' -n com.example.demo.prod.debug/.LauncherAlias'),
          );
        },
      );
      for (final response in [
        'No activity found',
        'android/com.android.internal.app.ResolverActivity',
      ]) {
        test(
          'does not start another app or follow Logcat for $response',
          () async {
            await File(
              '${directory.path}/launcher.txt',
            ).writeAsString(response);
            controller.selectAndroidRunFlavor('prod');
            await controller.runManagedProject().timeout(
              const Duration(seconds: 6),
            );
            expect(state().errorMessage, contains('启动入口'));
            expect(state().commandRunning, isFalse);
            final calls = await trace.readAsString();
            expect(calls, contains('resolve-activity'));
            expect(calls, isNot(contains('am start')));
            expect(calls, isNot(contains('force-stop')));
            expect(calls, isNot(contains('logcat')));
          },
        );
      }
      test(
        'requires a build flavor before clean, history or any Gradle task',
        () async {
          controller.selectAndroidRunFlavor('prod');
          controller.setCleanBeforeBuild(true);
          for (final target in [
            ProjectBuildTarget.apk,
            ProjectBuildTarget.appbundle,
          ]) {
            controller.selectProjectBuildTarget(target);
            await controller.buildManagedProject();
            expect(state().errorMessage, contains('至少选择一个'));
            expect(state().commandRunning, isFalse);
            expect(await trace.exists(), isFalse);
            expect((await history.load()).sessions, isEmpty);
          }
        },
      );
      test('one build selection does not become the run flavor', () async {
        controller.toggleAndroidFlavor('dev');
        expect(controller.selectedManagedProject!.runFlavor, isNull);
        await controller.runManagedProject();
        expect(state().errorMessage, contains('运行渠道'));
        expect(await trace.exists(), isFalse);
      });
      test(
        'batches AAB channels in order and records Gradle output without FVM',
        () async {
          controller.selectProjectBuildTarget(ProjectBuildTarget.appbundle);
          controller.toggleAndroidFlavor('prod');
          controller.toggleAndroidFlavor('dev');
          controller.setCleanBeforeBuild(true);
          await Future.wait([
            controller.buildManagedProject(),
            controller.buildManagedProject(),
          ]);
          expect(state().errorMessage, isNull);
          expect(await trace.readAsLines(), [
            ':app:clean',
            ':app:bundleProdRelease',
            ':app:bundleDevRelease',
          ]);
          final snapshot = await history.load();
          expect(snapshot.sessions.single.flavors, ['prod', 'dev']);
          expect(snapshot.sessions.single.flutterVersion, isNull);
          expect(
            snapshot.sessions.single.commands.first,
            startsWith('gradlew :app:clean'),
          );
          expect(snapshot.artifacts, hasLength(2));
          expect(state().commandLog, contains('gradle :app:bundleDevRelease'));
        },
      );
      test('does not launch or install if Gradle fails', () async {
        await File(
          '${directory.path}/gradlew',
        ).writeAsString('echo compilation-failed >&2\nexit 7\n');
        controller.selectAndroidRunFlavor('dev');
        await controller.runManagedProject();
        expect(state().errorMessage, contains('退出码 7'));
        expect(state().commandLog, contains('compilation-failed'));
        expect(await trace.readAsString(), isNot(contains('install')));
      });
      test('requires a connected authorized device before building', () async {
        controller.selectAndroidRunFlavor('prod');
        controller.selectDevice('other');
        await controller.runManagedProject();
        expect(state().errorMessage, contains('未授权'));
        expect(await trace.readAsLines(), ['devices -l']);
      });
      test(
        'does not install an arbitrary split APK or select a different flavor',
        () async {
          await File('${directory.path}/gradlew').writeAsString(r'''
d=app/build/outputs/apk/dev/debug
mkdir -p "$d"
echo 'apk' > "$d/only.apk"
echo '{"variantName":"devDebug","applicationId":"com.example.dev","elements":[{"filters":[{"filterType":"ABI","value":"x86"}],"outputFile":"only.apk"}]}' > "$d/output-metadata.json"
''');
          controller.selectAndroidRunFlavor('dev');
          await controller.runManagedProject();
          expect(state().errorMessage, contains('通用 APK'));
          expect(await trace.readAsString(), isNot(contains('install')));
        },
      );
      test('builds a plain APK without any flavors or SDK selection', () async {
        await File('${directory.path}/app/build.gradle').writeAsString(
          "android { defaultConfig { applicationId 'com.example.demo' } }",
        );
        await controller.refreshManagedProject();
        controller.selectProjectBuildMode(ProjectBuildMode.debug);
        await controller.buildManagedProject();
        expect(state().errorMessage, isNull);
        // 刷新项目会异步探测设备。仅排除这条查询，安装、启动或额外的构建仍应失败。
        final calls = await trace.readAsLines();
        expect(calls.where((call) => call != 'devices -l'), [
          ':app:assembleDebug',
        ]);
        expect((await history.load()).sessions.single.flavors, isEmpty);
      });
    }, skip: Platform.isWindows);
  });
  for (final mode in ProjectRunMode.values) {
    test(
      'run uses ${mode.name}, keeps device/flavor, and locks mode during execution',
      () async {
        final commands = _Commands();
        final container = ProviderContainer(
          overrides: [
            fvmControllerProvider.overrideWith(_Controller.new),
            flutterCommandServiceProvider.overrideWithValue(commands),
          ],
        );
        addTearDown(container.dispose);
        final controller = container.read(fvmControllerProvider.notifier);
        if (mode == ProjectRunMode.release) {
          controller.selectProjectRunMode(mode);
        }
        final running = controller.runManagedProject();
        expect(commands.arguments.single, [
          'run',
          '--${mode.name}',
          '-d',
          'device-id',
          '--flavor',
          'prod',
        ]);
        expect(
          controller.selectedRunSupportsHotActions,
          mode == ProjectRunMode.debug,
        );
        controller.selectProjectRunMode(
          mode == ProjectRunMode.debug
              ? ProjectRunMode.release
              : ProjectRunMode.debug,
        );
        expect(
          container.read(projectRunModesProvider)['/tmp/mode-test'] ??
              ProjectRunMode.debug,
          mode,
        );
        await controller.hotReloadManagedProject();
        await controller.hotRestartManagedProject();
        expect(commands.hotCalls, mode == ProjectRunMode.debug ? 2 : 0);
        final rerunning = controller.rerunManagedProject();
        await commands.secondStarted.future;
        expect(commands.arguments.last[1], '--${mode.name}');
        commands.completions.last.complete(0);
        await rerunning;
        await running;
        expect(
          container.read(fvmControllerProvider).projectBuildMode,
          ProjectBuildMode.release,
        );
      },
    );
  }

  test('hot reload and stop clear only the current run log', () async {
    final commands = _Commands();
    final container = ProviderContainer(
      overrides: [
        fvmControllerProvider.overrideWith(_Controller.new),
        flutterCommandServiceProvider.overrideWithValue(commands),
        projectRepositoryProvider.overrideWithValue(_Repository()),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(fvmControllerProvider.notifier);
    String currentLog() => container.read(fvmControllerProvider).commandLog;

    final phone = controller.runManagedProject();
    commands.outputs.first('手机日志');
    controller.selectDevice('desktop-id');
    final desktop = controller.runManagedProject();
    commands.outputs.last('桌面旧日志');
    await controller.hotReloadManagedProject();
    expect(currentLog(), contains('热重载 已触发'));
    expect(currentLog(), isNot(contains('桌面旧日志')));
    commands.outputs.last('热重载后的新输出');
    expect(currentLog(), contains('热重载后的新输出'));

    await controller.stopProjectCommand(commands.taskIds.last);
    await desktop;
    expect(currentLog(), isEmpty);
    controller.selectConsoleTab(commands.taskIds.first);
    expect(currentLog(), contains('手机日志'));

    await controller.closeConsoleTab(commands.taskIds.first);
    await phone;
    expect(currentLog(), isEmpty);
    expect(
      container.read(fvmControllerProvider).consoleTabs.single.id,
      commands.taskIds.last,
    );
  });

  test('console caps long-running output and preserves recent text', () {
    final logs = ProjectCommandLogBuffer();
    const limit = ProjectCommandLogBuffer.maxLogLength;
    expect(logs.append('run', '旧日志'), isFalse);
    expect(logs.append('run', '😀${'a' * (limit - 1)}'), isTrue);
    expect(logs.logFor('run'), 'a' * (limit - 1));
    expect(logs.append('run', '最新输出'), isTrue);
    expect(logs.logFor('run').length, limit);
    expect(logs.tailFor('run'), endsWith('最新输出'));
    logs.clear('run');
    expect(logs.logFor('run'), isEmpty);
    expect(logs.tailFor('run'), isEmpty);
  });

  testWidgets(
    'switching devices keeps both runs and tab double click opens its console',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final commands = _Commands();
      final controller = _Controller();
      final container = ProviderContainer(
        overrides: [
          fvmControllerProvider.overrideWith(() => controller),
          flutterCommandServiceProvider.overrideWithValue(commands),
          projectRepositoryProvider.overrideWithValue(_Repository()),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const FvmManagerApp(),
        ),
      );
      await tester.tap(find.text('项目管理'));
      await tester.pumpAndSettle();

      final first = controller.runManagedProject();
      commands.outputs.first('手机专属日志');
      await tester.pumpAndSettle();
      final currentDevice = find.text('手机  (android)');
      await tester.ensureVisible(currentDevice);
      await tester.tap(currentDevice);
      await tester.pumpAndSettle();
      await tester.tap(find.text('桌面  (macos)').last);
      await tester.pumpAndSettle();
      expect(commands.stoppedTasks, isEmpty);
      expect(commands.arguments, hasLength(1));

      final runButton = find.text('Flutter Run').first;
      await tester.ensureVisible(runButton);
      await tester.tap(runButton);
      await tester.pumpAndSettle();
      expect(commands.arguments.last, containsAllInOrder(['-d', 'desktop-id']));
      expect(commands.taskIds.toSet(), hasLength(2));
      expect(commands.stoppedTasks, isEmpty);
      final tabs = container.read(fvmControllerProvider).consoleTabs;
      expect(tabs.map((tab) => tab.deviceName), ['手机', '桌面']);
      expect(tabs.every((tab) => tab.running), isTrue);

      final phoneTab = find.text('手机 · demo');
      await tester.ensureVisible(phoneTab);
      await tester.pumpAndSettle();
      await tester.tap(phoneTab);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(phoneTab);
      await tester.pumpAndSettle();
      expect(controller.openedTabs, [commands.taskIds.first]);
      final state = container.read(fvmControllerProvider);
      expect(state.commandLog, contains('手机专属日志'));
      expect(state.selectedDeviceId, 'desktop-id');

      commands.completions.first.complete(0);
      commands.completions.last.complete(0);
      await first;
      await tester.pumpAndSettle();
    },
  );

  for (final width in [960.0, 1400.0]) {
    testWidgets(
      'run controls wrap at $width and mode selector updates independently',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 1000);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [fvmControllerProvider.overrideWith(_Controller.new)],
            child: const FvmManagerApp(),
          ),
        );
        await tester.tap(find.text('项目管理'));
        await tester.pumpAndSettle();
        final selector = find.byType(DropdownButtonFormField<ProjectRunMode>);
        await tester.ensureVisible(selector);
        expect(find.text('Debug · 调试'), findsOneWidget);
        await tester.tap(find.text('Debug · 调试'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Release · 正式').last);
        await tester.pumpAndSettle();
        expect(find.text('Release 用于验证正式运行效果，不支持热重载与热重启。'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
