part of 'providers.dart';

/// A manual APK uses the shared account and an `apk:<package>` record. A managed
/// project always uses its own profile, even when it is locked or empty.
extension _McpStoreQueries on FvmController {
  Future<Map<String, dynamic>> _storeQuery(
    String tool,
    Map<String, dynamic> args,
  ) async {
    final path = args.containsKey('projectPath')
        ? await _mcpProjectPath(
            args,
            requireExisting: tool == 'scan_store_artifacts',
          )
        : null;
    if (tool == 'scan_store_artifacts') {
      final versions = await StoreReviewArtifacts(
        _mcpRef.read(distributionServiceProvider),
        _mcpRef.read(apkSigningServiceProvider),
      ).scan(path!);
      return {
        'projectPath': path,
        'versions': {
          for (final entry in versions.entries)
            entry.key: {
              for (final apk in entry.value.entries)
                apk.key.name: _mcpApkInfo(apk.value),
            },
        },
      };
    }
    final service = _mcpRef.read(storeReviewServiceProvider);
    final package = args['packageName'] as String?;
    if (package != null && !ReviewArtifact.isPackageName(package)) {
      throw ArgumentError('请输入有效的 Android 应用包名');
    }
    if (tool == 'get_store_record') {
      if (path == null && package == null) {
        throw ArgumentError('请指定项目或手动 APK 的 packageName');
      }
      final version = _mcpRequired(args, 'versionName');
      final record = await service.recordFor(path ?? 'apk:$package', version);
      return {
        'versionName': version,
        'found': record != null,
        'notes': record?.notes,
        'channels': {
          if (record != null)
            for (final entry in record.channels.entries)
              entry.key: entry.value.toMap(),
        },
      };
    }

    final scope = path ?? defaultStoreCredentialScope;
    final profile = await _mcpRef
        .read(storeReviewCredentialsProvider)
        .readOnly(scope);
    if (tool == 'get_store_profiles') {
      return {
        'projectPath': path,
        'locked': profile.locked,
        'stores': [
          for (final store in ReviewStore.values)
            {
              'store': store.name,
              'label': store.label,
              'website': store.website,
              'status': profile.needsAuthorization(store)
                  ? 'authorization_required'
                  : profile.containsKey(store)
                  ? 'configured'
                  : 'unconfigured',
              'supportsDraftQuery': store.bindsDraftOnUpload,
            },
        ],
      };
    }
    final store = tool == 'get_oppo_task'
        ? ReviewStore.oppo
        : _mcpEnum(ReviewStore.values, args['store'], 'store');
    if (profile.needsAuthorization(store)) {
      throw const StoreAuthorizationRequired();
    }
    final credentials = profile[store];
    if (credentials == null) {
      throw StoreReviewException('${store.label} 未配置凭证，请在 App 设置中配置');
    }
    if (tool == 'store_upload_history') {
      final entries = await service.uploadHistory(
        store,
        credentials,
        fingerprint: args['sha256'] as String?,
      );
      final matches = entries
          .where((item) => package == null || item.packageName == package)
          .toList();
      return {
        'store': store.name,
        'total': matches.length,
        'uploads': [
          for (final item in _mcpPage(matches, args))
            {
              'name': item.name,
              'packageName': item.packageName,
              'versionName': item.versionName,
              'versionCode': item.versionCode,
              'sha256': item.fingerprint,
              'uploadedAt': item.uploadedAt.toIso8601String(),
              'confirmed': item.confirmed,
            },
        ],
      };
    }
    if (package == null) throw ArgumentError('缺少参数：packageName');
    if (tool == 'list_store_drafts') {
      if (!store.bindsDraftOnUpload) throw ArgumentError('仅华为和荣耀支持草稿查询');
      final drafts = await service.remotePackages(store, credentials, package);
      return {
        'store': store.name,
        'drafts': [
          for (final apk in drafts)
            {
              'name': apk.name,
              'packageName': apk.packageName,
              'versionName': apk.versionName,
              'versionCode': apk.versionCode,
              if (apk.fingerprint.isNotEmpty) 'sha256': apk.fingerprint,
            },
        ],
      };
    }
    final versionCode = args['versionCode'] as int?;
    if (tool == 'get_oppo_task') {
      final task = await service.refreshOppoTask(
        credentials,
        package,
        versionCode!,
      );
      return {
        'store': store.name,
        'packageName': package,
        'task': _storeVersion(task),
      };
    }
    if (tool != 'query_store_versions') throw ArgumentError('未知商店查询');
    final kinds = args['kind'] == null || args['kind'] == 'both'
        ? StoreVersionKind.values
        : [_mcpEnum(StoreVersionKind.values, args['kind'], 'kind')];
    // Concurrent online/review reads share the store's details lookup. Keep a
    // successful result even when only the other query is unavailable.
    final result = <String, dynamic>{};
    final errors = <String, String>{};
    await Future.wait(
      kinds.map((kind) async {
        try {
          final status = await service.query(
            store,
            credentials,
            package,
            kind: kind,
            versionCode: versionCode,
          );
          result[kind.name] = _storeVersion(status);
        } on StoreReviewException catch (error) {
          errors[kind.name] = error.message;
        }
      }),
    );
    if (errors.length == kinds.length) {
      throw StoreReviewException(errors.values.toSet().join('，'));
    }
    return {
      'store': store.name,
      'packageName': package,
      ...result,
      if (errors.isNotEmpty) 'errors': errors,
    };
  }

  Map<String, dynamic> _storeVersion(StoreVersionStatus status) => {
    'label': status.label,
    'versionCode': status.code,
    'versionName': status.name,
    'reviewState': status.reviewState?.name,
    'onlineCode': status.onlineCode,
    'detail': status.detail,
  };
}
