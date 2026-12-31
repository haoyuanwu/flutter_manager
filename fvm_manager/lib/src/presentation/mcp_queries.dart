part of 'providers.dart';

Iterable<T> _mcpPage<T>(Iterable<T> items, Map<String, dynamic> args) =>
    items.skip(args['offset'] as int? ?? 0).take(args['limit'] as int? ?? 50);

Map<String, dynamic> _mcpApkInfo(ApkInfo apk) => {
  'path': apk.path,
  'name': apk.name,
  'appName': apk.appName,
  'packageName': apk.packageName,
  'versionName': apk.versionName,
  'versionCode': apk.versionCode,
  'channel': apk.channel,
  'gdtChannel': apk.gdtChannel,
};

Map<String, dynamic> _mcpArtifact(DistributionArtifact file) => {
  'path': file.path,
  'name': file.name,
  'type': file.type.name,
  'platform': file.platformLabel,
  'size': file.size,
  'modified': file.modified.toIso8601String(),
  'copies': file.copies.map(_mcpArtifact).toList(),
};

/// Queries never change the project's selection or clear a running task's
/// status. Read the requested project directly, including for inactive tabs.
extension _McpQueries on FvmController {
  Map<String, dynamic> _mcpSettings() {
    final env = _mcpRef.read(pubEnvironmentServiceProvider);
    final preferences = _mcpRef.read(signingPreferencesProvider);
    return {
      'autoOpenConsoleWindow': _mcpState.autoOpenConsoleWindow,
      'showMainWindowConsole': _mcpState.showMainWindowConsole,
      'showConsoleQuickCommands': _mcpState.showConsoleQuickCommands,
      'buildOpensConsoleWindow': _mcpState.buildOpensConsoleWindow,
      'themeMode': _mcpRef.read(appThemeModeProvider).name,
      'innoCompilerPath': env.innoCompilerPath,
      'globalPgyerConfigured': env.globalPgyerApiKey.trim().isNotEmpty,
      'globalFirConfigured': env.globalFirApiToken.trim().isNotEmpty,
      'signing': {
        'rememberChoice': preferences.rememberChoice,
        'replaceSource': preferences.replaceSource,
      },
    };
  }

  Map<String, dynamic> _mcpEnvironment() {
    final env = _mcpRef.read(pubEnvironmentServiceProvider);
    return {
      'fvmInstalled': _mcpState.fvmInstalled,
      'fvmVersion': _mcpState.fvmVersion,
      'fvmExecutable':
          _mcpRef.read(fvmServiceProvider).executablePath ??
          env.customFvmExecutable,
      'globalVersion': _mcpState.globalVersion,
      'globalFlutterVersion': _mcpState.globalFlutterVersion,
      'cacheSizeBytes': _mcpState.fvmCacheSizeBytes,
      'latestFvmVersion': _mcpState.latestFvmVersion,
      'latestFlutterVersion': _mcpState.latestFlutterVersion,
      'hasFvmUpdate': _mcpState.hasFvmUpdate,
      'hasFlutterUpdate': _mcpState.hasFlutterUpdate,
      'ignoredFvmVersion': env.ignoredFvmVersion,
      'ignoredFlutterVersion': env.ignoredFlutterVersion,
      'download': {
        'version': _mcpState.activeVersion,
        'phase': _mcpState.downloadPhase,
        'progress': _mcpState.downloadProgress,
        'receivedBytes': _mcpState.downloadReceivedBytes,
        'totalBytes': _mcpState.downloadTotalBytes,
        'bytesPerSecond': _mcpState.downloadBytesPerSecond,
      },
      'mirrorId': _mcpState.mirrorId,
      'mirrors': [
        for (final m in PubEnvironmentService.mirrors)
          {
            'id': m.id,
            'name': m.name,
            'pubUrl': m.pubUrl,
            'storageUrl': m.storageUrl,
            'latencyMs': _mcpState.mirrorTestResults[m.id],
          },
      ],
      'settings': _mcpSettings(),
      'installed': [
        for (final sdk in _mcpState.installed)
          {
            'name': sdk.name,
            'flutterVersion': sdk.flutterVersion,
            'dartVersion': sdk.dartVersion,
            'directory': sdk.directory,
            'isSetup': sdk.isSetup,
            'isGlobal': sdk.name == _mcpState.globalVersion,
          },
      ],
      'releases': [
        for (final r in _mcpState.releases) {'version': r.version},
      ],
    };
  }

