part of 'providers.dart';

// The standalone page owns its own selected APK. Reuse the same controller
// with separate state so a background upload cannot relabel a visible APK.
final _mcpLocalUploadProvider =
    NotifierProvider.family<
      LocalUploadController,
      LocalUploadState,
      LocalDistributionChannel
    >(LocalUploadController.new);

extension _McpDistribution on FvmController {
  Future<LocalDistributionApk> _mcpReadApk(String path) async {
    final service = _mcpRef.read(apkSigningServiceProvider);
    final artifact = await _mcpRef
        .read(distributionServiceProvider)
        .inspectFile(path, apkOnly: true);
    return LocalDistributionApk.read(artifact, service);
  }

  Map<String, dynamic> _mcpUploads() => {
    'pgyer': {
      'active': pgyerUpload != null,
      'filePath': pgyerUpload?.filePath,
      'fileSent': pgyerFileSent,
      'progress': _mcpState.pgyerUploadProgress,
      'phase': _mcpState.pgyerUploadPhase,
      'url': _mcpState.pgyerUploadResult,
    },
    'fir': {
      'active': firUpload != null,
      'filePath': firUpload?.filePath,
      'fileSent': firFileSent,
      'progress': _mcpState.firUploadProgress,
      'phase': _mcpState.firUploadPhase,
      'url': _mcpState.firUploadResult,
    },
    'standalone': {
      for (final channel in LocalDistributionChannel.values)
        channel.name: _localUploadStatus(channel, viaMcp: true),
    },
    'local': {
      for (final channel in LocalDistributionChannel.values)
        channel.name: _localUploadStatus(channel),
    },
  };

  Map<String, dynamic> _localUploadStatus(
    LocalDistributionChannel channel, {
    bool viaMcp = false,
  }) {
    final provider = viaMcp
        ? _mcpLocalUploadProvider(channel)
        : localUploadProvider(channel);
    final current = _mcpRef.read(provider);
    return {
      'active': current.upload != null,
      'filePath': current.upload?.filePath,
      'accountProjectPath': current.account.isEmpty ? null : current.account,
      'fileSent': _mcpRef.read(provider.notifier).fileSent,
      'progress': current.progress,
      'phase': current.phase,
      'url': current.downloadUrl,
    };
  }

  Future<Map<String, dynamic>> _uploadLocalApk(
    Map<String, dynamic> args,
  ) async {
    final channel = _mcpEnum(
      LocalDistributionChannel.values,
      args['channel'],
      'channel',
    );
    final account = args.containsKey('accountProjectPath')
        ? _mcpRequired(args, 'accountProjectPath')
        : '';
    final project = _mcpState.managedProjects
        .where((p) => p.path == account)
        .firstOrNull;
    if (account.isNotEmpty &&
        (project == null || channel.projectCredential(project).isEmpty)) {
      throw ArgumentError('项目未配置该渠道的账号，未切换到全局账号');
    }
    if (channel == LocalDistributionChannel.fir &&
        args.containsKey('installType')) {
      throw ArgumentError('安装方式仅适用于蒲公英');
    }
    final installType = _mcpEnum(
      PgyerInstallType.values,
      args['installType'] ?? 'public',
      'installType',
    );
    final password = project?.pgyer.installPassword ?? '';
    if (installType == PgyerInstallType.password && password.trim().isEmpty) {
      throw ArgumentError('请指定已保存安装密码的项目账号');
    }
    final apk = await _mcpReadApk(_mcpRequired(args, 'filePath'));
    final provider = _mcpLocalUploadProvider(channel);
    final uploader = _mcpRef.read(provider.notifier);
    if (_mcpRef.read(provider).upload != null ||
        _mcpRef.read(localUploadProvider(channel)).upload != null) {
      throw StateError('该渠道已有本地上传任务');
    }
    uploader.reset(account: account);
    final pending = uploader.upload(
      apk,
      appName: args['appName'] as String? ?? apk.info.appName,
      notes: args['notes'] as String? ?? '',
      installType: installType,
      password: password,
    );
    final request = _mcpRef.read(provider).upload;
    if (request != null) {
      _mcpOperations.bindUpload(() {
        if (_mcpRef.read(provider).upload != request) throw StateError('上传已结束');
        final sent = uploader.fileSent;
        uploader.cancel(request);
        return sent;
      });
    }
    await pending;
    if (request?._token.isCancelled == true) {
      _mcpOperations.requestCancellation('upload_local_apk', null);
      return {};
    }
    final result = _mcpRef.read(provider);
    if (result.error != null) throw StateError(result.error!);
    return {
      'channel': channel.name,
      'accountProjectPath': account.isEmpty ? null : account,
      'filePath': apk.file.path,
      'downloadUrl': result.downloadUrl,
      'phase': result.phase,
    };
  }

