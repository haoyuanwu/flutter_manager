import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/project_models.dart';
import 'apk_install_service.dart';
import 'apk_signing_service.dart';
import 'flutter_command_service.dart';
import 'process_runner.dart';
import 'pub_environment_service.dart';

/// 与 Gradle 的变体名保持一致，例如 storeCnDebug、release。
class AndroidVariant {
  const AndroidVariant(this.flavor, this.mode);

  static const _missingBuildFlavor = '请至少选择一个打包渠道';

  final String flavor;
  final String mode;

  static String _capitalized(String value) =>
      value[0].toUpperCase() + value.substring(1);
  String get name => flavor.isEmpty ? mode : '$flavor${_capitalized(mode)}';

  static List<String> _moduleTask(FlutterProject project, String task) {
    final module = project.nativeAndroidModule;
    if (module == null ||
        (module.isNotEmpty &&
            !RegExp(r'^[\w-]+(?::[\w-]+)*$').hasMatch(module))) {
      throw Exception('Android 应用模块无效，请刷新项目信息');
    }
    return [module.isEmpty ? ':$task' : ':$module:$task', '--console=plain'];
  }

  static List<String> clean(FlutterProject project) =>
      _moduleTask(project, 'clean');

  List<String> task(FlutterProject project, ProjectBuildTarget target) {
    final action = switch (target) {
      ProjectBuildTarget.apk => 'assemble',
      ProjectBuildTarget.appbundle => 'bundle',
      _ => throw Exception('原生安卓仅支持 APK 和 AAB 构建'),
    };
    if (mode != 'debug' && mode != 'release') {
      throw Exception('原生安卓仅支持 Debug 和 Release 模式');
    }
    // 含渠道时直接执行 assembleRelease 等聚合任务可能打出所有渠道。
    if (flavor.isEmpty && project.androidFlavors.isNotEmpty) {
      throw Exception(_missingBuildFlavor);
    }
    if (flavor.isNotEmpty &&
        (!RegExp(r'^[\w-]+$').hasMatch(flavor) ||
            !project.androidFlavors.contains(flavor))) {
      throw Exception('渠道 $flavor 不存在，请刷新项目信息');
    }
    return _moduleTask(project, '$action${_capitalized(name)}');
  }

  static List<AndroidVariant> selected(
    FlutterProject project,
    List<String> selected,
    String mode, {
    bool forRun = false,
  }) {
    if (selected.isEmpty && project.androidFlavors.isNotEmpty) {
      throw Exception(forRun ? '请先选择运行渠道' : _missingBuildFlavor);
    }
    if (forRun && selected.length > 1) {
      throw Exception('请选择一个运行渠道');
    }
    return [
      for (final flavor in selected.isEmpty ? [''] : selected.toSet())
        AndroidVariant(flavor, mode),
    ];
  }
}

/// 每个命令都使用现有的控制台任务 ID，停止操作只作用于对应的构建或设备。
class NativeAndroidService {
  NativeAndroidService(
    this._commands,
    this._runner,
    this._environment,
    this._install,
    this._apk,
  );

  final FlutterCommandService _commands;
  final ProcessRunner _runner;
  final PubEnvironmentService _environment;
  final ApkInstallService _install;
  final ApkSigningService _apk;

  static String get wrapper => Platform.isWindows ? 'gradlew.bat' : 'gradlew';

