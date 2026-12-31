part of 'providers.dart';

/// These accounts provide only credentials. Never use a project's application
/// identity or persist an unrelated local APK's download link in that project.
enum LocalDistributionChannel {
  pgyer('蒲公英'),
  fir('fir.im');

  const LocalDistributionChannel(this.label);

  final String label;

  String projectCredential(FlutterProject project) => switch (this) {
    pgyer => project.pgyer.apiKey.trim(),
    fir => project.fir.apiToken.trim(),
  };

  String globalCredential(PubEnvironmentService environment) => switch (this) {
    pgyer => environment.globalPgyerApiKey.trim(),
    fir => environment.globalFirApiToken.trim(),
  };

  String credential(
    String account,
    List<FlutterProject> projects,
    PubEnvironmentService environment,
  ) {
    if (account.isEmpty) return globalCredential(environment);
    final project = projects.where((p) => p.path == account).firstOrNull;
    // A removed project must not silently switch the destination account.
    return project == null ? '' : projectCredential(project);
  }
}

final globalDistributionConfiguredProvider =
    Provider.family<bool, LocalDistributionChannel>(
      (ref, channel) => channel
          .globalCredential(ref.watch(pubEnvironmentServiceProvider))
          .isNotEmpty,
    );

class LocalDistributionApk {
  const LocalDistributionApk._(this.file, this.info);

  final DistributionArtifact file;
  final ApkInfo info;

  bool get hasVersion =>
      ReviewArtifact.isPackageName(info.packageName) &&
      info.versionName.trim().isNotEmpty &&
      (int.tryParse(info.versionCode) ?? 0) > 0;

  static Future<LocalDistributionApk> read(
    DistributionArtifact file,
    ApkSigningService reader,
  ) async {
    if (file.type != DistributionArtifactType.apk ||
        !file.path.toLowerCase().endsWith('.apk')) {
      throw Exception('请选择 APK 文件');
    }
    final info = await reader.extractApkInfo(file.path);
    final apk = LocalDistributionApk._(file, info);
    // Pgyer can read the metadata itself on machines without Android SDK.
    if (!apk.hasVersion && !await compute(_hasApkManifest, file.path)) {
      throw Exception('无法识别 APK，请检查安装包并重新选择');
    }
    await apk.checkUnchanged();
    return apk;
  }

  static Future<bool> _hasApkManifest(String path) async {
    final input = InputFileStream(path);
    try {
      final directory = ZipDirectory()..read(input);
      return directory.fileHeaders.any(
        (file) =>
            file.filename == 'AndroidManifest.xml' && file.uncompressedSize > 0,
      );
    } catch (_) {
      return false;
    } finally {
      await input.close();
    }
  }

  Future<void> checkUnchanged() async {
    final stat = await File(file.path).stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size == 0 ||
        stat.size != file.size ||
        stat.modified != file.modified ||
        (file.changed != null && stat.changed != file.changed)) {
      throw Exception('APK 已变更或不存在，请重新选择文件');
    }
  }
}

class LocalUploadState {
  const LocalUploadState({
    this.account = '',
    this.upload,
    this.progress = 0,
    this.phase = '',
    this.downloadUrl,
    this.error,
  });

  // An empty path always means global credentials, regardless of project selection.
  final String account;
  final DistributionUpload? upload;
  final double progress;
  final String phase;
  final String? downloadUrl;
  final String? error;
}

final localUploadProvider = NotifierProvider.autoDispose
    .family<LocalUploadController, LocalUploadState, LocalDistributionChannel>(
      LocalUploadController.new,
    );

class LocalUploadController extends Notifier<LocalUploadState> {
  LocalUploadController(this.channel);

  final LocalDistributionChannel channel;

  @override
  LocalUploadState build() => const LocalUploadState();

  bool get fileSent =>
      state.progress >=
      (channel == LocalDistributionChannel.pgyer
          ? PgyerService.fileSentProgress
          : 1);

  void reset({String? account}) {
    if (state.upload == null) {
      state = LocalUploadState(account: account ?? state.account);
    }
  }

  void cancel(DistributionUpload upload) {
    if (state.upload != upload) return;
    upload._token.cancel();
    state = LocalUploadState(
      account: state.account,
      phase: fileSent ? '已停止等待，请在平台查看处理结果' : '已取消上传',
    );
  }

  Future<void> upload(
    LocalDistributionApk apk, {
    required String appName,
    required String notes,
    required PgyerInstallType installType,
    required String password,
  }) async {
    if (state.upload != null) return;
    final account = state.account;
    final credential = channel.credential(
      account,
      ref.read(fvmControllerProvider).managedProjects,
      ref.read(pubEnvironmentServiceProvider),
    );
    final task = DistributionUpload._(apk.file.path);
    final unregister = ref.onDispose(task._token.cancel);
    state = LocalUploadState(account: account, upload: task, phase: '准备上传');
    bool active() =>
        ref.mounted && state.upload == task && !task._token.isCancelled;
    void report(double progress, String phase) {
      if (!active()) return;
      state = LocalUploadState(
        account: account,
        upload: task,
        progress: progress,
        phase: phase,
      );
    }

    try {
      if (credential.isEmpty) throw Exception('请先配置或选择可用的账号');
      await apk.checkUnchanged();
      if (!active()) return;
      final String url;
      switch (channel) {
        case LocalDistributionChannel.pgyer:
          final protected = installType == PgyerInstallType.password;
          if (protected && password.trim().isEmpty) {
            throw Exception('请输入安装密码');
          }
          final result = await ref
              .read(pgyerServiceProvider)
              .uploadApp(
                apiKey: credential,
                filePath: task.filePath,
                installType: installType,
                installPassword: protected ? password : null,
                updateDescription: notes.trim(),
                onProgress: report,
                cancelToken: task._token,
              );
          url = result.buildShortcutUrl.trim().isEmpty
              ? ''
              : result.downloadUrl;
        case LocalDistributionChannel.fir:
          if (!apk.hasVersion) throw Exception('无法读取 APK 包名或版本');
          if (appName.trim().isEmpty) throw Exception('请输入应用名称');
          final result = await ref
              .read(firServiceProvider)
              .uploadApp(
                apiToken: credential,
                filePath: task.filePath,
                appName: appName.trim(),
                bundleId: apk.info.packageName,
                version: apk.info.versionName,
                build: apk.info.versionCode,
                changelog: notes.trim(),
                onProgress: report,
                cancelToken: task._token,
              );
          url = result.downloadUrl;
      }
      if (!active()) return;
      state = LocalUploadState(
        account: account,
        phase: url.isEmpty ? '上传完成，请在平台查看下载地址' : '上传完成',
        downloadUrl: url.isEmpty ? null : url,
      );
    } catch (error) {
      if (!active()) return;
      if (error is DioException && CancelToken.isCancel(error)) {
        cancel(task);
        return;
      }
      state = LocalUploadState(
        account: account,
        error: error.toString().replaceFirst('Exception: ', ''),
      );
    } finally {
      unregister();
      task._finished.complete();
    }
  }
}