  void _bindProjectUpload(DistributionUpload request, bool pgyer) {
    _mcpOperations.bindUpload(() {
      if ((pgyer ? pgyerUpload : firUpload) != request) {
        throw StateError('上传已结束');
      }
      final sent = pgyer ? pgyerFileSent : firFileSent;
      pgyer ? cancelPgyerUpload(request) : cancelFirUpload(request);
      return sent;
    });
  }

  Future<Map<String, dynamic>> _signApks(
    String tool,
    Map<String, dynamic> args,
  ) async {
    final files = tool == 'sign_apk'
        ? [args]
        : (args['files'] as List).map(_mcpMap).toList();
    if (files.isEmpty) throw ArgumentError('请指定 APK 文件');
    if (_mcpRef.read(apkSigningControllerProvider).signingInProgress) {
      throw StateError('已有 APK 正在签名');
    }
    for (final item in files) {
      final file = _mcpRequired(item, 'filePath');
      if (!file.toLowerCase().endsWith('.apk') || !await File(file).exists()) {
        throw ArgumentError('请选择存在的 APK 文件');
      }
    }
    final service = _mcpRef.read(apkSigningServiceProvider);
    final config = await service.loadConfig();
    if (config.jksPath.isEmpty ||
        config.keyAlias.isEmpty ||
        config.password.isEmpty) {
      throw StateError('请先在 Flutter Manager 中配置签名密钥库、别名和密码');
    }
    _mcpRememberSecrets(config.toMap());
    final output = args.containsKey('outputDirectory')
        ? _mcpRequired(args, 'outputDirectory')
        : config.outputDirectory.isEmpty
        ? service.defaultOutputDirectory
        : config.outputDirectory;
    final results = <Map<String, dynamic>>[];
    for (final file in files) {
      _mcpSigningProgress = {
        'filePath': file['filePath'],
        'completed': results.length,
        'total': files.length,
      };
      final result = await service.signApk(
        apkPath: file['filePath'] as String,
        jksPath: config.jksPath,
        password: config.password,
        keyAlias: config.keyAlias,
        outputDir: output,
        customBaseName: file['outputName'] as String?,
        outputNamePrefix:
            args['outputNamePrefix'] as String? ?? config.outputNamePrefix,
        outputNameSuffix:
            args['outputNameSuffix'] as String? ?? config.outputNameSuffix,
      );
      results.add({
        'originalPath': result.originalPath,
        'outputPath': result.outputPath,
        'success': result.success,
        if (!result.success) 'error': result.errorMessage ?? '签名失败',
      });
    }
    if (tool == 'sign_apk') return results.single;
    final failures = results.where((r) => r['success'] == false).length;
    return {
      'success': failures == 0,
      if (failures != 0) 'error': '$failures 个 APK 签名失败',
      'files': results,
    };
  }

  Future<Map<String, dynamic>> _openDistribution(
    Map<String, dynamic> args,
  ) async {
    final service = _mcpRef.read(distributionServiceProvider);
    switch (_mcpRequired(args, 'action')) {
      case 'app_store_connect':
        await service.openAppStoreConnect();
      case 'google_play':
        await service.openGooglePlayConsole();
      case 'pgyer_settings':
        await service.openPgyerApiSettings();
      case 'fir_settings':
        await service.openFirApiTokenSettings();
      case 'transporter':
        final artifact = args.containsKey('filePath')
            ? await service.inspectFile(_mcpRequired(args, 'filePath'))
            : null;
        if (artifact != null &&
            (!{
                  DistributionArtifactType.ipa,
                  DistributionArtifactType.pkg,
                }.contains(artifact.type) ||
                !await File(artifact.path).exists())) {
          throw ArgumentError('Transporter 只支持现有 IPA 或 PKG 文件');
        }
        await service.openTransporter(artifact);
      default:
        throw ArgumentError('未知分发操作');
    }
    return {'opened': args['action']};
  }
}