  Future<int> run({
    required FlutterProject project,
    required String taskId,
    required List<String> arguments,
    required void Function(String) onOutput,
    required bool Function() stopped,
    AndroidVariant? runVariant,
    String? deviceId,
  }) async {
    final script = File('${project.path}${Platform.pathSeparator}$wrapper');
    if (!await script.exists()) {
      throw Exception('未找到 ${script.path}，请确认选择的是包含 Gradle Wrapper 的工程根目录');
    }
    final env = _environment.processEnvironment;
    if (env['ANDROID_HOME'] == null &&
        env['ANDROID_SDK_ROOT'] == null &&
        !await File('${project.path}/local.properties').exists()) {
      final sdk = await _apk.findAndroidSdkPath();
      if (sdk != null) env['ANDROID_HOME'] = sdk;
    }
    if (runVariant != null) {
      if (deviceId == null || deviceId.isEmpty) {
        throw Exception('请先选择 Android 设备');
      }
      final devices = await _install.listDevices();
      if (!devices.any((device) => device.available && device.id == deviceId)) {
        throw Exception('Android 设备不在线或未授权，请重新选择设备');
      }
    }
    if (stopped()) return -1;
    // 从压缩包或外接盘导入的 gradlew 可能没有执行位，交给 sh 运行即可。
    final code = await _commands.runExternal(
      taskId: taskId,
      executable: Platform.isWindows ? r'.\gradlew.bat' : '/bin/sh',
      workingDirectory: project.path,
      arguments: [if (!Platform.isWindows) './gradlew', ...arguments],
      environment: env,
      onOutput: onOutput,
    );
    if (code != 0 || stopped() || runVariant == null) return code;
    final apk = await _findApk(project, runVariant);
    final package = apk.applicationId.isEmpty
        ? (await _apk.extractApkInfo(apk.path)).packageName
        : apk.applicationId;
    if (!RegExp(r'^[a-zA-Z][\w]*(?:\.[a-zA-Z][\w]*)+$').hasMatch(package)) {
      throw Exception('无法从当前变体的 APK 识别应用包名，请检查构建输出和 Android SDK Build-Tools。');
    }
    final adb = await _install.findAdb();
    return _launch(
      taskId,
      project.path,
      adb,
      deviceId!,
      apk.path,
      package,
      onOutput,
      stopped,
    );
  }