  Map<String, dynamic> _mcpReleases(Map<String, dynamic> args) {
    final installed = _mcpState.installedByRelease;
    final matches = _mcpState.releases
        .where(
          (release) =>
              (args['channel'] == null ||
                  args['channel'] == release.channel.name) &&
              (args['installed'] == null ||
                  args['installed'] ==
                      installed.containsKey(release.version)) &&
              release.version.contains(args['query'] as String? ?? ''),
        )
        .toList();
    return {
      'total': matches.length,
      'releases': [
        for (final release in _mcpPage(matches, args))
          {
            'version': release.version,
            'channel': release.channel.name,
            'dartVersion': release.dartVersion,
            'releaseDate': release.releaseDate.toIso8601String(),
            'sdkName': installed[release.version]?.name,
            'isGlobal': _mcpState.globalFlutterVersion == release.version,
          },
      ],
    };
  }

  Map<String, dynamic> _mcpDistributionAccounts() {
    final env = _mcpRef.read(pubEnvironmentServiceProvider);
    return {
      for (final channel in LocalDistributionChannel.values)
        channel.name: {
          'globalConfigured': channel.globalCredential(env).isNotEmpty,
          'projects': [
            for (final project in _mcpState.managedProjects)
              if (channel.projectCredential(project).isNotEmpty)
                {'projectPath': project.path, 'name': project.displayName},
          ],
        },
    };
  }

