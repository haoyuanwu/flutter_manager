import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_manager/src/app.dart';
import 'package:flutter_manager/src/data/apk_signing_service.dart';
import 'package:flutter_manager/src/data/distribution_service.dart';
import 'package:flutter_manager/src/data/fir_service.dart';
import 'package:flutter_manager/src/data/pgyer_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/pub_environment_service.dart';
import 'package:flutter_manager/src/domain/models.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_manager/src/presentation/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Environment extends PubEnvironmentService {
  @override
  String globalPgyerApiKey = 'global-pgyer';
  @override
  String globalFirApiToken = 'global-fir';

  @override
  Future<void> setGlobalPgyerApiKey(String value) async =>
      globalPgyerApiKey = value;
  @override
  Future<void> setGlobalFirApiToken(String value) async =>
      globalFirApiToken = value;
}

class _Workspace extends FvmController {
  @override
  FvmState build() => FvmState(
    fvmInstalled: true,
    fvmVersion: '4.1.1',
    selectedManagedProjectPath: '/selected',
    managedProjects: [
      FlutterProject(
        name: 'Selected',
        path: '/selected',
        lastOpened: DateTime(2026),
        pgyer: const PgyerConfig(
          apiKey: 'selected-pgyer',
          buildShortcutUrl: 'previous',
        ),
        fir: const FirConfig(apiToken: 'selected-fir', shortCode: 'original'),
      ),
      FlutterProject(
        name: 'Other',
        path: '/other',
        lastOpened: DateTime(2026),
        fir: const FirConfig(
          apiToken: 'other-fir',
          bundleId: 'com.unrelated.project',
          appName: 'Other',
        ),
        bugly: const BuglyUploadConfig(version: '8.0', buildNo: '999'),
      ),
    ],
  );

  @override
  Future<void> initialize() async {}

  void removeProjects() => state = state.copyWith(
    managedProjects: [],
    selectedManagedProjectPath: null,
  );
}

class _Files extends DistributionService {
  DistributionArtifact? selected;
  @override
  Future<DistributionArtifact?> chooseApk() async => selected;
}

class _Aapt extends ProcessRunner {
  _Aapt(this.literal);
  final bool literal;

  @override
  Future<ProcessRunResult> run({
    required String executable,
    required List<String> arguments,
    String? taskId,
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    bool closeStdin = false,
    Duration? timeout,
  }) async {
    final xml = [
      '    E: application (line=3)',
      if (literal) '      A: android:label(0x01010001)="直接名称" (Raw: "直接名称")',
      '      E: activity (line=5)',
      '        A: android:label(0x01010001)="活动" (Raw: "活动")',
    ];
    final badging = [
      "package: name='com.example.local' versionCode='234' versionName='2.3.4'",
      if (!literal) "application-label:'测试应用'",
    ];
    return ProcessRunResult(
      exitCode: 0,
      stdout: (arguments[1] == 'xmltree' ? xml : badging).join('\r\n'),
      stderr: '',
    );
  }
}

class _Reader extends ApkSigningService {
  _Reader({bool literal = false}) : super(_Aapt(literal));
  bool available = true;

  @override
  Future<String?> findAapt() async => available ? '/fake/aapt' : null;
}

class _Pgyer extends PgyerService {
  _Pgyer() : super(Dio());
  final calls = <String>[];
  late CancelToken token;
  late void Function(double, String) report;
  late final result = Completer<PgyerUploadResult>();

  @override
  Future<PgyerUploadResult> uploadApp({
    required String apiKey,
    required String filePath,
    required PgyerInstallType installType,
    String? installPassword,
    String? updateDescription,
    void Function(double, String)? onProgress,
    CancelToken? cancelToken,
  }) {
    calls.addAll([
      apiKey,
      filePath,
      installType.name,
      installPassword ?? '',
      updateDescription ?? '',
    ]);
    token = cancelToken!;
    report = onProgress!;
    return result.future;
  }
}

class _Fir extends FirService {
  _Fir() : super(Dio());
  final calls = <List<String>>[];
  late CancelToken token;
  late void Function(double, String) report;
  late Completer<FirUploadResult> result;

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
    calls.add([
      apiToken,
      filePath,
      appName,
      bundleId,
      version,
      build,
      changelog ?? '',
    ]);
    token = cancelToken!;
    report = onProgress!;
    result = Completer<FirUploadResult>();
    return result.future;
  }
}