  /// 优先使用 AGP 对应该变体的输出清单，避免选到其它渠道或 androidTest 的 APK。
  Future<({String path, String applicationId})> _findApk(
    FlutterProject project,
    AndroidVariant variant,
  ) async {
    final directory = Directory('${project.buildDirectory}/outputs/apk');
    if (!await directory.exists()) throw Exception('构建后未找到 ${directory.path}');
    final metadata = <({String path, String applicationId})>[];
    final fallback = <File>[];
    var foundVariantMetadata = false;
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final parts = entity.path
          .substring(directory.path.length + 1)
          .split(RegExp(r'[/\\]'));
      if (parts.first == 'androidTest') continue;
      final filename = parts.removeLast();
      final variantDirectory =
          parts.join().toLowerCase() == variant.name.toLowerCase();
      if (filename.endsWith('.apk') && variantDirectory) {
        fallback.add(entity);
      }
      if (filename != 'output-metadata.json') continue;
      final dynamic data;
      try {
        data = jsonDecode(await entity.readAsString());
      } on FormatException {
        // 其他渠道可能仍在构建，不让其尚未写完的输出清单干扰当前运行。
        if (!variantDirectory) continue;
        throw Exception('${variant.name} 的 APK 输出清单无法读取，请重新构建');
      }
      if (data is! Map<String, dynamic>) continue;
      if (data['variantName'] != variant.name) continue;
      foundVariantMetadata = true;
      final elements = data['elements'];
      if (elements is! List) continue;
      for (final element in elements.whereType<Map>()) {
        final filters = element['filters'];
        if (filters != null && (filters is! List || filters.isNotEmpty)) {
          continue;
        }
        final file = element['outputFile'];
        if (file is! String ||
            !file.endsWith('.apk') ||
            file.contains(RegExp(r'[/\\]'))) {
          continue;
        }
        final path = '${entity.parent.path}${Platform.pathSeparator}$file';
        if (await FileSystemEntity.type(path, followLinks: false) ==
            FileSystemEntityType.file) {
          metadata.add((
            path: path,
            applicationId: data['applicationId'] as String? ?? '',
          ));
        }
      }
    }
    if (metadata.length == 1) return metadata.single;
    if (metadata.isEmpty && foundVariantMetadata) {
      throw Exception('${variant.name} 没有可独立安装的 APK，请生成通用 APK 后重试');
    }
    if (metadata.isEmpty && fallback.length == 1) {
      return (path: fallback.single.path, applicationId: '');
    }
    throw Exception('未找到唯一可安装的 ${variant.name} APK，请检查 ${directory.path}');
  }

  /// resolve-activity --brief 可以先输出优先级等信息。只接受当前安装包的
  /// 唯一组件，保留完整类名或 .LauncherAlias，不从 applicationId 拼接类名。
  static String? _launcherComponent(String package, String output) {
    final pattern = RegExp(
      '^${RegExp.escape(package)}/'
      r'\.?[a-zA-Z_][\w$]*(?:\.[a-zA-Z_][\w$]*)*$',
    );
    return const LineSplitter()
        .convert(output)
        .map((line) => line.trim())
        .where(pattern.hasMatch)
        .toSet()
        .singleOrNull;
  }

  Future<int> _launch(
    String taskId,
    String root,
    String adb,
    String deviceId,
    String path,
    String package,
    void Function(String) onOutput,
    bool Function() stopped,
  ) async {
    final select = ['-s', deviceId];
    Future<String> command(String action, List<String> arguments) async {
      if (stopped()) return '';
      final result = StringBuffer();
      final code = await _commands.runExternal(
        taskId: taskId,
        executable: adb,
        workingDirectory: root,
        arguments: [...select, ...arguments],
        runInShell: false,
        onOutput: (line) {
          result.write(line);
          onOutput(line);
        },
      );
      if (stopped()) return '';
      if (code != 0 ||
          RegExp(
            r'^(Error:|Error type \d+|Failure \[|Exception occurred|Status:\s*timeout)',
            multiLine: true,
          ).hasMatch(result.toString())) {
        throw Exception('$action失败，请查看控制台输出');
      }
      return result.toString();
    }

    Future<String?> pidOf() async {
      final result = await _runner.run(
        executable: adb,
        arguments: [...select, 'shell', 'pidof', '-s', package],
        timeout: const Duration(seconds: 3),
      );
      final pid = result.stdout.trim();
      return result.exitCode == 0 && RegExp(r'^\d+$').hasMatch(pid)
          ? pid
          : null;
    }

    final install = await command('安装 APK', ['install', '-r', path]);
    if (stopped()) return -1;
    if (!install.contains('Success')) throw Exception('安装 APK 失败，请检查签名和设备状态');
    const launcherIntent = [
      '--user',
      'current',
      '-a',
      'android.intent.action.MAIN',
      '-c',
      'android.intent.category.LAUNCHER',
    ];
    final resolved = await command('查询 $package 的启动入口', [
      'shell',
      'cmd',
      'package',
      'resolve-activity',
      '--brief',
      ...launcherIntent,
      '-p',
      package,
    ]);
    if (stopped()) return -1;
    final component = _launcherComponent(package, resolved);
    if (component == null) {
      throw Exception(
        'APK 已安装，但未能确定 $package 的启动入口，请检查当前用户下可用的 MAIN/LAUNCHER 组件',
      );
    }
    try {
      await command('启动 $component', [
        'shell',
        'am',
        'start',
        '-W',
        ...launcherIntent,
        '-n',
        component.replaceAll(r'$', r'\$'), // 防止设备 shell 展开内部类名中的 $。
      ]);
      String? pid;
      for (var attempt = 0; attempt < 10 && !stopped(); attempt++) {
        pid = await pidOf();
        if (pid != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      if (stopped()) return -1;
      if (pid == null) {
        throw Exception('未找到 $package 的运行进程，请检查启动 Activity 和控制台日志');
      }
      onOutput('\n[Logcat · $package · PID $pid]\n');
      // adb logcat 本身不会随应用退出。只在当前会话仍然有效时结束日志进程。
      var active = true;
      var checking = false;
      var exited = false;
      final check = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (checking || stopped()) return;
        checking = true;
        try {
          final current = await pidOf();
          if (active && !stopped() && current != pid) {
            exited = true;
            await _commands.stop(taskId);
          }
        } on ProcessException {
          // adb 不可用时由 logcat 自身返回错误。
        } finally {
          checking = false;
        }
      });
      try {
        final code = await _commands.runExternal(
          taskId: taskId,
          executable: adb,
          workingDirectory: root,
          arguments: [...select, 'logcat', '--pid=$pid', '-v', 'threadtime'],
          runInShell: false,
          onOutput: onOutput,
        );
        if (exited) onOutput('\n[应用进程已退出]\n');
        return exited ? 0 : code;
      } finally {
        active = false;
        check.cancel();
      }
    } finally {
      if (stopped()) {
        final result = await _runner.run(
          executable: adb,
          arguments: [...select, 'shell', 'am', 'force-stop', package],
          timeout: const Duration(seconds: 5),
        );
        if (result.exitCode != 0) {
          onOutput('\n[停止应用失败：${result.bestMessage}]\n');
        }
      }
    }
  }
}
