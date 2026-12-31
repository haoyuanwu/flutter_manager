part of '../home_page.dart';

class _DistributionUploadPage extends ConsumerStatefulWidget {
  const _DistributionUploadPage();

  @override
  ConsumerState<_DistributionUploadPage> createState() =>
      _DistributionUploadPageState();
}

class _DistributionUploadPageState
    extends ConsumerState<_DistributionUploadPage> {
  final _notes = TextEditingController();
  final _appName = TextEditingController();
  final _password = TextEditingController();
  PgyerInstallType _installType = PgyerInstallType.public;
  LocalDistributionApk? _apk;
  String? _error;
  bool _choosing = false;
  bool _showSettings = false;

  @override
  void dispose() {
    _notes.dispose();
    _appName.dispose();
    _password.dispose();
    super.dispose();
  }

  void _setApk(LocalDistributionApk? apk, {String? error}) {
    for (final channel in LocalDistributionChannel.values) {
      ref.read(localUploadProvider(channel).notifier).reset();
    }
    setState(() {
      _apk = apk;
      _appName.text = apk?.info.appName ?? '';
      _notes.clear();
      _error = error;
    });
  }

  Future<void> _chooseApk() async {
    if (_choosing ||
        LocalDistributionChannel.values.any(
          (channel) => ref.read(localUploadProvider(channel)).upload != null,
        )) {
      return;
    }
    setState(() => _choosing = true);
    try {
      final file = await ref.read(distributionServiceProvider).chooseApk();
      if (file == null || !mounted) return;
      final apk = await LocalDistributionApk.read(
        file,
        ref.read(apkSigningServiceProvider),
      );
      if (mounted) _setApk(apk);
    } catch (error) {
      if (mounted) {
        _setApk(null, error: error.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pgyer = ref.watch(
      localUploadProvider(LocalDistributionChannel.pgyer),
    );
    final fir = ref.watch(localUploadProvider(LocalDistributionChannel.fir));
    final busy = _choosing || pgyer.upload != null || fir.upload != null;
    final apk = _apk;
    final colors = Theme.of(context).colorScheme;
    return WorkbenchScrollPage(
      maxWidth: 1000,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WorkbenchPageHeader(
            title: '分发上传',
            subtitle: '选择本地 APK，各平台可分别使用全局账号或项目账号。',
            breakpoint: 620,
            actions: [
              OutlinedButton.icon(
                onPressed: () => setState(() => _showSettings = !_showSettings),
                icon: const Icon(Icons.settings_outlined, size: 18),
                label: Text(_showSettings ? '收起配置' : '分发平台配置'),
              ),
            ],
          ),
          const SizedBox(height: 20),
          if (_showSettings) ...[
            Text(
              '这里保存的是全局账号。项目账号请在产物中心配置。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            const _DistributionAccountSettings(),
            const SizedBox(height: 16),
          ],
          WorkbenchSection(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  WorkbenchSectionHeading(
                    icon: Icons.android,
                    title: '本地 APK',
                    trailing: FilledButton.tonalIcon(
                      onPressed: busy ? null : _chooseApk,
                      icon: const Icon(Icons.folder_open, size: 18),
                      label: Text(
                        _choosing
                            ? '正在选择…'
                            : apk == null
                            ? '选择 APK 文件'
                            : '更换 APK',
                      ),
                    ),
                  ),
                  if (apk != null) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: Tooltip(
                            message: apk.file.path,
                            child: Text(
                              apk.file.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTextStyles.h4,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(_formatArtifactSize(apk.file.size)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      apk.hasVersion
                          ? '${apk.info.packageName} · ${apk.info.versionName} · versionCode ${apk.info.versionCode}'
                          : '未能读取包名和版本，仍可上传到蒲公英。',
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      apk.file.path,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(_error!, style: TextStyle(color: colors.error)),
                  ],
                  const SizedBox(height: 16),
                  TextField(
                    controller: _notes,
                    enabled: apk != null && !busy,
                    minLines: 1,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: '更新说明（可选）',
                      prefixIcon: Icon(Icons.notes_outlined),
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          WorkbenchSplitSections(
            breakpoint: 650,
            leading: _platform(LocalDistributionChannel.pgyer, pgyer),
            trailing: _platform(LocalDistributionChannel.fir, fir),
          ),
        ],
      ),
    );
  }

  Widget _platform(LocalDistributionChannel channel, LocalUploadState state) {
    final isPgyer = channel == LocalDistributionChannel.pgyer;
    final controller = ref.read(localUploadProvider(channel).notifier);
    final projects = ref.watch(
      fvmControllerProvider.select((s) => s.managedProjects),
    );
    final accounts = projects.where(
      (p) => channel.projectCredential(p).isNotEmpty,
    );
    final global = ref.watch(globalDistributionConfiguredProvider(channel));
    final configured = state.account.isEmpty
        ? global
        : accounts.any((project) => project.path == state.account);
    final task = state.upload;
    final enabled = !_choosing && task == null;
    final apk = _apk;
    final colors = Theme.of(context).colorScheme;
    final missingVersion = !isPgyer && apk != null && !apk.hasVersion;
    return WorkbenchSection(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            WorkbenchSectionHeading(
              icon: isPgyer
                  ? Icons.cloud_upload_outlined
                  : Icons.rocket_launch_outlined,
              title: channel.label,
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              key: ValueKey('local-account-${channel.name}'),
              initialValue: state.account,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '分发账号',
                prefixIcon: Icon(Icons.key_outlined),
                border: OutlineInputBorder(),
              ),
              items: [
                DropdownMenuItem(
                  value: '',
                  child: Text(global ? '全局账号' : '全局账号（未配置）'),
                ),
                if (state.account.isNotEmpty && !configured)
                  DropdownMenuItem(
                    value: state.account,
                    enabled: false,
                    child: const Text('项目账号已不可用'),
                  ),
                for (final project in accounts)
                  DropdownMenuItem(
                    value: project.path,
                    child: Tooltip(
                      message: project.path,
                      child: Text(
                        '项目 · ${project.displayName}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
              ],
              onChanged: enabled
                  ? (value) {
                      if (value != null && value != state.account) {
                        controller.reset(account: value);
                      }
                    }
                  : null,
            ),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: kMinInteractiveDimension,
              ),
              child: isPgyer
                  ? _PgyerInstallTypeField(
                      value: _installType,
                      onChanged: enabled
                          ? (type) => setState(() => _installType = type)
                          : null,
                    )
                  : TextField(
                      controller: _appName,
                      enabled: enabled && apk != null && !missingVersion,
                      decoration: const InputDecoration(
                        labelText: '应用名称',
                        hintText: '从 APK 读取，可修改',
                        border: OutlineInputBorder(),
                      ),
                    ),
            ),
            if (isPgyer && _installType == PgyerInstallType.password) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _password,
                enabled: enabled,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '安装密码',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
            if (task != null)
              _UploadProgress(
                channel: channel.label,
                upload: task,
                progress: state.progress,
                phase: state.phase,
                fileSent: controller.fileSent,
                onCancel: controller.cancel,
              )
            else ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed:
                    !enabled || !configured || apk == null || missingVersion
                    ? null
                    : () => controller.upload(
                        apk,
                        appName: _appName.text,
                        notes: _notes.text,
                        installType: _installType,
                        password: _password.text,
                      ),
                icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                label: Text(isPgyer ? '上传到蒲公英' : '上传到 fir.im'),
              ),
              if (!configured ||
                  missingVersion ||
                  state.error != null ||
                  state.phase.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  !configured
                      ? '请在分发平台配置中填写${isPgyer ? '蒲公英 API Key' : 'fir.im API Token'}，或选择已配置的项目账号。'
                      : missingVersion
                      ? 'fir.im 需要包名和版本，请检查 Android SDK Build-Tools 后重新选择 APK。'
                      : state.error ?? state.phase,
                  style: TextStyle(
                    color: state.error != null
                        ? colors.error
                        : colors.onSurfaceVariant,
                  ),
                ),
              ],
              if (state.downloadUrl case final url?) ...[
                const SizedBox(height: 4),
                SelectableText(url),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton.icon(
                      onPressed: () => _copyLink(url),
                      icon: const Icon(Icons.copy_outlined, size: 16),
                      label: const Text('复制链接'),
                    ),
                    TextButton.icon(
                      onPressed: () => _openExternalUrl(url, context: context),
                      icon: const Icon(Icons.open_in_browser, size: 16),
                      label: const Text('打开下载页'),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _copyLink(String url) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await Clipboard.setData(ClipboardData(text: url));
      if (mounted) {
        messenger.showSnackBar(const SnackBar(content: Text('已复制下载链接')));
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(const SnackBar(content: Text('无法复制下载链接')));
      }
    }
  }
}