FirUploadResult _result(String code) => FirUploadResult(
  appId: 'local',
  shortUrl: code,
  downloadUrl: 'https://fir.xcxwo.com/$code',
  appName: '测试应用',
  version: '2.3.4',
  build: '234',
);

DistributionArtifact _artifact(File file) {
  final stat = file.statSync();
  return DistributionArtifact(
    name: file.uri.pathSegments.last,
    path: file.path,
    type: DistributionArtifactType.apk,
    size: stat.size,
    modified: stat.modified,
    changed: stat.changed,
  );
}

void main() {
  late Directory root;
  late File file;
  late _Environment env;
  late _Files files;
  late _Reader reader;
  late _Pgyer pgyer;
  late _Fir fir;
  late _Workspace workspace;
  final pgyerProvider = localUploadProvider(LocalDistributionChannel.pgyer);
  final firProvider = localUploadProvider(LocalDistributionChannel.fir);

  setUp(() {
    root = Directory.systemTemp.createTempSync('local-apk-');
    file = File('${root.path}/本地 文件.apk')..writeAsStringSync('demo');
    env = _Environment();
    files = _Files()..selected = _artifact(file);
    reader = _Reader();
    pgyer = _Pgyer();
    fir = _Fir();
    workspace = _Workspace();
  });
  tearDown(() => root.deleteSync(recursive: true));

  ProviderContainer open() {
    final container = ProviderContainer(
      overrides: [
        pubEnvironmentServiceProvider.overrideWithValue(env),
        distributionServiceProvider.overrideWithValue(files),
        apkSigningServiceProvider.overrideWithValue(reader),
        fvmControllerProvider.overrideWith(() => workspace),
        pgyerServiceProvider.overrideWithValue(pgyer),
        firServiceProvider.overrideWithValue(fir),
      ],
    );
    addTearDown(container.dispose);
    container.listen(pgyerProvider, (_, _) {});
    container.listen(firProvider, (_, _) {});
    return container;
  }

  Future<void> send(
    LocalUploadController controller,
    LocalDistributionApk apk,
  ) => controller.upload(
    apk,
    appName: apk.info.appName,
    notes: '  测试说明 ',
    installType: PgyerInstallType.public,
    password: '',
  );

  test(
    'APK label supports both resources and literal manifest attributes',
    () async {
      final resource = await reader.extractApkInfo(file.path);
      expect(resource.appName, '测试应用');
      final literal = await _Reader(literal: true).extractApkInfo(file.path);
      expect(literal.copyWith(outputName: 'renamed.apk').appName, '直接名称');
      expect(literal.versionCode, '234');
    },
  );

  test('only a real APK container can use the no-SDK Pgyer fallback', () async {
    reader.available = false;
    await expectLater(
      LocalDistributionApk.read(_artifact(file), reader),
      throwsA(isA<Exception>()),
    );
    final zip = Archive()
      ..add(ArchiveFile.string('AndroidManifest.xml', '<manifest/>'));
    file.writeAsBytesSync(ZipEncoder().encode(zip));
    final apk = await LocalDistributionApk.read(_artifact(file), reader);
    expect(apk.hasVersion, isFalse);
    final container = open();
    container.read(fvmControllerProvider);
    workspace.removeProjects();
    await send(container.read(firProvider.notifier), apk);
    expect(fir.calls, isEmpty);
    expect(container.read(firProvider).error, contains('包名'));
    pgyer.result.complete(
      const PgyerUploadResult(
        buildKey: 'test',
        buildName: 'demo',
        buildVersion: '2.3.4',
        buildVersionNo: '234',
        buildShortcutUrl: 'abc',
        buildQRCodeURL: '',
      ),
    );
    await send(container.read(pgyerProvider.notifier), apk);
    expect(pgyer.calls, ['global-pgyer', file.path, 'public', '', '测试说明']);
    expect(
      container.read(pgyerProvider).downloadUrl,
      'https://www.pgyer.com/abc',
    );
  });

  test(
    'file replacement and missing credentials fail before any transfer',
    () async {
      final apk = await LocalDistributionApk.read(_artifact(file), reader);
      final container = open();
      final controller = container.read(firProvider.notifier);
      controller.reset(account: '/other');
      container.read(fvmControllerProvider);
      workspace.removeProjects();
      await send(controller, apk);
      expect(container.read(firProvider).error, contains('账号'));
      controller.reset(account: '');
      file.writeAsStringSync('replaced package');
      await send(controller, apk);
      expect(container.read(firProvider).error, contains('已变更'));
      file.deleteSync();
      await send(container.read(pgyerProvider.notifier), apk);
      expect(container.read(pgyerProvider).error, contains('不存在'));
      expect(fir.calls, isEmpty);
      expect(pgyer.calls, isEmpty);
    },
  );

  test(
    'a late cancellation or completion cannot update a replacement request',
    () async {
      final apk = await LocalDistributionApk.read(_artifact(file), reader);
      final container = open();
      final controller = container.read(firProvider.notifier);
      final original = send(controller, apk);
      await send(controller, apk);
      await _until(() => fir.calls.isNotEmpty);
      expect(fir.calls.single.first, 'global-fir');
      final oldTask = container.read(firProvider).upload!;
      final oldReport = fir.report;
      final oldResponse = fir.result;
      fir.report(1, '等待服务器响应');
      controller.cancel(oldTask);
      expect(fir.token.isCancelled, isTrue);
      expect(container.read(firProvider).phase, contains('已停止等待'));
      controller.reset(account: '/other');
      final retry = send(controller, apk);
      await _until(() => fir.calls.length == 2);
      fir.report(.5, '新上传');
      controller.cancel(oldTask);
      oldReport(1, '旧上传');
      oldResponse.complete(_result('old'));
      await original;
      expect(fir.token.isCancelled, isFalse);
      expect(container.read(firProvider).phase, '新上传');
      fir.result.complete(_result('new'));
      await retry;
      expect(
        container.read(firProvider).downloadUrl,
        'https://fir.xcxwo.com/new',
      );
      expect(container.read(fvmControllerProvider).firUploadResult, isNull);
      expect(workspace.selectedManagedProject!.fir.shortCode, 'original');
    },
  );

  Future<ProviderContainer> showTool(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final container = open();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const FvmManagerApp(),
      ),
    );
    await tester.tap(find.text('分发上传'));
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester) async {
    await tap(tester, find.text('选择 APK 文件'));
    await _pumpUntil(tester, () => find.text(file.path).evaluate().isNotEmpty);
    expect(
      find.text('com.example.local · 2.3.4 · versionCode 234'),
      findsOneWidget,
    );
  }

  testWidgets(
    'standalone file uses global and independent project accounts without switching the workspace',
    (tester) async {
      final container = await showTool(tester);
      expect(find.text('全局账号'), findsNWidgets(2));
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, '上传到 fir.im'),
            )
            .onPressed,
        isNull,
      );
      await choose(tester);
      await tap(tester, find.byKey(const ValueKey('local-account-fir')));
      await tap(tester, find.text('项目 · Other').last);
      await tester.enterText(
        find.widgetWithText(TextField, '更新说明（可选）'),
        '独立分发',
      );
      await tap(tester, find.text('公开安装'));
      await tap(tester, find.text('密码安装').last);
      await tester.enterText(
        find.widgetWithText(TextField, '安装密码'),
        'demo-pass',
      );
      await tap(tester, find.text('上传到蒲公英'));
      await tap(tester, find.text('上传到 fir.im'));
      await _pumpUntil(
        tester,
        () => pgyer.calls.isNotEmpty && fir.calls.isNotEmpty,
      );
      expect(pgyer.calls, [
        'global-pgyer',
        file.path,
        'password',
        'demo-pass',
        '独立分发',
      ]);
      expect(fir.calls.single, [
        'other-fir',
        file.path,
        '测试应用',
        'com.example.local',
        '2.3.4',
        '234',
        '独立分发',
      ]);
      expect(find.text('取消上传'), findsNWidgets(2));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '更换 APK'))
            .onPressed,
        isNull,
      );
      await tap(tester, find.text('概览').first);
      fir.result.complete(_result('download'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('分发上传'));
      expect(find.text('https://fir.xcxwo.com/download'), findsOneWidget);
      expect(find.text('复制链接'), findsOneWidget);
      await tap(tester, find.text('取消上传'));
      await tap(tester, find.text('确认取消'));
      expect(pgyer.token.isCancelled, isTrue);
      expect(fir.token.isCancelled, isFalse);
      expect(workspace.selectedManagedProject!.path, '/selected');
      expect(
        workspace.selectedManagedProject!.pgyer.buildShortcutUrl,
        'previous',
      );
      expect(
        container
            .read(fvmControllerProvider)
            .managedProjects
            .last
            .fir
            .shortCode,
        isEmpty,
      );
      expect(workspace.pgyerUpload, isNull);
      expect(workspace.firUpload, isNull);
      files.selected = null;
      await tap(tester, find.text('更换 APK'));
      expect(find.text('https://fir.xcxwo.com/download'), findsOneWidget);
      final other = File('${root.path}/new.apk')..writeAsStringSync('next');
      files.selected = _artifact(other);
      await tap(tester, find.text('更换 APK'));
      await _pumpUntil(
        tester,
        () => find.text(other.path).evaluate().isNotEmpty,
      );
      expect(find.text('https://fir.xcxwo.com/download'), findsNothing);
      expect(find.text('独立分发'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'platform controls align at the compact desktop width and retain choices when resized',
    (tester) async {
      final container = await showTool(tester);
      await choose(tester);
      tester.view.physicalSize = const Size(960, 640);
      await tester.pumpAndSettle();
      final left = find.byKey(const ValueKey('local-account-pgyer'));
      final right = find.byKey(const ValueKey('local-account-fir'));
      final pgyerButton = find.widgetWithText(FilledButton, '上传到蒲公英');
      final firButton = find.widgetWithText(FilledButton, '上传到 fir.im');
      expect(
        tester.getTopLeft(left).dy,
        closeTo(tester.getTopLeft(right).dy, 1),
      );
      expect(
        tester.getTopLeft(pgyerButton).dy,
        closeTo(tester.getTopLeft(firButton).dy, 1),
      );
      expect(tester.getSize(pgyerButton), tester.getSize(firButton));
      await tap(tester, left);
      await tap(tester, find.text('项目 · Selected').last);
      expect(container.read(pgyerProvider).account, '/selected');
      expect(container.read(firProvider).account, isEmpty);
      tester.view.physicalSize = const Size(850, 640);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(left).dx,
        closeTo(tester.getTopLeft(right).dx, 1),
      );
      expect(
        tester.getTopLeft(right).dy,
        greaterThan(tester.getBottomLeft(left).dy),
      );
      expect(find.text('项目 · Selected'), findsOneWidget);
      await tap(tester, find.text('上传到蒲公英'));
      await _pumpUntil(tester, () => pgyer.calls.isNotEmpty);
      expect(pgyer.calls.first, 'selected-pgyer');
      pgyer.report(.8, '等待发布完成');
      await tester.pumpAndSettle();
      expect(find.text('停止等待'), findsOneWidget);
      pgyer.result.completeError(Exception('发布失败'));
      await tester.pumpAndSettle();
      expect(find.text('发布失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'no projects required and global credentials can be saved in the tool',
    (tester) async {
      env.globalPgyerApiKey = '';
      env.globalFirApiToken = '';
      final container = await showTool(tester);
      workspace.removeProjects();
      await tester.pumpAndSettle();
      await choose(tester);
      expect(find.text('全局账号（未配置）'), findsNWidgets(2));
      await tap(tester, find.text('分发平台配置'));
      await tester.enterText(
        find.widgetWithText(TextField, 'fir.im API Token'),
        'new-fir',
      );
      await tap(tester, find.text('保存 fir.im Token'));
      await tap(tester, find.text('收起配置'));
      expect(find.text('全局账号'), findsOneWidget);
      await tap(tester, find.text('上传到 fir.im'));
      await _pumpUntil(tester, () => fir.calls.isNotEmpty);
      expect(fir.calls.single.first, 'new-fir');
      fir.result.complete(_result('fresh'));
      await tester.pumpAndSettle();
      expect(container.read(firProvider).downloadUrl, endsWith('/fresh'));
      expect(container.read(fvmControllerProvider).managedProjects, isEmpty);
    },
  );
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 100 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ready(), isTrue);
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 40 && !ready(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
  expect(ready(), isTrue);
}
