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
  final _failed = <ReviewStore>{};
  final _versionLoading = <(ReviewStore, StoreVersionKind)>{};
  final _versionErrors = <(ReviewStore, StoreVersionKind), String>{};
  bool _onlineRefreshPending = false;
  bool _onlineRefreshScheduled = false;
  int _versionRun = 0;
  final _uploads = <ReviewStore, StoreReviewUpload>{};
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
  StoreVersionKind? _activeVersionQuery;
  bool _working = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.visible) unawaited(_openInitialProject());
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
    final workspace = ref.read(fvmControllerProvider);
    final path = workspace.selectedManagedProjectPath;
    if (path != null &&
        workspace.managedProjects.any(
          (project) => project.path == path && project.pathExists,
        )) {
      final profile = await ref
          .read(_storeCredentialProfile(path).future)
          .then(
            (value) => value,
            onError: (Object _, StackTrace _) =>
                const <ReviewStore, List<String>>{},
          );
      if (!mounted || !widget.visible) return;
      if (profile.isNotEmpty &&
          !_working &&
          _projectPath == null &&
          _manualPackage == null) {
        await _scanProject(path);
        return;
      }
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
        _working ||
        !widget.visible) {
      return;
    }
    _onlineRefreshScheduled = true;
    scheduleMicrotask(() {
      _onlineRefreshScheduled = false;
      if (!mounted || !widget.visible || !_onlineRefreshPending || _working) {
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
    final packages = _packages;
    final receipts = _record?.channels;
    if (credentials.isEmpty ||
        (projectPath == null && packages.isEmpty && receipts == null)) {
      return;
    }
    final run = ++_versionRun;
    final service = _service;
    final knownPackages = {
      for (final store in credentials.keys)
        store:
            receipts?[store.name]?.packageName ?? packages[store]?.packageName,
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
              receipts?[store.name]?.versionCode ??
              int.tryParse(packages[store]?.versionCode ?? '');
          for (final kind in kinds) {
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
    try {
      final result = await service.query(
        key.$1,
        credentials,
        packageName,
        kind: key.$2,
        versionCode: versionCode,
      );
      if (_isVersionRunCurrent(run)) setState(() => _status[key] = result);
    } on Object catch (error) {
      if (_isVersionRunCurrent(run)) {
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
    if (_version != null && _version != version) _notes.clear();
    _version = version;
    _record = record;
    if (record != null) _notes.text = record.notes;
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
          _uploads.remove(store);
        }
        if (_version == null) _selectVersion(apk.versionName, record);
        _problem = null;
        _cancelVersionRefresh();
        _status.removeWhere((key, _) => key.$1 == store);
        _feedback.remove(store);
        _failed.remove(store);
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
    _status.clear();
    _feedback.clear();
    _failed.clear();
    _uploads.clear();
  }

  String _message(Object error) =>
      error is StoreReviewException ? error.message : '操作未完成，请检查本地文件或到平台官网确认';

  Future<void> _configure(ReviewStore store) async {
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
    if (!mounted || !changed) return;
    setState(() {
      _cancelVersionRefresh();
      _status.removeWhere((key, _) => key.$1 == store);
      _feedback.remove(store);
      _failed.remove(store);
      _uploads.remove(store);
    });
    _requestOnlineRefresh();
  }

  Map<ReviewStore, List<String>> get _credentials =>
      ref.read(_storeCredentialProfile(_credentialScope)).asData?.value ??
      const {};

  Future<void> _query(ReviewStore store, StoreVersionKind kind) async {
    final receipt = _record?.channels[store.name];
    final apk = _packages[store];
    final credentials = _credentials[store];
    if (_working ||
        credentials == null ||
        _versionLoading.contains((store, kind))) {
      return;
    }
    final projectPath = _projectPath;
    var packageName = receipt?.packageName ?? apk?.packageName;
    if (projectPath == null && packageName == null) {
      packageName = await _askPackage(store, kind);
      if (packageName == null || !mounted) return;
    }

    _startOperation(store, null, versionQuery: kind);
    _versionErrors.remove((store, kind));
    try {
      if (packageName == null && projectPath != null) {
        packageName = await ref
            .read(localProjectServiceProvider)
            .readAndroidApplicationId(projectPath);
      }
      if (!ReviewArtifact.isPackageName(packageName ?? '')) {
        throw const StoreReviewException(
          '未能从项目读取 Android 包名，请检查 applicationId 或选择该渠道 APK',
        );
      }
      final status = await _service.query(
        store,
        credentials,
        packageName!,
        kind: kind,
        versionCode:
            receipt?.versionCode ?? int.tryParse(apk?.versionCode ?? ''),
      );
      if (!mounted) return;
      setState(() {
        _status[(store, kind)] = status;
        _feedback.remove(store);
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() => _versionErrors[(store, kind)] = _message(error));
      }
    } finally {
      _finishOperation();
    }
  }

  Future<String?> _askPackage(ReviewStore store, StoreVersionKind kind) =>
      showDialog<String>(
        context: context,
        builder: (context) => _ReviewPackageDialog(store: store, kind: kind),
      );

  bool _canUpload(
    ReviewStore store,
    Map<ReviewStore, List<String>> credentials,
  ) =>
      credentials.containsKey(store) &&
      _packages.containsKey(store) &&
      !(_record?.channels.containsKey(store.name) ?? false);

  bool _isUploaded(
    ReviewStore store,
    Map<ReviewStore, List<String>> credentials,
  ) => _uploads[store]?.matchesCredentials(credentials[store]) ?? false;

  Future<void> _upload(ReviewStore store) async {
    if (_working || !_canUpload(store, _credentials)) return;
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
    );
    setState(() => _uploads.remove(store));
    try {
      final apk = await _prepareApk(shown);
      final upload = await _service.upload(
        store: store,
        credentials: credentials,
        apk: apk,
        releaseScope: scope,
      );
      if (mounted) {
        setState(() {
          _uploads[store] = upload;
          _feedback.remove(store);
        });
      }
    } on Object catch (error) {
      _showOperationError(store, error);
    }
  }

  Future<void> _submit(ReviewStore store) => _submitChannels([store]);

  Future<void> _bulkUpload() async {
    final credentials = _credentials;
    final stores = ReviewStore.values
        .where(
          (store) =>
              _canUpload(store, credentials) &&
              !_isUploaded(store, credentials),
        )
        .toList();
    if (_working || stores.isEmpty) return;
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
    final uploads = {
      for (final store in stores)
        if (_canUpload(store, credentials) && _isUploaded(store, credentials))
          store: _uploads[store]!,
    };
    final scope = _releaseScope;
    if (_working || uploads.isEmpty || scope == null) return;
    if (!_form.currentState!.validate()) {
      await Scrollable.ensureVisible(_notesField.currentContext!);
      return;
    }
    final notes = _notes.text.trim();
    final confirmed = await _confirmChannels(
      title: uploads.length == 1
          ? '确认向${uploads.keys.single.label}提交审核'
          : '确认批量提交审核',
      confirmLabel: '确认提审',
      files: {for (final store in uploads.keys) store: _packages[store]!},
      detail:
          '$notes\n\n审核通过后按平台的立即发布流程上架。'
          '${uploads.containsKey(ReviewStore.xiaomi) ? '\n小米将在这一步上传并提审。' : ''}',
    );
    if (!mounted || confirmed != true) return;
    try {
      for (final entry in uploads.entries) {
        if (!mounted) return;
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
          child: const Text('取消'),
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
          _feedback.remove(store);
          _status.remove((store, StoreVersionKind.review));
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
            if (record?.channels.containsKey(store.name) ?? false) {
              _uploads.remove(store);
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
    String? message, {
    StoreVersionKind? versionQuery,
  }) => setState(() {
    _working = true;
    _activeStore = store;
    _activeVersionQuery = versionQuery;
    _failed.remove(store);
    if (message == null) {
      _feedback.remove(store);
    } else {
      _feedback[store] = message;
    }
  });

  void _showOperationError(ReviewStore store, Object error) {
    if (mounted) {
      setState(() {
        _failed.add(store);
        _feedback[store] = _message(error);
      });
    }
  }

  void _finishOperation() {
    if (mounted) {
      setState(() {
        _working = false;
        _activeStore = null;
        _activeVersionQuery = null;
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
          if (mounted) _websiteNotice('已复制官网链接');
        } on Object {
          if (mounted) _websiteNotice('无法复制链接');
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
      if (mounted) _websiteNotice('无法使用所选浏览器打开官网');
    }
  }

  void _websiteNotice(String message) => ScaffoldMessenger.of(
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
        profile.asData?.value ?? const <ReviewStore, List<String>>{};
    return WorkbenchScrollPage(
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const WorkbenchPageHeader(title: '发布提审'),
            const SizedBox(height: AppSpacing.lg),
            _releaseSetup(
              projects,
              availableProjects,
              projectPath,
              profile.hasError,
            ),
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
    Map<ReviewStore, List<String>> credentials,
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

  Widget _storeToolbar(Map<ReviewStore, List<String>> credentials) {
    final hasTargets =
        _projectPath != null ||
        _packages.isNotEmpty ||
        (_record?.channels.isNotEmpty ?? false);
    final canRefresh =
        !_working &&
        _versionLoading.isEmpty &&
        credentials.isNotEmpty &&
        hasTargets;
    final canUpload =
        !_working &&
        ReviewStore.values.any(
          (store) =>
              _canUpload(store, credentials) &&
              !_isUploaded(store, credentials),
        );
    final canSubmit =
        !_working &&
        ReviewStore.values.any(
          (store) =>
              _canUpload(store, credentials) && _isUploaded(store, credentials),
        );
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
          onPressed: canUpload ? _bulkUpload : null,
          icon: const Icon(Icons.file_upload_outlined),
          label: const Text('批量上传'),
        ),
        FilledButton.icon(
          onPressed: canSubmit
              ? () => _submitChannels(ReviewStore.values)
              : null,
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
    bool credentialError,
  ) {
    final theme = Theme.of(context);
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
                    if (credentialError)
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
              enabled: !_working,
              readOnly: _record != null,
              minLines: 4,
              maxLines: 6,
              maxLength: 200,
              decoration: InputDecoration(
                labelText: '更新描述',
                alignLabelWithHint: true,
                hintText: '所有渠道共用',
                suffixIcon: _record == null
                    ? null
                    : const Tooltip(
                        message: '本版本已保存更新描述',
                        child: Icon(Icons.lock_outline, size: 18),
                      ),
              ),
              validator: (text) {
                final size = text?.trim().runes.length ?? 0;
                return size >= 5 && size <= 200 ? null : '请输入 5–200 字符';
              },
            ),
          ),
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
    Map<ReviewStore, List<String>> credentials,
    bool loadingCredentials, {
    required bool sideBySideVersions,
  }) {
    final ready = credentials.containsKey(store);
    final receipt = _record?.channels[store.name];
    final apk = _packages[store];
    final combined = store == ReviewStore.xiaomi;
    final uploaded = _isUploaded(store, credentials);
    final canOperate = !_working && _canUpload(store, credentials);
    final busy = _activeStore == store && _activeVersionQuery == null;
    final failed = _failed.contains(store);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (stage, tone) = switch (receipt?.state) {
      '已提交' => ('已提交', _ReviewTone.success),
      final String value => (value, _ReviewTone.warning),
      null when failed => ('操作失败', _ReviewTone.error),
      null when busy => ('处理中', _ReviewTone.active),
      null when uploaded && combined => ('已就绪', _ReviewTone.active),
      null when uploaded && store.bindsDraftOnUpload => (
        '已关联',
        _ReviewTone.success,
      ),
      null when uploaded => ('已上传', _ReviewTone.success),
      null when loadingCredentials => ('读取凭证', _ReviewTone.active),
      null when !ready => ('未配置', _ReviewTone.warning),
      null when apk == null => ('待选包', _ReviewTone.neutral),
      null => ('待上传', _ReviewTone.neutral),
    };
    final versionTiles = [
      for (final kind in StoreVersionKind.values)
        _versionTile(
          store,
          kind,
          canRefresh: ready && !_working,
          receipt: receipt,
        ),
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
                child: Text(
                  store.label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                tooltip: ready ? '修改凭证' : '配置凭证',
                onPressed: _working || loadingCredentials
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
          _channelArtifact(
            store,
            apk,
            hasProject: hasProject,
            canChoose: receipt == null,
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: Tooltip(
              message: uploaded && !store.bindsDraftOnUpload && !combined
                  ? '提交审核时关联 APK'
                  : stage,
              child: _ReviewStatusBadge(label: stage, tone: tone),
            ),
          ),
          if (busy) ...[
            const SizedBox(height: AppSpacing.sm),
            const LinearProgressIndicator(),
          ],
          if (_feedback[store] case final feedback?)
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
              OutlinedButton.icon(
                onPressed: canOperate ? () => _upload(store) : null,
                icon: const Icon(Icons.file_upload_outlined, size: 18),
                label: Text(
                  combined ? '准备 APK' : (uploaded ? '重新上传 APK' : '上传 APK'),
                ),
              ),
              FilledButton.icon(
                onPressed: canOperate && uploaded ? () => _submit(store) : null,
                icon: const Icon(Icons.send_outlined, size: 18),
                label: Text(combined ? '上传并提审' : '提交审核'),
              ),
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
    required bool canChoose,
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
                  message: apk.path,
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
    if (!canChoose) return details;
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

  Widget _versionTile(
    ReviewStore store,
    StoreVersionKind kind, {
    required bool canRefresh,
    required ReviewReceipt? receipt,
  }) {
    final key = (store, kind);
    final status = _status[key];
    final localReview =
        kind == StoreVersionKind.review &&
            status?.code == null &&
            status?.name == null
        ? receipt
        : null;
    final versionName = status?.name ?? (localReview == null ? null : _version);
    final code = status?.code ?? localReview?.versionCode;
    final version = [
      ?versionName,
      if (code != null) 'versionCode $code',
    ].join(' · ');
    final error = _versionErrors[key];
    final busy =
        _versionLoading.contains(key) ||
        (_activeStore == store && _activeVersionQuery == kind);
    final label =
        error ?? (busy ? '查询中' : status?.label ?? localReview?.state ?? '待查询');
    final waiting =
        status == null && localReview == null && !busy && error == null;
    final tone = switch (label) {
      _ when error != null => _ReviewTone.error,
      '审核未通过' || '已撤回' || '已下架' => _ReviewTone.error,
      '已上架' || '审核通过' => _ReviewTone.success,
      '审核中' || '查询中' => _ReviewTone.active,
      '审核通过，待上架' => _ReviewTone.warning,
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
                      localReview == null ? version : '本机记录 · $version',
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
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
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
      TextEditingController(text: widget.initial?[i]),
  ];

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
              for (var i = 0; i < _fields.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: TextFormField(
                    controller: _fields[i],
                    autofocus: i == 0,
                    obscureText: widget.store.secretFields.contains(i),
                    autocorrect: false,
                    enableSuggestions: false,
                    maxLines: widget.store == ReviewStore.xiaomi && i == 2
                        ? 5
                        : 1,
                    decoration: InputDecoration(
                      labelText: widget.store.fields[i],
                    ),
                    validator: (text) =>
                        !widget.store.optionalFields.contains(i) &&
                            (text == null || text.trim().isEmpty)
                        ? '请填写${widget.store.fields[i]}'
                        : null,
                  ),
                ),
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
