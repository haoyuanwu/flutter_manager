part of '../home_page.dart';

class _StoreReviewPage extends ConsumerStatefulWidget {
  const _StoreReviewPage({required this.visible});

  final bool visible;

  @override
  ConsumerState<_StoreReviewPage> createState() => _StoreReviewPageState();
}

class _StoreReviewPageState extends ConsumerState<_StoreReviewPage> {
  StoreReviewService get _service => ref.read(storeReviewServiceProvider);
  final _notes = TextEditingController();
  String _manualCredentialScope = defaultStoreCredentialScope;
  String get _credentialScope => _projectPath ?? _manualCredentialScope;
  final _status = <(ReviewStore, StoreVersionKind), StoreVersionStatus>{};
  final _feedback = <ReviewStore, String>{};
  final _failures = <ReviewStore, _ReviewFailure>{};
  final _versionLoading = <(ReviewStore, StoreVersionKind)>{};
  final _versionErrors = <(ReviewStore, StoreVersionKind), String>{};
  final _queriedPackages = <ReviewStore, String>{};
  bool _onlineRefreshPending = false;
  bool _onlineRefreshScheduled = false;
  int _versionRun = 0;
  final _uploads = <ReviewStore, StoreReviewUpload>{};
  final _missingReferences = <ReviewStore>{};
  final _form = GlobalKey<FormState>();
  final _notesField = GlobalKey();
  final _versions = <String, Map<ReviewStore, ApkInfo>>{};
  String? _projectPath;
  String? _manualPackage;
  String? get _releaseScope =>
      _projectPath ?? (_manualPackage == null ? null : 'apk:$_manualPackage');
  String? _version;
  Map<ReviewStore, ApkInfo> get _packages => _versions[_version] ?? const {};
  ReviewRecord? _record;
  ReviewStore? _activeStore;
  bool _uploading = false;
  bool get _canRefreshVersions => !_working || _uploading;
  bool _working = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    // Choose the scope before build watches the provider to avoid loading
    // general credentials before we know whether the project has its own.
    final workspace = ref.read(fvmControllerProvider);
    final path = workspace.selectedManagedProjectPath;
    if (path != null &&
        workspace.managedProjects.any(
          (project) => project.path == path && project.pathExists,
        )) {
      _projectPath = path;
      _working = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_openInitialProject());
    });
  }

  @override
  void didUpdateWidget(covariant _StoreReviewPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    if (widget.visible) {
      _requestOnlineRefresh();
    } else {
      _onlineRefreshPending = false;
      _cancelVersionRefresh();
    }
  }

  Future<void> _openInitialProject() async {
    final path = _projectPath;
    if (path != null) {
      final empty = await ref
          .read(_storeCredentialProfile(path).future)
          .then(
            (value) => !value.hasSavedEntries,
            // A denied read is not an empty project. Keep its local APKs and
            // retry button without requesting access to a different profile.
            onError: (Object _, StackTrace _) => false,
          );
      if (!mounted) return;
      if (!empty) {
        await _scanProject(path);
        return;
      }
      _clearSelection();
      _finishOperation();
    }
    _requestOnlineRefresh();
  }

  void _requestOnlineRefresh() {
    if (!mounted || !widget.visible) return;
    _onlineRefreshPending = true;
    _drainOnlineRefresh();
  }

  void _drainOnlineRefresh() {
    if (!_onlineRefreshPending ||
        _onlineRefreshScheduled ||
        !_canRefreshVersions ||
        !widget.visible) {
      return;
    }
    _onlineRefreshScheduled = true;
    scheduleMicrotask(() {
      _onlineRefreshScheduled = false;
      if (!mounted ||
          !widget.visible ||
          !_onlineRefreshPending ||
          !_canRefreshVersions) {
        return;
      }
      final profile = ref.read(_storeCredentialProfile(_credentialScope));
      final credentials = profile.asData?.value;
      if (profile.isLoading || credentials == null) return;
      _onlineRefreshPending = false;
      unawaited(_refreshVersions(credentials));
    });
  }

  void _cancelVersionRefresh() {
    _versionRun++;
    _versionLoading.clear();
    _versionErrors.clear();
  }

  bool _isVersionRunCurrent(int run) =>
      mounted && widget.visible && run == _versionRun;

  Future<void> _refreshVersions(
    Map<ReviewStore, List<String>> credentials, {
    bool includeReview = false,
  }) async {
    final kinds = includeReview
        ? StoreVersionKind.values
        : const [StoreVersionKind.online];
    final projectPath = _projectPath;
    final packages = {
      ..._packages,
      for (final entry in _uploads.entries)
        if (_isUploaded(entry.key, credentials))
          entry.key: _uploadedInfo(entry.value),
    };
    final receipts = _record?.channels;
    if (credentials.isEmpty ||
        (projectPath == null && packages.isEmpty && receipts == null)) {
      return;
    }
    final run = ++_versionRun;
    if (!_working) unawaited(_restoreUploads(run, credentials));
    final service = _service;
    final knownPackages = {
      for (final store in credentials.keys)
        store:
            packages[store]?.packageName ?? receipts?[store.name]?.packageName,
    };
    setState(() {
      _versionLoading
        ..clear()
        ..addAll([
          for (final store in knownPackages.keys)
            for (final kind in kinds) (store, kind),
        ]);
      _versionErrors.removeWhere((key, _) => kinds.contains(key.$2));
    });
    String? projectPackage;
    if (projectPath != null &&
        knownPackages.values.any((name) => name == null)) {
      try {
        projectPackage = await ref
            .read(localProjectServiceProvider)
            .readAndroidApplicationId(projectPath);
      } on Object {
        // A channel with its own APK can still be queried.
      }
    }
    if (!_isVersionRunCurrent(run)) return;
    final targets = {
      for (final entry in knownPackages.entries)
        if (ReviewArtifact.isPackageName(entry.value ?? projectPackage ?? ''))
          entry.key: (entry.value ?? projectPackage)!,
    };
    setState(
      () => _versionLoading.removeWhere((key) => !targets.containsKey(key.$1)),
    );
    await Future.wait([
      for (final entry in targets.entries)
        () async {
          final store = entry.key;
          final target =
              int.tryParse(packages[store]?.versionCode ?? '') ??
              receipts?[store.name]?.versionCode;
          Future<void> refresh(StoreVersionKind kind) async {
            if (!_isVersionRunCurrent(run)) return;
            await _refreshVersion(
              service,
              run,
              (store, kind),
              credentials[store]!,
              entry.value,
              versionCode: kind == StoreVersionKind.review ? target : null,
            );
          }

          if (store.sharesVersionQuery) {
            await Future.wait(kinds.map(refresh));
          } else {
            for (final kind in kinds) {
              await refresh(kind);
            }
          }
        }(),
    ]);
  }

  Future<void> _refreshVersion(
    StoreReviewService service,
    int run,
    (ReviewStore, StoreVersionKind) key,
    List<String> credentials,
    String packageName, {
    int? versionCode,
  }) async {
    // A submission or upload preflight can supersede a pending review query.
    if (_queriedPackages[key.$1] != null &&
        _queriedPackages[key.$1] != packageName) {
      _status.removeWhere((other, _) => other.$1 == key.$1);
      _versionErrors.removeWhere((other, _) => other.$1 == key.$1);
    }
    _queriedPackages[key.$1] = packageName;
    final previous = _status[key];
    final receipt = _record?.channels[key.$1.name];
    bool current() =>
        _isVersionRunCurrent(run) &&
        _queriedPackages[key.$1] == packageName &&
        (key.$2 == StoreVersionKind.online ||
            (identical(previous, _status[key]) &&
                identical(receipt, _record?.channels[key.$1.name])));
    try {
      if (key == (ReviewStore.oppo, StoreVersionKind.review) &&
          versionCode != null &&
          receipt?.versionCode == versionCode &&
          receipt?.packageName == packageName &&
          receipt?.state == StoreReviewState.processing.label &&
          (previous == null ||
              previous.reviewState == StoreReviewState.processing)) {
        final task = await service.refreshOppoTask(
          credentials,
          packageName,
          versionCode,
        );
        if (!current()) return;
        setState(() {
          _status[key] = task;
          _feedback[ReviewStore.oppo] =
              task.reviewState == StoreReviewState.processed
              ? '已提交'
              : task.label;
          if (task.reviewState == StoreReviewState.processingFailed) {
            _failures[ReviewStore.oppo] = _ReviewFailure.operation;
          }
        });
        return;
      }
      // Selecting a local APK does not establish a remote OPPO publish task.
      final hasSubmission =
          receipt?.packageName == packageName &&
          receipt?.versionCode == versionCode;
      final result = await service.query(
        key.$1,
        credentials,
        packageName,
        kind: key.$2,
        versionCode:
            key == (ReviewStore.oppo, StoreVersionKind.review) && !hasSubmission
            ? null
            : versionCode,
      );
      if (!current()) return;
      setState(() {
        _status[key] = result;
        // A submission on the website can supersede a local draft check.
        // Only clear that warning for the same package and version.
        final store = key.$1;
        final artifact = _uploads[store]?.artifact;
        if (_failures[store]?.isDraftCheck == true &&
            artifact?.packageName == packageName &&
            _alreadySubmitted(store, result)) {
          _failures.remove(store);
          _feedback.remove(store);
        }
      });
    } on VivoDetailsProcessing {
      if (current()) {
        setState(() {
          _status[key] = StoreVersionStatus.review(
            previous?.reviewState ?? StoreReviewState.unknown,
            code: previous?.code,
            name: previous?.name,
            detail: previous?.code == null ? '平台处理中，请稍后刷新' : '平台处理中 · 上次查询结果',
          );
        });
      }
    } on Object catch (error) {
      if (current()) {
        setState(() => _versionErrors[key] = _message(error));
      }
    } finally {
      if (_isVersionRunCurrent(run)) {
        setState(() => _versionLoading.remove(key));
      }
    }
  }

  @override
  void dispose() {
    _notes.dispose();
    super.dispose();
  }

  Future<void> _scanProject(String path) async {
    setState(() {
      if (_projectPath != path) {
        _versions.clear();
        _selectVersion(null, null);
      }
      _manualPackage = null;
      _projectPath = path;
      _working = true;
      _problem = null;
    });
    try {
      final finder = StoreReviewArtifacts(
        ref.read(distributionServiceProvider),
        ref.read(apkSigningServiceProvider),
      );
      final versions = await finder.scan(path);
      if (!mounted) return;
      final version = versions.containsKey(_version)
          ? _version
          : versions.keys.firstOrNull;
      final record = version == null
          ? null
          : await _service.recordFor(path, version);
      if (!mounted) return;
      setState(() {
        _versions
          ..clear()
          ..addAll(versions);
        _selectVersion(version, record);
        if (versions.isEmpty) _problem = '项目未找到可识别的渠道 APK，可以在对应商店手动选择。';
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _versions.clear();
          _selectVersion(null, null);
          _problem = _message(error);
        });
      }
    } finally {
      if (mounted) {
        _finishOperation();
        _requestOnlineRefresh();
      }
    }
  }

  void _selectVersion(String? version, ReviewRecord? record) {
    if (_version != version) {
      if (_version != null) {
        _notes.text = record?.notes ?? '';
      } else if (_notes.text.isEmpty && record != null) {
        _notes.text = record.notes;
      }
    }
    _version = version;
    _record = record;
    _resetResults();
  }

  Future<void> _changeVersion(String version) async {
    setState(() {
      _working = true;
      _problem = null;
    });
    try {
      final record = await _service.recordFor(_projectPath!, version);
      if (mounted) setState(() => _selectVersion(version, record));
    } on Object catch (error) {
      if (mounted) setState(() => _problem = _message(error));
    } finally {
      if (mounted) {
        _finishOperation();
        _requestOnlineRefresh();
      }
    }
  }

  void _clearSelection() => setState(() {
    _projectPath = null;
    _manualPackage = null;
    _versions.clear();
    _selectVersion(null, null);
    _problem = null;
  });

  Future<void> _chooseApk([ReviewStore? store]) async {
    setState(() {
      _working = true;
      _problem = null;
    });
    try {
      final file = await openFile(
        acceptedTypeGroups: [
          const XTypeGroup(label: 'Android 安装包', extensions: ['apk']),
        ],
      );
      if (file == null || !mounted) return;
      final apk = await ref
          .read(apkSigningServiceProvider)
          .extractApkInfo(file.path);
      if (!ReviewArtifact.isPackageName(apk.packageName) ||
          apk.versionName.isEmpty ||
          (int.tryParse(apk.versionCode) ?? 0) <= 0) {
        throw const StoreReviewException(
          '无法读取 APK 包名和版本，请检查 Android SDK Build-Tools',
        );
      }
      if (_version != null && apk.versionName != _version) {
        throw StoreReviewException(
          '此 APK 的版本为 ${apk.versionName}，当前选择的是 $_version',
        );
      }
      final scope = _releaseScope ?? 'apk:${apk.packageName}';
      final record = await _service.recordFor(scope, apk.versionName);
      if (!mounted) return;
      setState(() {
        if (_projectPath == null) _manualPackage ??= apk.packageName;
        final channels = _versions.putIfAbsent(apk.versionName, () => {});
        if (store == null) {
          for (final target in ReviewStore.values) {
            channels.putIfAbsent(target, () => apk);
          }
        } else {
          channels[store] = apk;
          _missingReferences.remove(store);
          _uploads.remove(store);
        }
        if (_version == null) _selectVersion(apk.versionName, record);
        _problem = null;
        _cancelVersionRefresh();
        _status.removeWhere((key, _) => key.$1 == store);
        _feedback.remove(store);
        _failures.remove(store);
      });
    } on Object catch (error) {
      if (mounted) setState(() => _problem = _message(error));
    } finally {
      if (mounted) {
        _finishOperation();
        _requestOnlineRefresh();
      }
    }
  }

  Future<ReviewArtifact> _prepareApk(ApkInfo shown) async {
    final signing = ref.read(apkSigningServiceProvider);
    final apk = await ReviewArtifact.read(
      shown.path,
      inspect: (path) async {
        final info = await signing.extractApkInfo(path);
        return (
          packageName: info.packageName,
          versionName: info.versionName,
          versionCode: info.versionCode,
        );
      },
    );
    if (apk.packageName != shown.packageName ||
        apk.versionName != shown.versionName ||
        apk.versionCode.toString() != shown.versionCode) {
      throw const StoreReviewException('APK 的包名或版本已变更，请重新扫描项目');
    }
    return apk;
  }

  void _resetResults() {
    _cancelVersionRefresh();
    _queriedPackages.clear();
    _status.clear();
    _feedback.clear();
    _failures.clear();
    _uploads.clear();
    _missingReferences.clear();
  }

  String _message(Object error) =>
      error is StoreReviewException ? error.message : '操作未完成，请检查本地文件或到平台官网确认';

  Future<void> _configure(ReviewStore store) async {
    final before = _credentials[store];
    final scope = _credentialScope;
    final name = _credentialScopeName(
      ref.read(fvmControllerProvider).managedProjects,
      _credentialScope,
    );
    final changed = await _editStoreCredentials(
      context,
      ref,
      scope: _credentialScope,
      scopeName: name,
      store: store,
    );
    if (!mounted || !changed || scope != _credentialScope) return;
    final profile = await ref
        .read(_storeCredentialProfile(scope).future)
        .onError((_, _) => StoreCredentialProfile(const {}));
    if (!mounted || scope != _credentialScope) return;
    final after = profile[store];
    final sameAccount =
        before != null &&
        after != null &&
        store.acceptsCredentials(before) &&
        store.acceptsCredentials(after) &&
        Iterable<int>.generate(
          store.credentialCount,
        ).every((i) => before[i] == after[i]);
    setState(() {
      _cancelVersionRefresh();
      _status.removeWhere(
        (key, _) =>
            key.$1 == store &&
            (!sameAccount || key.$2 == StoreVersionKind.online),
      );
      _feedback.remove(store);
      _failures.remove(store);
      _missingReferences.remove(store);
      if (!sameAccount) _uploads.remove(store);
    });
    _requestOnlineRefresh();
  }

  Map<ReviewStore, List<String>> get _credentials =>
      ref.read(_storeCredentialProfile(_credentialScope)).asData?.value ??
      const {};

  Future<void> _query(ReviewStore store, StoreVersionKind kind) async {
    final receipt = _record?.channels[store.name];
    final apk = _isUploaded(store, _credentials)
        ? _uploadedInfo(_uploads[store]!)
        : _packages[store];
    final credentials = _credentials[store];
    final key = (store, kind);
    if (!_canRefreshVersions ||
        credentials == null ||
        _versionLoading.contains(key)) {
      return;
    }
    final run = _versionRun;
    final projectPath = _projectPath;
    var packageName = apk?.packageName ?? receipt?.packageName;
    if (projectPath == null && packageName == null) {
      packageName = await _askPackage(store, kind);
      if (packageName == null || !_isVersionRunCurrent(run)) return;
    }

    setState(() {
      _versionLoading.add(key);
      _versionErrors.remove(key);
    });
    try {
      if (packageName == null && projectPath != null) {
        packageName = await ref
            .read(localProjectServiceProvider)
            .readAndroidApplicationId(projectPath);
      }
      if (!_isVersionRunCurrent(run)) return;
      if (!ReviewArtifact.isPackageName(packageName ?? '')) {
        throw const StoreReviewException(
          '未能从项目读取 Android 包名，请检查 applicationId 或选择该渠道 APK',
        );
      }
    } on Object catch (error) {
      if (_isVersionRunCurrent(run)) {
        setState(() {
          _versionErrors[key] = _message(error);
          _versionLoading.remove(key);
        });
      }
      return;
    }
    await _refreshVersion(
      _service,
      run,
      key,
      credentials,
      packageName!,
      versionCode: int.tryParse(apk?.versionCode ?? '') ?? receipt?.versionCode,
    );
  }

  Future<String?> _askPackage(ReviewStore store, StoreVersionKind kind) =>
      showDialog<String>(
        context: context,
        builder: (context) => _ReviewPackageDialog(store: store, kind: kind),
      );

  bool _operationBusy() {
    if (_working) _notice('正在处理其他操作，请稍后再试');
    return _working;
  }

  ApkInfo _uploadedInfo(StoreReviewUpload upload) {
    final apk = upload.artifact;
    return ApkInfo(
      path: apk.path,
      name: apk.name,
      packageName: apk.packageName,
      versionName: apk.versionName,
      versionCode: apk.versionCode.toString(),
    );
  }

  bool _isUploaded(
    ReviewStore store,
    Map<ReviewStore, List<String>> credentials,
  ) => _uploads[store]?.matchesCredentials(credentials[store]) ?? false;

  Future<void> _restoreUploads(
    int run,
    Map<ReviewStore, List<String>> credentials,
  ) async {
    final scope = _releaseScope;
    if (scope == null) return;
    final service = _service;
    for (final store in credentials.keys) {
      if (!_isVersionRunCurrent(run)) return;
      // Restore independently of cached review state. Refreshing the status
      // can unlock submission without another APK selection or upload.
      if (store == ReviewStore.xiaomi ||
          !_packages.containsKey(store) ||
          _isUploaded(store, credentials)) {
        continue;
      }
      final shown = _packages[store]!;
      final values = credentials[store]!;
      try {
        final entries = await service.uploadHistory(store, values);
        if (!_isVersionRunCurrent(run)) return;
        final candidates = entries.where(
          (entry) =>
              entry.confirmed &&
              entry.packageName == shown.packageName &&
              entry.versionCode.toString() == shown.versionCode &&
              entry.versionName == shown.versionName,
        );
        if (candidates.isEmpty) continue;
        final apk = await _prepareApk(shown);
        if (!_isVersionRunCurrent(run) ||
            _working ||
            _isUploaded(store, credentials)) {
          continue;
        }
        final entry = candidates
            .where((e) => e.fingerprint == apk.fingerprint)
            .firstOrNull;
        if (entry == null) continue;
        final restored = service.restoreUpload(
          store,
          values,
          apk,
          scope,
          entry,
        );
        setState(() {
          if (restored == null) {
            _missingReferences.add(store);
          } else {
            _uploads[store] = restored;
            _missingReferences.remove(store);
          }
        });
      } on Object {
        // History is optional. A missing local file must not block other stores.
      }
    }
  }

  Future<void> _showUploadHistory(ReviewStore store) async {
    if (_operationBusy()) return;
    final credentials = _credentials[store];
    if (credentials == null) return _configure(store);
    final service = _service;
    final project = _projectPath;
    var package =
        _packages[store]?.packageName ??
        _manualPackage ??
        _record?.channels[store.name]?.packageName;
    if (package == null && project != null) {
      try {
        package = await ref
            .read(localProjectServiceProvider)
            .readAndroidApplicationId(project);
      } on Object {
        // Offer manual package entry if Gradle cannot resolve the application ID.
      }
    }
    if (!mounted) return;
    if (package == null && store.bindsDraftOnUpload) {
      package = await _askPackage(store, StoreVersionKind.review);
      if (!mounted || package == null) return;
    }
    final history = service.uploadHistory(store, credentials);
    final remote = store.bindsDraftOnUpload && package != null
        ? service.remotePackages(store, credentials, package)
        : null;
    final selected = await showDialog<StoreReviewUpload>(
      context: context,
      builder: (context) {
        Widget option(
          String title,
          String id,
          String version,
          int code,
          String subtitle, {
          ReviewArtifact? draft,
          ApkUploadEntry? entry,
        }) {
          final scope = _releaseScope ?? 'apk:$id';
          final allowed =
              (package == null || package == id) &&
              (entry?.confirmed ?? true) &&
              store != ReviewStore.xiaomi;
          return ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(title),
            subtitle: Text('$version ($code) · $id\n$subtitle'),
            trailing: allowed
                ? TextButton(
                    onPressed: () {
                      final upload = service.selectUploaded(
                        store,
                        credentials,
                        scope,
                        remote: draft,
                        entry: entry,
                      );
                      if (upload == null) {
                        Navigator.pop(context);
                        _notice('上传凭据不可用，请重新上传 APK');
                        return;
                      }
                      Navigator.pop(context, upload);
                    },
                    child: const Text('选择'),
                  )
                : null,
          );
        }

        return AlertDialog(
          title: Text('${store.label} · 已上传 APK'),
          content: SizedBox(
            width: 540,
            height: 380,
            child: ListView(
              children: [
                if (remote != null) ...[
                  Text('平台草稿', style: Theme.of(context).textTheme.titleSmall),
                  FutureBuilder<List<ReviewArtifact>>(
                    future: remote,
                    builder: (_, snapshot) {
                      if (snapshot.hasError) {
                        return Text(_message(snapshot.error!));
                      }
                      final items = snapshot.data;
                      if (items == null) return const LinearProgressIndicator();
                      if (items.isEmpty) return const Text('平台未返回可选的草稿 APK');
                      return Column(
                        children: [
                          for (final apk in items)
                            option(
                              apk.name,
                              apk.packageName,
                              apk.versionName,
                              apk.versionCode,
                              '已关联',
                              draft: apk,
                            ),
                        ],
                      );
                    },
                  ),
                  const Divider(height: 24),
                ],
                Text('本机上传记录', style: Theme.of(context).textTheme.titleSmall),
                FutureBuilder<List<ApkUploadEntry>>(
                  future: history,
                  builder: (_, snapshot) {
                    if (snapshot.hasError) return const Text('读取本机上传记录失败');
                    final entries = snapshot.data;
                    if (entries == null) return const LinearProgressIndicator();
                    if (entries.isEmpty) return const Text('当前账号暂无本机上传记录');
                    return Column(
                      children: [
                        for (final entry in entries)
                          option(
                            entry.name,
                            entry.packageName,
                            entry.versionName,
                            entry.versionCode,
                            '${_formatArtifactTime(entry.uploadedAt)}${entry.confirmed ? "" : " · 上传结果待确认"}\nSHA-256  ${entry.fingerprint}',
                            entry: entry,
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
    if (!mounted || selected == null) return;
    final apk = selected.artifact;
    final scope = _releaseScope ?? 'apk:${apk.packageName}';
    if (_version != null && _version != apk.versionName) {
      final confirmed = await _confirmChannels(
        title: '切换到 ${apk.versionName}？',
        confirmLabel: '切换版本',
        files: {store: _uploadedInfo(selected)},
        detail: '将同步切换各平台的版本和更新描述。',
      );
      if (!mounted || confirmed != true) return;
    }
    ReviewRecord? record;
    try {
      record = await service.recordFor(scope, apk.versionName);
    } on Object catch (error) {
      if (mounted) _notice(_message(error));
      return;
    }
    if (!mounted) return;
    setState(() {
      if (_projectPath == null) _manualPackage ??= apk.packageName;
      _versions.putIfAbsent(apk.versionName, () => {});
      if (_version != apk.versionName) _selectVersion(apk.versionName, record);
      _cancelVersionRefresh();
      _uploads[store] = selected;
      _missingReferences.remove(store);
      _feedback.remove(store);
      _failures.remove(store);
      _status.removeWhere((key, _) => key.$1 == store);
    });
    _requestOnlineRefresh();
  }

  Future<void> _upload(ReviewStore store) async {
    if (_operationBusy()) return;
    if (!_credentials.containsKey(store)) return _configure(store);
    if (!_packages.containsKey(store) ||
        _uploads[store]?.artifact.path.isEmpty == true) {
      final old = _uploads[store];
      await _chooseApk(store);
      if (!mounted ||
          !_packages.containsKey(store) ||
          (old != null && identical(old, _uploads[store]))) {
        return;
      }
    }
    try {
      await _uploadChannel(store);
    } finally {
      _finishOperation();
    }
  }

  Future<void> _uploadChannel(ReviewStore store) async {
    final shown = _packages[store];
    final credentials = _credentials[store];
    final scope = _releaseScope;
    if (shown == null || credentials == null || scope == null) return;
    _startOperation(
      store,
      store.bindsDraftOnUpload
          ? '正在上传并关联 APK…'
          : store == ReviewStore.xiaomi
          ? '正在核对 APK…'
          : '正在上传 APK…',
      uploading: true,
    );
    try {
      final apk = await _prepareApk(shown);
      if (store != ReviewStore.xiaomi) {
        final previous = await _service.uploadHistory(
          store,
          credentials,
          fingerprint: apk.fingerprint,
        );
        if (!mounted) return;
        final current = _uploads[store];
        final sameSession =
            current?.artifact.fingerprint == apk.fingerprint &&
            _isUploaded(store, _credentials);
        if (previous.isNotEmpty || sameSession) {
          final when = previous.isEmpty
              ? '本次会话'
              : _formatArtifactTime(previous.first.uploadedAt);
          final confirmed = await _confirmChannels(
            title: '重复上传至${store.label}？',
            confirmLabel: '仍然上传',
            cancelLabel: '跳过',
            files: {store: shown},
            detail: _missingReferences.contains(store)
                ? '$when 上传过相同 APK，缺少可复用的上传凭据。继续会重新上传，提审前仍需确认。'
                : previous.isNotEmpty && !previous.first.confirmed
                ? '$when 上传相同文件时网关超时，平台可能已接收。继续将重新上传。'
                : '$when 已上传相同文件（SHA-256 一致）。',
          );
          if (!mounted) return;
          if (confirmed != true) {
            setState(() => _feedback[store] = '已跳过重复上传 · $when');
            return;
          }
        }
      }
      if (!mounted) return;
      setState(() => _uploads.remove(store));
      final reviewKey = (store, StoreVersionKind.review);
      final priorStatus = _status[reviewKey];
      final upload = await _service.upload(
        store: store,
        credentials: credentials,
        apk: apk,
        releaseScope: scope,
      );
      if (mounted) {
        setState(() {
          _missingReferences.remove(store);
          _uploads[store] = upload;
          if (identical(priorStatus, _status[reviewKey]) &&
              upload.reviewAtUpload != null) {
            _status[reviewKey] = upload.reviewAtUpload!;
            _versionErrors.remove(reviewKey);
          }
          if (upload.historySaved) {
            _feedback.remove(store);
          } else {
            _feedback[store] = '已上传，本机记录保存失败';
          }
        });
      }
    } on Object catch (error) {
      _showOperationError(store, error);
    }
  }

  Future<void> _submit(ReviewStore store) async {
    if (_operationBusy()) return;
    if (!_credentials.containsKey(store)) return _configure(store);
    if (!_isUploaded(store, _credentials)) {
      if (store == ReviewStore.xiaomi) {
        await _upload(store);
      } else {
        await _showUploadHistory(store);
      }
      if (!mounted || !_isUploaded(store, _credentials)) return;
    }
    await _submitChannels([store]);
  }

  Future<void> _bulkUpload() async {
    if (_operationBusy()) return;
    final credentials = _credentials;
    final stores = ReviewStore.values
        .where(
          (store) =>
              credentials.containsKey(store) &&
              _packages.containsKey(store) &&
              _uploads[store]?.artifact.path.isEmpty != true,
        )
        .toList();
    if (stores.isEmpty) return _notice('请先配置平台凭证并选择本地 APK');
    final confirmed = await _confirmChannels(
      title: '确认批量上传',
      confirmLabel: '确认上传',
      files: {for (final store in stores) store: _packages[store]!},
      detail: stores.contains(ReviewStore.xiaomi) ? '小米渠道将在这一步准备 APK。' : null,
    );
    if (!mounted || confirmed != true) return;
    try {
      for (final store in stores) {
        if (!mounted) return;
        await _uploadChannel(store);
      }
    } finally {
      _finishOperation();
    }
  }

  Future<void> _submitChannels(List<ReviewStore> stores) async {
    final credentials = _credentials;
    if (_operationBusy()) return;
    final uploads = {
      for (final store in stores)
        if (_isUploaded(store, credentials)) store: _uploads[store]!,
    };
    final scope = _releaseScope;
    if (uploads.isEmpty || scope == null) return _notice('请先上传或选择已上传的 APK');
    if (!_form.currentState!.validate()) {
      await Scrollable.ensureVisible(_notesField.currentContext!);
      return;
    }
    final notes = _notes.text.trim();
    final attachments = [
      for (final (store, index, label) in const [
        (ReviewStore.oppo, 2, 'OPPO 软件版权证明图片'),
        (ReviewStore.vivo, 3, 'vivo 版权材料'),
        (ReviewStore.xiaomi, 5, '小米应用图标'),
      ])
        if (uploads.containsKey(store))
          if (credentials[store]?.elementAtOrNull(index)?.trim()
              case final String path when path.isNotEmpty)
            '\n$label · $path',
    ];
    final remindVivo =
        uploads.containsKey(ReviewStore.vivo) &&
        (notes.runes.length < 5 || notes.runes.length > 200);
    final previous = uploads.keys
        .where((store) => _record?.channels.containsKey(store.name) ?? false)
        .map((store) => store.label)
        .join('、');
    final confirmed = await _confirmChannels(
      title: uploads.length == 1
          ? '确认向${uploads.keys.single.label}提交审核'
          : '确认批量提交审核',
      confirmLabel: '确认提审',
      files: {
        for (final entry in uploads.entries)
          entry.key: _uploadedInfo(entry.value),
      },
      detail:
          '$notes\n\n审核通过后按平台的立即发布流程上架。'
          '${attachments.join()}'
          '${remindVivo ? '\nvivo 要求 5 至 200 字。继续将按原文发送，平台可能拒绝。' : ''}'
          '${previous.isEmpty ? '' : '\n$previous 已有提审记录，请确认是否再次提交。'}'
          '${uploads.containsKey(ReviewStore.xiaomi) ? '\n小米将在这一步上传并提审。' : ''}',
    );
    if (!mounted || confirmed != true) return;
    try {
      for (final entry in uploads.entries) {
        if (!mounted) return;
        if (entry.key.optionalFields.isNotEmpty) {
          entry.value.applySubmissionSettings(credentials[entry.key]!);
        }
        await _submitChannel(entry.key, entry.value, scope, notes);
      }
    } finally {
      _finishOperation();
    }
  }

  Future<bool?> _confirmChannels({
    required String title,
    required String confirmLabel,
    required Map<ReviewStore, ApkInfo> files,
    String? detail,
    String cancelLabel = '取消',
  }) => showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: SelectableText(
          [
            for (final entry in files.entries)
              '${entry.key.label} · ${entry.value.name}\n'
                  '${entry.value.packageName} · ${entry.value.versionName} (${entry.value.versionCode})',
            ?detail,
          ].join('\n\n'),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(cancelLabel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );

  Future<void> _submitChannel(
    ReviewStore store,
    StoreReviewUpload upload,
    String scope,
    String notes,
  ) async {
    final apk = upload.artifact;
    _startOperation(store, '准备提审…');
    try {
      await _service.submit(
        upload: upload,
        notes: notes,
        onProgress: (message) {
          if (mounted) setState(() => _feedback[store] = message);
        },
      );
      if (mounted) {
        setState(() {
          if (store == ReviewStore.oppo &&
              upload.oppoTask?.reviewState == StoreReviewState.processing) {
            _feedback[store] = '发布处理中';
          } else if (upload.historySaved) {
            _feedback[store] = '已提交';
          } else {
            _feedback[store] = '已提交，本机上传记录保存失败';
          }
          _status.remove((store, StoreVersionKind.review));
          _versionErrors.remove((store, StoreVersionKind.review));
        });
      }
    } on Object catch (error) {
      _showOperationError(store, error);
    } finally {
      try {
        final record = await _service.recordFor(scope, apk.versionName);
        if (mounted) {
          setState(() {
            _record = record;
            if (store == ReviewStore.oppo && upload.oppoTask != null) {
              final key = (store, StoreVersionKind.review);
              _status[key] = upload.oppoTask!;
              _versionErrors.remove(key);
            }
          });
        }
      } on Object catch (error) {
        _showOperationError(store, error);
      }
    }
  }

  void _startOperation(
    ReviewStore store,
    String message, {
    bool uploading = false,
  }) => setState(() {
    _working = true;
    _activeStore = store;
    _uploading = uploading;
    _failures.remove(store);
    _feedback[store] = message;
  });

  bool _alreadySubmitted(ReviewStore store, StoreVersionStatus status) =>
      status.code != null &&
      status.code == _uploads[store]?.artifact.versionCode &&
      (status.reviewing ||
          status.reviewState == StoreReviewState.approved ||
          status.label == '已上架');

  void _showOperationError(ReviewStore store, Object error) {
    if (mounted) {
      setState(() {
        final status = switch (error) {
          StoreReviewInProgress(:final status) => status,
          HonorDraftUnconfirmed(:final status) => status,
          _ => null,
        };
        if (status != null) {
          final key = (store, StoreVersionKind.review);
          _status[key] = status;
          _versionErrors.remove(key);
          if (status.reviewing || _alreadySubmitted(store, status)) {
            _feedback.remove(store);
            return;
          }
        }
        if (error is HonorDraftUnconfirmed) {
          _failures[store] = error.conflict
              ? _ReviewFailure.draftConflict
              : _ReviewFailure.draftPending;
        } else {
          _failures[store] = _ReviewFailure.operation;
        }
        _feedback[store] = _message(error);
      });
    }
  }

  void _finishOperation() {
    if (mounted) {
      setState(() {
        _working = false;
        _activeStore = null;
        _uploading = false;
      });
      _drainOnlineRefresh();
    }
  }

  Future<void> _openWebsite(ReviewStore store) async {
    try {
      await ref.read(externalOpenerProvider).openUrl(store.website);
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开浏览器')));
      }
    }
  }

  Future<void> _websiteMenu(ReviewStore store, Offset position) async {
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(position);
    final action = await showMenu<_WebsiteAction>(
      context: context,
      position: RelativeRect.fromSize(point & const Size(1, 1), overlay.size),
      items: const [
        PopupMenuItem(
          value: _WebsiteAction.copy,
          child: ListTile(
            leading: Icon(Icons.copy_outlined),
            title: Text('复制链接'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
        PopupMenuItem(
          value: _WebsiteAction.browser,
          child: ListTile(
            leading: Icon(Icons.open_in_browser),
            title: Text('用其他浏览器打开'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _WebsiteAction.copy:
        try {
          await Clipboard.setData(ClipboardData(text: store.website));
          if (mounted) _notice('已复制官网链接');
        } on Object {
          if (mounted) _notice('无法复制链接');
        }
      case _WebsiteAction.browser:
        await _chooseWebsiteBrowser(store);
    }
  }

  Future<void> _chooseWebsiteBrowser(ReviewStore store) async {
    final opener = ref.read(externalOpenerProvider);
    try {
      final browsers = await opener.installedBrowsers();
      if (!mounted) return;
      final browserPath = await showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('选择浏览器'),
          children: [
            for (final browser in browsers)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, browser.path),
                child: Text(browser.name),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, ''),
              child: const Text('选择浏览器程序…'),
            ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          ],
        ),
      );
      if (browserPath == null || !mounted) return;
      var selected = browserPath;
      if (selected.isEmpty) {
        final file = await openFile(
          confirmButtonText: '打开官网',
          acceptedTypeGroups: [
            if (Platform.isMacOS)
              const XTypeGroup(label: '浏览器应用', extensions: ['app'])
            else if (Platform.isWindows)
              const XTypeGroup(label: '浏览器程序', extensions: ['exe']),
          ],
        );
        if (file == null || !mounted) return;
        selected = file.path;
      }
      await opener.openUrlInBrowser(store.website, selected);
    } on Object {
      if (mounted) _notice('无法使用所选浏览器打开官网');
    }
  }

  void _notice(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    final projects = ref.watch(
      fvmControllerProvider.select((state) => state.managedProjects),
    );
    final availableProjects = projects
        .where((project) => project.pathExists)
        .toList();
    final projectPath =
        availableProjects.any((project) => project.path == _projectPath)
        ? _projectPath
        : null;
    final profileProvider = _storeCredentialProfile(_credentialScope);
    final profile = ref.watch(profileProvider);
    ref.listen(profileProvider, (previous, next) {
      if (widget.visible && !next.isLoading && next.asData != null) {
        _requestOnlineRefresh();
      }
    });
    final credentials =
        profile.asData?.value ?? StoreCredentialProfile(const {});
    return WorkbenchScrollPage(
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const WorkbenchPageHeader(title: '发布提审'),
            const SizedBox(height: AppSpacing.lg),
            _releaseSetup(projects, availableProjects, projectPath, profile),
            const SizedBox(height: AppSpacing.sectionGap),
            _storeToolbar(credentials),
            const SizedBox(height: AppSpacing.md),
            _storeGrid(projectPath != null, credentials, profile.isLoading),
          ],
        ),
      ),
    );
  }

  Widget _storeGrid(
    bool hasProject,
    StoreCredentialProfile credentials,
    bool loadingCredentials,
  ) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final columns = width >= 1060
          ? 3
          : width >= 720
          ? 2
          : 1;
      final cardWidth = (width - (columns - 1) * AppSpacing.cardGap) / columns;
      final cards = [
        for (final store in ReviewStore.values)
          _storeCard(
            store,
            hasProject,
            credentials,
            loadingCredentials,
            sideBySideVersions: cardWidth >= 350,
          ),
      ];
      return Column(
        spacing: AppSpacing.cardGap,
        children: [
          for (var start = 0; start < cards.length; start += columns)
            if (columns == 1)
              IntrinsicHeight(child: cards[start])
            else
              IntrinsicHeight(
                child: Row(
                  spacing: AppSpacing.cardGap,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final card in cards.skip(start).take(columns))
                      Expanded(child: card),
                  ],
                ),
              ),
        ],
      );
    },
  );

  Widget _storeToolbar(StoreCredentialProfile credentials) {
    final waiting = credentials.isEmpty && credentials.hasSavedEntries;
    final hasTargets =
        _projectPath != null ||
        _packages.isNotEmpty ||
        _uploads.isNotEmpty ||
        (_record?.channels.isNotEmpty ?? false);
    final canRefresh =
        _canRefreshVersions &&
        _versionLoading.isEmpty &&
        credentials.isNotEmpty &&
        hasTargets;
    final actions = Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      children: [
        IconButton(
          tooltip: '刷新全部平台状态',
          onPressed: canRefresh
              ? () => _refreshVersions(credentials, includeReview: true)
              : null,
          icon: const Icon(Icons.refresh),
        ),
        OutlinedButton.icon(
          onPressed: waiting ? null : _bulkUpload,
          icon: const Icon(Icons.file_upload_outlined),
          label: const Text('批量上传'),
        ),
        FilledButton.icon(
          onPressed: waiting ? null : () => _submitChannels(ReviewStore.values),
          icon: const Icon(Icons.send_outlined),
          label: const Text('批量提审'),
        ),
      ],
    );
    const heading = WorkbenchSectionHeading(
      title: '应用商店',
      icon: Icons.storefront_outlined,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 560) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              heading,
              const SizedBox(height: AppSpacing.sm),
              actions,
            ],
          );
        }
        return Row(
          children: [
            const Expanded(child: heading),
            const SizedBox(width: AppSpacing.md),
            Expanded(flex: 3, child: actions),
          ],
        );
      },
    );
  }

  Widget _releaseSetup(
    List<FlutterProject> projects,
    List<FlutterProject> availableProjects,
    String? projectPath,
    AsyncValue<StoreCredentialProfile> profile,
  ) {
    final theme = Theme.of(context);
    final access = profile.asData?.value;
    return WorkbenchPanel(
      title: '发布配置',
      icon: Icons.inventory_2_outlined,
      padding: AppSpacing.cardPaddingSmall,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WorkbenchSplitSections(
            breakpoint: 720,
            leading: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                WorkbenchSplitSections(
                  breakpoint: 360,
                  leading: DropdownButtonFormField<String>(
                    key: ValueKey(projectPath),
                    initialValue: projectPath,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '项目（可选）',
                      prefixIcon: Icon(Icons.workspaces_outline),
                    ),
                    items: [
                      for (final project in availableProjects)
                        DropdownMenuItem(
                          value: project.path,
                          child: Text(
                            project.displayName,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _working
                        ? null
                        : (path) {
                            if (path != null) _scanProject(path);
                          },
                  ),
                  trailing: DropdownButtonFormField<String>(
                    key: ValueKey((projectPath, _version)),
                    initialValue: _version,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'APK 版本'),
                    items: [
                      for (final version in _versions.keys)
                        DropdownMenuItem(value: version, child: Text(version)),
                    ],
                    onChanged: _working || projectPath == null
                        ? null
                        : (version) {
                            if (version != null) _changeVersion(version);
                          },
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                if (projectPath == null)
                  _StoreProfilePicker(
                    projects: projects,
                    scope: _manualCredentialScope,
                    onChanged: _working
                        ? null
                        : (scope) {
                            setState(() {
                              _manualCredentialScope = scope;
                              _resetResults();
                            });
                            _requestOnlineRefresh();
                          },
                  )
                else
                  Text(
                    '凭证配置 · ${_credentialScopeName(projects, _credentialScope)}',
                    style: theme.textTheme.bodySmall,
                  ),
                const SizedBox(height: AppSpacing.sm),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  children: [
                    if (projectPath == null)
                      OutlinedButton.icon(
                        onPressed:
                            _working ||
                                _packages.length == ReviewStore.values.length
                            ? null
                            : () => _chooseApk(),
                        icon: const Icon(Icons.file_open_outlined),
                        label: const Text('选择通用 APK'),
                      )
                    else
                      OutlinedButton.icon(
                        onPressed: _working
                            ? null
                            : () => _scanProject(projectPath),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重新扫描产物'),
                      ),
                    if (_projectPath != null || _version != null)
                      TextButton(
                        onPressed: _working ? null : _clearSelection,
                        child: Text(
                          _projectPath == null ? '清除 APK' : '切换为手动选包',
                        ),
                      ),
                    if (profile.hasError)
                      TextButton.icon(
                        onPressed: () => ref.invalidate(
                          _storeCredentialProfile(_credentialScope),
                        ),
                        icon: const Icon(Icons.refresh),
                        label: const Text('凭证读取失败，重试'),
                      ),
                  ],
                ),
              ],
            ),
            trailing: TextFormField(
              key: _notesField,
              controller: _notes,
              minLines: 4,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: '更新描述',
                alignLabelWithHint: true,
                hintText: '用于下次提审的所有选中渠道',
              ),
              validator: (text) =>
                  (text ?? '').trim().isEmpty ? '请输入更新描述' : null,
            ),
          ),
          if (access != null &&
              (access.locked || access.pending.isNotEmpty)) ...[
            const SizedBox(height: AppSpacing.sm),
            _StoreAuthorizationNotice(
              profile: access,
              scope: _credentialScope,
              enabled: !_working && !profile.isLoading,
            ),
          ],
          if (_working && _activeStore == null) ...[
            const SizedBox(height: AppSpacing.sm),
            const LinearProgressIndicator(),
          ],
          if (_problem case final problem?) ...[
            const SizedBox(height: AppSpacing.sm),
            Semantics(
              liveRegion: true,
              child: Text(
                problem,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _storeCard(
    ReviewStore store,
    bool hasProject,
    StoreCredentialProfile credentials,
    bool loadingCredentials, {
    required bool sideBySideVersions,
  }) {
    final ready = credentials.containsKey(store);
    final locked = credentials.needsAuthorization(store);
    final receipt = _record?.channels[store.name];
    final combined = store == ReviewStore.xiaomi;
    final uploaded = _isUploaded(store, credentials);
    final apk = uploaded ? _uploadedInfo(_uploads[store]!) : _packages[store];
    final busy = _activeStore == store;
    final failure = _failures[store];
    final failed = failure != null && failure != _ReviewFailure.draftPending;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final code = int.tryParse(apk?.versionCode ?? '') ?? receipt?.versionCode;
    final matchesReceipt =
        receipt != null &&
        receipt.versionCode == code &&
        (apk == null || apk.packageName == receipt.packageName) &&
        (!uploaded ||
            _uploads[store]!.artifact.fingerprint == receipt.fingerprint);
    StoreVersionStatus? current(StoreVersionKind kind) =>
        _versionErrors.containsKey((store, kind))
        ? null
        : _status[(store, kind)];
    final review = current(StoreVersionKind.review);
    final online = current(StoreVersionKind.online);
    final sameReview = code != null && review?.code == code;
    final task = sameReview && review!.isPublishTask ? review : null;
    final sameLive =
        code != null && online?.code == code && online?.label == '已上架';
    final receiptState = matchesReceipt ? receipt.state : null;
    final submitted = _feedback[store] == '已提交' || receiptState == '已提交';
    final (stage, tone) = switch (true) {
      _ when busy => ('处理中', _ReviewTone.active),
      _ when locked => ('待授权', _ReviewTone.warning),
      _ when task?.reviewState == StoreReviewState.processingFailed => (
        '发布处理失败',
        _ReviewTone.error,
      ),
      _ when failure?.isDraftCheck == true => (
        'APK 已上传 · 未提审',
        failed ? _ReviewTone.error : _ReviewTone.warning,
      ),
      _
          when failed &&
              uploaded &&
              (store == ReviewStore.oppo || store == ReviewStore.vivo) =>
        ('APK 已上传 · 提审失败', _ReviewTone.error),
      _ when failed => ('操作失败', _ReviewTone.error),
      _ when sameLive => ('该版本已上架', _ReviewTone.success),
      _ when sameReview && review!.reviewing => ('该版本审核中', _ReviewTone.active),
      _
          when sameReview &&
              review!.reviewState == StoreReviewState.pendingRelease =>
        ('该版本待上架', _ReviewTone.warning),
      _ when sameReview && review!.reviewState == StoreReviewState.approved => (
        '该版本审核通过',
        _ReviewTone.success,
      ),
      _ when task?.reviewState == StoreReviewState.processing => (
        '发布处理中',
        _ReviewTone.active,
      ),
      _ when task?.reviewState == StoreReviewState.processed => (
        '发布处理成功',
        _ReviewTone.success,
      ),
      _ when submitted => ('已提交', _ReviewTone.success),
      _ when receiptState != null => (receiptState, _ReviewTone.warning),
      _ when uploaded && combined => ('已就绪', _ReviewTone.active),
      _ when uploaded && store.bindsDraftOnUpload => (
        '已关联',
        _ReviewTone.success,
      ),
      _
          when uploaded &&
              (store == ReviewStore.oppo || store == ReviewStore.vivo) =>
        ('已上传 · 待提审关联', _ReviewTone.active),
      _ when uploaded => ('已上传', _ReviewTone.success),
      _ when _missingReferences.contains(store) => (
        '已上传 · 需补传',
        _ReviewTone.warning,
      ),
      _ when loadingCredentials => ('读取凭证', _ReviewTone.active),
      _ when !ready => ('未配置', _ReviewTone.warning),
      _ when apk == null => ('待选包', _ReviewTone.neutral),
      _ => ('待上传', _ReviewTone.neutral),
    };
    final feedback = !busy && task != null && !sameLive
        ? task.detail
        : _feedback[store];
    final versionTiles = [
      for (final kind in StoreVersionKind.values)
        _versionTile(store, kind, canRefresh: ready && _canRefreshVersions),
    ];
    return WorkbenchPanel(
      padding: AppSpacing.cardPaddingSmall,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: AppRadius.mdAll,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: Icon(
                    Icons.storefront_outlined,
                    size: 19,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Tooltip(
                  message: store.label,
                  excludeFromSemantics: true,
                  child: Text(
                    store.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: '选择已上传 APK',
                onPressed: ready && !_working
                    ? () => _showUploadHistory(store)
                    : null,
                icon: const Icon(Icons.history, size: 19),
              ),
              IconButton(
                tooltip: locked
                    ? '待授权'
                    : ready
                    ? '修改凭证'
                    : '配置凭证',
                onPressed: _working || loadingCredentials || locked
                    ? null
                    : () => _configure(store),
                icon: const Icon(Icons.key_outlined, size: 19),
              ),
              GestureDetector(
                onSecondaryTapUp: (details) =>
                    _websiteMenu(store, details.globalPosition),
                child: IconButton(
                  tooltip: '官网',
                  onPressed: () => _openWebsite(store),
                  icon: const Icon(Icons.open_in_new, size: 18),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          if (sideBySideVersions)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpacing.sm,
              children: [
                for (final tile in versionTiles) Expanded(child: tile),
              ],
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpacing.sm,
              children: versionTiles,
            ),
          const SizedBox(height: AppSpacing.md),
          _channelArtifact(store, apk, hasProject: hasProject),
          if (combined && review?.code != null)
            Text(
              '小米最新推送 · ${_versionText(review!)}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          if (apk == null && matchesReceipt)
            Text(
              '本机记录 · ${receipt.packageName} · versionCode ${receipt.versionCode}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: Tooltip(
              message: stage == '已上传 · 待提审关联' && store == ReviewStore.oppo
                  ? 'APK 已上传到 OPPO 资源服务器。提交审核并处理成功后才会生成新版本。'
                  : stage == '已上传 · 待提审关联'
                  ? '提交审核时关联 APK'
                  : stage,
              child: _ReviewStatusBadge(label: stage, tone: tone),
            ),
          ),
          if (busy) ...[
            const SizedBox(height: AppSpacing.sm),
            const LinearProgressIndicator(),
          ],
          if (feedback != null &&
              feedback != '已提交' &&
              feedback != '发布处理中' &&
              feedback != stage)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  feedback,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: failed ? colors.error : colors.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          const Spacer(),
          const SizedBox(height: AppSpacing.md),
          const Divider(height: 1),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              if (credentials.pending.contains(store))
                _AuthorizeStoreButton(
                  scope: _credentialScope,
                  store: store,
                  enabled: !_working && !loadingCredentials,
                )
              else ...[
                OutlinedButton.icon(
                  onPressed: locked ? null : () => _upload(store),
                  icon: const Icon(Icons.file_upload_outlined, size: 18),
                  label: Text(
                    combined ? '准备 APK' : (uploaded ? '重新上传 APK' : '上传 APK'),
                  ),
                ),
                FilledButton.icon(
                  onPressed: locked ? null : () => _submit(store),
                  icon: const Icon(Icons.send_outlined, size: 18),
                  label: Text(combined ? '上传并提审' : '提交审核'),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _channelArtifact(
    ReviewStore store,
    ApkInfo? apk, {
    required bool hasProject,
  }) {
    final theme = Theme.of(context);
    final details = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          Icons.insert_drive_file_outlined,
          size: 18,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (apk == null)
                Text(hasProject ? '未匹配 APK' : '未选择 APK')
              else ...[
                Tooltip(
                  message: apk.path.isEmpty ? '已选择上传记录' : apk.path,
                  child: Text(
                    apk.name,
                    style: theme.textTheme.titleSmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '${apk.packageName} · versionCode ${apk.versionCode}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    final choose = TextButton(
      onPressed: _working ? null : () => _chooseApk(store),
      child: Text(apk == null ? '选择 APK' : '更换 APK'),
    );
    return Row(
      children: [
        Expanded(flex: 3, child: details),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          flex: 2,
          child: Align(alignment: Alignment.centerRight, child: choose),
        ),
      ],
    );
  }

  String _versionText(StoreVersionStatus status) => [
    ?status.name,
    if (status.code != null) 'versionCode ${status.code}',
  ].join(' · ');

  Widget _versionTile(
    ReviewStore store,
    StoreVersionKind kind, {
    required bool canRefresh,
  }) {
    final key = (store, kind);
    final error = _versionErrors[key];
    final busy = _versionLoading.contains(key);
    final raw = _status[key];
    // A local submission receipt and an OPPO transfer task belong to the
    // selected APK, never to the store's reported review version.
    final status = error != null || raw?.isPublishTask == true ? null : raw;
    final live = _status[(store, StoreVersionKind.online)];
    final published =
        kind == StoreVersionKind.review &&
        live?.label == '已上架' &&
        live?.code != null &&
        status?.code == live?.code &&
        status?.reviewState == StoreReviewState.approved;
    final version =
        published ||
            status == null ||
            store == ReviewStore.xiaomi && kind == StoreVersionKind.review
        ? ''
        : _versionText(status);
    final label =
        error ??
        (busy
            ? '查询中'
            : published
            ? StoreReviewState.none.label
            : status?.label ?? '待查询');
    final waiting = status == null && !busy && error == null;
    final tone = switch (label) {
      _ when error != null => _ReviewTone.error,
      '审核未通过' || '已撤回' || '已下架' || '已冻结' || '发布处理失败' => _ReviewTone.error,
      '已上架' || '审核通过' => _ReviewTone.success,
      '审核中' || '查询中' || '平台处理中' => _ReviewTone.active,
      '审核通过，待上架' || '审核状态待确认' || '上次确认' => _ReviewTone.warning,
      _ => _ReviewTone.neutral,
    };
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.xs,
          AppSpacing.sm,
          AppSpacing.md,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    kind.label,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '刷新${kind.label}',
                  onPressed: canRefresh && !busy
                      ? () => _query(store, kind)
                      : null,
                  iconSize: 16,
                  icon: busy
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                ),
              ],
            ),
            Semantics(
              liveRegion: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (version.isNotEmpty)
                    Text(
                      version,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  if (version.isNotEmpty) const SizedBox(height: AppSpacing.xs),
                  if (waiting)
                    Semantics(
                      label: label,
                      excludeSemantics: true,
                      child: Text(
                        '—',
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    )
                  else if (label.length <= 10)
                    _ReviewStatusBadge(label: label, tone: tone)
                  else
                    Text(
                      label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: error == null
                            ? colors.onSurfaceVariant
                            : colors.error,
                      ),
                    ),
                  if (!busy &&
                      !published &&
                      error == null &&
                      status?.detail != null)
                    Text(status!.detail!, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _ReviewFailure {
  operation,
  draftPending,
  draftConflict;

  bool get isDraftCheck => this != operation;
}

enum _ReviewTone { neutral, active, success, warning, error }

class _ReviewStatusBadge extends StatelessWidget {
  const _ReviewStatusBadge({required this.label, required this.tone});

  final String label;
  final _ReviewTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (icon, background, foreground) = switch (tone) {
      _ReviewTone.neutral => (
        Icons.circle_outlined,
        colors.surfaceContainer,
        colors.onSurfaceVariant,
      ),
      _ReviewTone.active => (
        Icons.schedule_outlined,
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      _ReviewTone.success => (
        Icons.check_circle_outline,
        colors.secondaryContainer,
        colors.onSecondaryContainer,
      ),
      _ReviewTone.warning => (
        Icons.warning_amber_outlined,
        colors.tertiaryContainer,
        colors.onTertiaryContainer,
      ),
      _ReviewTone.error => (
        Icons.error_outline,
        colors.errorContainer,
        colors.onErrorContainer,
      ),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.mdAll,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: foreground),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _WebsiteAction { copy, browser }

class _StoreCredentialDialog extends StatefulWidget {
  const _StoreCredentialDialog({
    required this.store,
    required this.scopeName,
    this.initial,
  });
  final ReviewStore store;
  final String scopeName;
  final List<String>? initial;

  @override
  State<_StoreCredentialDialog> createState() => _StoreCredentialDialogState();
}

class _StoreCredentialDialogState extends State<_StoreCredentialDialog> {
  final _form = GlobalKey<FormState>();
  late final _fields = [
    for (var i = 0; i < widget.store.fields.length; i++)
      TextEditingController(text: widget.initial?.elementAtOrNull(i)),
  ];

  Future<void> _pickAttachment(
    int index,
    String label,
    List<String> extensions,
  ) async {
    try {
      final file = await openFile(
        acceptedTypeGroups: [XTypeGroup(label: label, extensions: extensions)],
      );
      if (mounted && file != null) _fields[index].text = file.path;
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开文件选择器，请手动输入文件路径')));
      }
    }
  }

  Widget _credentialField(int index) {
    final store = widget.store;
    final label = store.fields[index];
    if (store == ReviewStore.vivo && index == 2) {
      const devices = {'': '跟随官网', '1': '手机', '2': '手机和平板', '3': '平板'};
      return DropdownButtonFormField<String>(
        initialValue: _fields[index].text,
        isExpanded: true,
        decoration: InputDecoration(labelText: label),
        items: [
          for (final device in devices.entries)
            DropdownMenuItem(value: device.key, child: Text(device.value)),
        ],
        onChanged: (value) => _fields[index].text = value ?? '',
      );
    }
    final attachment = switch ((store, index)) {
      (ReviewStore.oppo, 2) => '软件版权证明图片',
      (ReviewStore.vivo, 3) => 'vivo 版权材料',
      (ReviewStore.xiaomi, 5) => '小米应用图标',
      _ => null,
    };
    final help = switch ((store, index)) {
      (ReviewStore.oppo, 2) => 'JPG / PNG · 留空沿用官网 copyright_url',
      (ReviewStore.vivo, 3) => 'JPG / PNG 小于 2 MB，或电子证书 PDF 小于 5 MB',
      (ReviewStore.vivo, 4) => '最多 5 组，使用 testAccount 和 testPassword',
      (ReviewStore.vivo, 5) => '账号管理 → 账号信息 · 与下方密钥配套填写',
      (ReviewStore.xiaomi, 4) => '使用 zh_CN 结构，示例见「如何获取凭证」',
      (ReviewStore.xiaomi, 5) => 'JPG / PNG · 留空不上传图标',
      _ => null,
    };
    return TextFormField(
      controller: _fields[index],
      autofocus: index == 0,
      obscureText: store.secretFields.contains(index),
      autocorrect: false,
      enableSuggestions: false,
      maxLines: store == ReviewStore.xiaomi && index == 2 ? 5 : 1,
      decoration: InputDecoration(
        labelText: label,
        helperText: help,
        helperMaxLines: 2,
        errorMaxLines: 3,
        suffixIcon: attachment == null
            ? null
            : IconButton(
                tooltip: '选择$attachment',
                icon: const Icon(Icons.folder_open_outlined),
                onPressed: () => _pickAttachment(index, attachment, [
                  'jpg',
                  'jpeg',
                  'png',
                  if (store == ReviewStore.vivo) 'pdf',
                ]),
              ),
      ),
      validator: (text) {
        final value = text?.trim() ?? '';
        if (!store.optionalFields.contains(index) && value.isEmpty) {
          return '请填写$label';
        }
        if (index == 4 &&
            (store == ReviewStore.vivo || store == ReviewStore.xiaomi)) {
          return storeTestAccountError(store, value);
        }
        if (store == ReviewStore.vivo &&
            (index == 5 || index == 6) &&
            value.isEmpty &&
            _fields[index == 5 ? 6 : 5].text.trim().isNotEmpty) {
          return '请同时填写在架查询账号和密钥';
        }
        return null;
      },
    );
  }

  @override
  void dispose() {
    for (final controller in _fields) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('${widget.store.label} API 凭证'),
    content: SizedBox(
      width: 420,
      child: Form(
        key: _form,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('凭证配置 · ${widget.scopeName}'),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (context) =>
                        _StoreCredentialGuide(store: widget.store),
                  ),
                  icon: const Icon(Icons.help_outline),
                  label: const Text('如何获取凭证'),
                ),
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < _fields.length; i++) ...[
                if (widget.store == ReviewStore.vivo && i == 5) ...[
                  const Divider(),
                  Text(
                    '线上版本查询（可选）',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                ],
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _credentialField(i),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
    actions: [
      if (widget.initial != null)
        TextButton(
          onPressed: () async {
            final allowed = await confirmDeletion(
              context,
              title: '删除平台凭证',
              message: '删除「${widget.scopeName}」中的 ${widget.store.label} 凭证？',
            );
            if (allowed && context.mounted) Navigator.pop(context, <String>[]);
          },
          child: const Text('删除凭证'),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () {
          if (!_form.currentState!.validate()) return;
          Navigator.pop(context, [
            for (final field in _fields) field.text.trim(),
          ]);
        },
        child: const Text('保存'),
      ),
    ],
  );
}

class _ReviewPackageDialog extends StatefulWidget {
  const _ReviewPackageDialog({required this.store, required this.kind});
  final ReviewStore store;
  final StoreVersionKind kind;
  @override
  State<_ReviewPackageDialog> createState() => _ReviewPackageDialogState();
}

class _ReviewPackageDialogState extends State<_ReviewPackageDialog> {
  final _form = GlobalKey<FormState>();
  String _package = '';

  void _query() {
    if (_form.currentState!.validate()) Navigator.pop(context, _package.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('${widget.store.label} · 查询${widget.kind.label}'),
    content: SizedBox(
      width: 380,
      child: Form(
        key: _form,
        child: TextFormField(
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '应用包名',
            hintText: 'com.example.app',
          ),
          onChanged: (value) => _package = value,
          onFieldSubmitted: (_) => _query(),
          validator: (value) =>
              ReviewArtifact.isPackageName(value?.trim() ?? '')
              ? null
              : '请输入有效的 Android 应用包名',
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _query, child: const Text('查询')),
    ],
  );
}