  Future<Map<String, dynamic>> _mcpQuery(
    String tool,
    Map<String, dynamic> args,
  ) async {
    final env = _mcpRef.read(pubEnvironmentServiceProvider);
    switch (tool) {
      case 'dependencies':
        final path = await _mcpProjectPath(args);
        if (_isAndroidProject(path)) throw ArgumentError('原生安卓项目不使用 Pub 依赖');
        final snapshot = await _mcpRef
            .read(projectDependencyServiceProvider)
            .load(path);
        return {
          'projectPath': path,
          'dependencies': [
            for (final item in snapshot.dependencies)
              {
                'name': item.name, 'development': item.development,
                'section': item.section,
                // A Git remote URL may contain embedded credentials.
                'description': item.description.startsWith('Git · ')
                    ? 'Git'
                    : item.description,
              },
          ],
        };
      case 'signing_info':
        final file = _mcpRequired(args, 'filePath');
        final service = _mcpRef.read(signingInfoServiceProvider);
        String? passphrase;
        if (args['useSavedPassphrase'] == true) {
          final config = await _mcpRef
              .read(apkSigningServiceProvider)
              .loadConfig();
          if (config.jksPath != file ||
              config.password.isEmpty ||
              file.toLowerCase().endsWith('.apk')) {
            throw ArgumentError('只能使用当前已保存密钥库对应的密码');
          }
          passphrase = config.password;
          _mcpRememberSecrets(config.toMap());
        }
        final info = file.toLowerCase().endsWith('.apk')
            ? await service.extractFromApk(file)
            : await service.extractFromJks(file, password: passphrase);
        return {
          'filePath': info.filePath,
          'fileName': info.fileName,
          'keystorePasswordOmitted': info.keystorePasswordOmitted,
          'alias': info.certificateAlias,
          'sha1': info.sha1,
          'sha256': info.sha256,
          'md5': info.md5,
          'subject': info.subject,
          'issuer': info.issuer,
          'validFrom': info.validFrom,
          'validTo': info.validTo,
          'serialNumber': info.serialNumber,
          'version': info.version,
        };
      case 'parse_log':
        final path = _mcpRequired(args, 'filePath');
        if (!RegExp(r'\.(log|txt)$', caseSensitive: false).hasMatch(path) ||
            await FileSystemEntity.type(path, followLinks: false) !=
                FileSystemEntityType.file) {
          throw ArgumentError('请选择存在的 .log 或 .txt 日志文件');
        }
        final lines = await LogParser().parseFile(
          path,
          isEncrypted: args['isEncrypted'] as bool? ?? true,
        );
        final query = (args['query'] as String? ?? '').toLowerCase();
        final matches = query.isEmpty
            ? lines
            : lines
                  .where((line) => line.toLowerCase().contains(query))
                  .toList();
        return {
          'lines': _mcpPage(matches, {'limit': 1000, ...args}).toList(),
          'totalLines': lines.length,
          'matchingLines': matches.length,
        };
      case 'list_android_devices':
        final devices = await _mcpRef
            .read(apkInstallServiceProvider)
            .listDevices();
        return {
          'devices': [
            for (final d in devices)
              {
                'id': d.id,
                'status': d.status,
                'model': d.model,
                'available': d.available,
              },
          ],
        };
      case 'get_project_config':
        final path = await _mcpProjectPath(args, requireExisting: false);
        final project = _mcpState.managedProjects.firstWhere(
          (p) => p.path == path,
        );
        return {
          'project': {
            ...project.toMap(),
            ..._mcpProjectJson(project),
            'customCommandCode': project.customCommandCode.isEmpty
                ? ''
                : '[configured]',
          },
        };
      case 'scan_artifacts':
        final path = await _mcpProjectPath(args);
        final artifacts = await _mcpRef
            .read(distributionServiceProvider)
            .scanArtifacts(
              path,
              deduplicate: args['deduplicate'] as bool? ?? true,
            );
        final query = (args['query'] as String? ?? '').toLowerCase();
        return {
          'projectPath': path,
          'artifacts': [
            for (final a in artifacts)
              if ((args['type'] == null || args['type'] == a.type.name) &&
                  (args['platform'] == null ||
                      args['platform'] == a.platformLabel) &&
                  [
                    a,
                    ...a.copies,
                  ].any((item) => item.path.toLowerCase().contains(query)))
                _mcpArtifact(a),
          ],
        };
      case 'inspect_artifact':
        final service = _mcpRef.read(distributionServiceProvider);
        final path = _mcpRequired(args, 'filePath');
        final file = await service.inspectFile(path);
        final digest = await service.fingerprint(file);
        final latest = await File(path).stat();
        if (latest.type != FileSystemEntityType.file ||
            latest.size != file.size ||
            latest.modified != file.modified ||
            latest.changed != file.changed) {
          throw StateError('读取期间安装包已变更，请重新选择');
        }
        return {..._mcpArtifact(file), 'sha256': digest};
      case 'build_history':
        final path = await _mcpProjectPath(args, requireExisting: false);
        final history = await _mcpRef
            .read(buildHistoryRepositoryProvider)
            .load();
        return {
          'sessions': [
            for (final item in history.sessionsForProject(path)) item.toMap(),
          ],
          'artifacts': [
            for (final item in history.artifacts)
              if (item.projectPath == path) item.toMap(),
          ],
        };
      case 'get_settings':
        return _mcpSettings();
      case 'get_environment':
        return _mcpEnvironment();
      case 'get_system_path':
        return {'paths': await env.getSystemPath()};
      case 'list_releases':
        return _mcpReleases(args);
      case 'get_mcp_status':
        final runtime = _mcpRef.read(mcpServerRuntimeProvider);
        PackageInfo? info;
        try {
          info = await _mcpRef
              .read(packageInfoProvider.future)
              .timeout(const Duration(seconds: 2));
        } on TimeoutException {
          // A slow platform channel should not block diagnostics.
        } on MissingPluginException {
          // An embedding without package_info can still report the listener.
        } on PlatformException {
          // Keep local status available if the host cannot report its version.
        }
        return {
          'version': info?.version,
          'buildNumber': info?.buildNumber,
          'enabled': _mcpState.mcpServerEnabled,
          'running': _mcpControlServer.isRunning,
          'configuredPort': _mcpState.mcpServerPort,
          'activePort': _mcpControlServer.activePort,
          'error': runtime.error,
          'authenticationEnabled': _mcpState.mcpServerToken.isNotEmpty,
          'serverPath': env.mcpServerExecutablePath,
          'skillPath': env.mcpSkillPath,
          'skillFiles': McpAiSetupService.skillFiles,
        };
      case 'inspect_project':
        final path = _mcpRequired(args, 'projectPath');
        final service = _mcpRef.read(localProjectServiceProvider);
        final project = await service.inspectProject(path);
        final info = await service.readProjectInfo(path);
        return {
          'project': _mcpProjectJson(project),
          'version': info.version,
          'buildNo': info.buildNo,
          'bundleId': info.bundleId,
          'iconPath': await _mcpRef.read(projectIconProvider(path).future),
          'managed': _mcpState.managedProjects.any((p) => p.path == path),
        };
      case 'inspect_startup_lock':
        final path = await _mcpProjectPath(args);
        if (_isAndroidProject(path)) {
          throw ArgumentError('原生安卓项目不使用 Flutter 启动锁');
        }
        final report = await inspectProjectStartupLock(path);
        return report.toJson();
      case 'search_packages':
        final packages = await _mcpRef
            .read(pubPackageServiceProvider)
            .search(_mcpRequired(args, 'query'));
        return {
          'packages': [
            for (final p in packages)
              {
                'name': p.name,
                'version': p.version,
                'description': p.description,
                'downloadCount30Days': p.downloadCount30Days,
              },
          ],
        };
      case 'get_distribution_accounts':
        return _mcpDistributionAccounts();
      case 'get_upload_status':
        return _mcpUploads();
      case 'get_apk_info':
        final apk = await _mcpReadApk(_mcpRequired(args, 'filePath'));
        return {
          ..._mcpApkInfo(apk.info),
          'size': apk.file.size,
          'modified': apk.file.modified.toIso8601String(),
          'hasVersion': apk.hasVersion,
        };
      case 'get_signing_config':
        final service = _mcpRef.read(apkSigningServiceProvider);
        final config = await service.loadConfig();
        final signing = _mcpRef.read(apkSigningControllerProvider);
        return {
          'jksPath': config.jksPath,
          'keyAlias': config.keyAlias,
          'hasSavedPassphrase': config.password.isNotEmpty,
          'outputDirectory': config.outputDirectory.isEmpty
              ? service.defaultOutputDirectory
              : config.outputDirectory,
          'outputNamePrefix': config.outputNamePrefix,
          'outputNameSuffix': config.outputNameSuffix,
          'running': signing.signingInProgress || _mcpSigningProgress != null,
          if (_mcpSigningProgress != null) 'mcp': _mcpSigningProgress,
          'status': signing.signingStatus,
          'unsigned': signing.unsignedApks.map(_mcpApkInfo).toList(),
          'signed': [
            for (final apk in signing.signedApks)
              {
                'originalPath': apk.originalPath,
                'outputPath': apk.outputPath,
                'success': apk.success,
              },
          ],
        };
      case 'get_log_history':
        return {'paths': await _mcpRef.read(logHistoryStoreProvider).load()};
      case 'list_console_tabs':
        final path = args['projectPath'];
        return {
          'selectedTabId': _mcpState.selectedConsoleTabId,
          'tabs': [
            for (final tab in _mcpState.consoleTabs)
              if (path == null || tab.projectPath == path)
                {
                  'tabId': tab.id,
                  'projectPath': tab.projectPath,
                  'title': tab.title,
                  'kind': tab.kind,
                  'running': tab.running,
                  'deviceId': tab.deviceId,
                  'deviceName': tab.deviceName,
                  'runMode': _activeRunModes[tab.id]?.name,
                  'logLength': _commandLogs.logFor(tab.id).length,
                },
          ],
        };
      case 'search_console':
        final path = await _mcpProjectPath(args, requireExisting: false);
        final log = _mcpLog(path, args);
        final query = _mcpRequired(args, 'query');
        final matches = findConsoleMatches(log, query);
        return {
          'projectPath': path,
          'cursor': _mcpRuntimeCursor(path),
          'total': matches.length,
          'matches': [
            for (final match in _mcpPage(matches, args))
              {
                'start': match.start,
                'end': match.end,
                'context': log.substring(
                  (match.start - 80).clamp(0, log.length),
                  (match.end + 80).clamp(0, log.length),
                ),
              },
          ],
        };
      case 'list_browsers':
        final browsers = await _mcpRef
            .read(externalOpenerProvider)
            .installedBrowsers();
        return {
          'browsers': [
            for (final b in browsers) {'name': b.name, 'path': b.path},
          ],
        };
      case 'get_store_profiles':
      case 'scan_store_artifacts':
      case 'get_store_record':
      case 'query_store_versions':
      case 'store_upload_history':
      case 'list_store_drafts':
      case 'get_oppo_task':
        return _storeQuery(tool, args);
      default:
        throw ArgumentError('未知 MCP 查询：$tool');
    }
  }

  String _mcpLog(String projectPath, Map<String, dynamic> args) {
    final tab = args['tabId'] as String?;
    if (tab != null) {
      if (_consoleTabById(tab)?.projectPath != projectPath) {
        throw ArgumentError('指定标签不属于当前项目');
      }
      return _commandLogs.logFor(tab);
    }
    return _commandLogs.logForProject(
      projectPath,
      _mcpState.consoleTabs
          .where((t) => t.projectPath == projectPath)
          .map((t) => t.id),
    );
  }
}
