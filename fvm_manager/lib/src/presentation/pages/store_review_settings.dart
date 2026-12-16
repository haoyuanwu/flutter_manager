part of '../home_page.dart';

final _storeCredentialProfile =
    FutureProvider.family<Map<ReviewStore, List<String>>, String>(
      (ref, scope) => ref.watch(storeReviewCredentialsProvider).load(scope),
    );

String _credentialScopeName(List<FlutterProject> projects, String scope) =>
    scope == defaultStoreCredentialScope
    ? '通用配置'
    : projects
              .where((project) => project.path == scope)
              .firstOrNull
              ?.displayName ??
          scope;

Future<bool> _editStoreCredentials(
  BuildContext context,
  WidgetRef ref, {
  required ReviewStore store,
  required String scope,
  required String scopeName,
}) async {
  try {
    final vault = ref.read(storeReviewCredentialsProvider);
    final profile = await ref.read(_storeCredentialProfile(scope).future);
    if (!context.mounted) return false;
    final values = await showDialog<List<String>>(
      context: context,
      builder: (context) => _StoreCredentialDialog(
        store: store,
        scopeName: scopeName,
        initial: profile[store],
      ),
    );
    if (values == null || !context.mounted) return false;
    if (values.isEmpty) {
      await vault.remove(scope, store);
    } else {
      await vault.save(scope, store, values);
    }
    if (context.mounted) ref.invalidate(_storeCredentialProfile(scope));
    return true;
  } on Object {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法读取或保存商店凭证，请检查系统凭证服务后重试。')),
      );
    }
    return false;
  }
}

class _StoreProfilePicker extends StatelessWidget {
  const _StoreProfilePicker({
    required this.projects,
    required this.scope,
    required this.onChanged,
  });

  final List<FlutterProject> projects;
  final String scope;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final validScope = projects.any((project) => project.path == scope)
        ? scope
        : defaultStoreCredentialScope;
    return DropdownButtonFormField<String>(
      key: ValueKey(validScope),
      initialValue: validScope,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: '凭证配置',
        prefixIcon: Icon(Icons.key_outlined),
      ),
      items: [
        const DropdownMenuItem(
          value: defaultStoreCredentialScope,
          child: Text('通用配置'),
        ),
        for (final project in projects)
          DropdownMenuItem(
            value: project.path,
            child: Text(project.displayName, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (value) {
              if (value != null) onChanged!(value);
            },
    );
  }
}

class _StoreReviewSettings extends ConsumerStatefulWidget {
  const _StoreReviewSettings({required this.projects});
  final List<FlutterProject> projects;

  @override
  ConsumerState<_StoreReviewSettings> createState() =>
      _StoreReviewSettingsState();
}

class _StoreReviewSettingsState extends ConsumerState<_StoreReviewSettings> {
  String _scope = defaultStoreCredentialScope;
  bool _editing = false;

  @override
  Widget build(BuildContext context) {
    final scope = widget.projects.any((project) => project.path == _scope)
        ? _scope
        : defaultStoreCredentialScope;
    final profile = ref.watch(_storeCredentialProfile(scope));
    return WorkbenchPanel(
      title: '发布提审凭证',
      icon: Icons.rocket_launch_outlined,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StoreProfilePicker(
            projects: widget.projects,
            scope: scope,
            onChanged: _editing
                ? null
                : (value) => setState(() => _scope = value),
          ),
          const SizedBox(height: 8),
          Text(
            '项目凭证独立保存。手动选包可使用通用配置，也可指定项目凭证。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          if (profile.isLoading)
            const LinearProgressIndicator()
          else if (profile.hasError)
            TextButton.icon(
              onPressed: () => ref.invalidate(_storeCredentialProfile(scope)),
              icon: const Icon(Icons.refresh),
              label: const Text('凭证读取失败，重试'),
            )
          else
            for (final store in ReviewStore.values)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(store.label),
                subtitle: Text(
                  profile.requireValue.containsKey(store) ? '已配置' : '未配置',
                ),
                trailing: TextButton(
                  onPressed: _editing
                      ? null
                      : () async {
                          setState(() => _editing = true);
                          try {
                            await _editStoreCredentials(
                              context,
                              ref,
                              store: store,
                              scope: scope,
                              scopeName: _credentialScopeName(
                                widget.projects,
                                scope,
                              ),
                            );
                          } finally {
                            if (mounted) setState(() => _editing = false);
                          }
                        },
                  child: const Text('配置凭证'),
                ),
              ),
        ],
      ),
    );
  }
}

class _StoreCredentialGuide extends ConsumerWidget {
  const _StoreCredentialGuide({required this.store});

  final ReviewStore store;

  ({List<String> steps, String? helpUrl}) get _guide => switch (store) {
    ReviewStore.huawei => (
      steps: const [
        '登录 AppGallery Connect，进入「用户与访问 → API 密钥 → Connect API」。',
        '创建 API 客户端，配置具备发布权限的角色，例如 APP 管理员。此处对接中国站 Connect API。',
        '将同一条 API 客户端记录的「客户端 ID」和「密钥」填入 Client ID 和 Client Secret。',
      ],
      helpUrl:
          'https://developer.huawei.com/consumer/cn/doc/HMS-Guides/appgallerykit-createapiclient/',
    ),
    ReviewStore.honor => (
      steps: const [
        '用管理目标应用的开发者账号登录荣耀开发者服务平台，进入管理中心。',
        '在「开放能力 → 凭证」点击「申请凭证」，获取应用市场 API 传包服务的凭证。',
        '将平台分配的 client_id 和密钥填入 Client ID 和 Client Secret。',
      ],
      helpUrl: 'https://developer.honor.com/cn/doc/guides/101359',
    ),
    ReviewStore.oppo => (
      steps: const [
        '登录 OPPO 开放平台，进入「管理中心 → 产品 → 我的 API」。',
        '在「API 服务」的客户端应用页面新建应用，按页面提示申请软件商店 API 服务。',
        '将同一条客户端应用的 client_id 和 client_secret 填入 Client ID 和 Client Secret。',
        '官网未返回 copyright_url 时，请选择软件版权证明图片。图片会在确认提审后上传，不使用电子证书 PDF。',
      ],
      helpUrl: 'https://open.oppomobile.com/documentation/page/info?id=10999',
    ),
    ReviewStore.vivo => (
      steps: const [
        '登录 vivo 开放平台，进入「管理中心 → 账号管理 → API 管理」。',
        '点击「立即开通」，开通 API 传包服务。此处使用正式环境凭证。',
        '将平台分配的 access_key 和 access_secret 填入 Access Key 和 Access Secret。',
        '线上版本单独查询时，在「账号管理 → 账号信息」获取接口账号 account 和密钥 secret，填入「线上版本查询」。在「应用详情页 → 商店更新」确认已开通对应能力。',
        '兼容设备默认跟随官网。若平台要求补交版权材料，可选择版权证明图片或电子证书 PDF。留空时不上传附件。',
        '测试账号示例\n[{"testAccount":"账号","testPassword":"密码"}]',
      ],
      helpUrl: 'https://dev.vivo.com.cn/documentCenter/doc/326',
    ),
    ReviewStore.xiaomi => (
      steps: const [
        '登录小米澎湃 OS 开发者平台，进入「管理中心 → 自动发布接口」。',
        '下载公钥文件，用文本编辑器打开，将完整 PEM 文本填入「公钥或证书 PEM」。',
        '点击「获取私钥」，将平台生成的私钥填入「访问密码」。「账号邮箱」填写登录开发者平台的邮箱。',
        '提审需要隐私政策 URL。应用图标留空时不上传，若平台要求补传，请选择 JPG 或 PNG。',
        '测试账号示例\n{"zh_CN":{"accounts":[{"t":1,"a":"账号","p":"密码"}],"auditNotes":"审核说明"}}',
        '登录方式 t 填 1 表示账号密码，填 2 表示手机号和验证码。最多可填 5 组。',
      ],
      helpUrl: 'https://dev.mi.com/xiaomihyperos/documentation/detail?pId=1134',
    ),
    ReviewStore.tencent => (
      steps: const [
        '使用主账号登录腾讯应用开放平台，在「账号管理 → API 发布接口」申请开通，获得 Access Secret。',
        '在开放平台的账号信息中查看 User ID。',
        '从「应用列表 → 目标应用详情」获取该应用的 App ID，并与 User ID 和 Access Secret 一起填写。',
      ],
      helpUrl: null,
    ),
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final guide = _guide;
    Future<void> openGuide(String url) async {
      try {
        await ref.read(externalOpenerProvider).openUrl(url);
      } on Object {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法打开平台页面')));
        }
      }
    }

    return AlertDialog(
      title: Text('${store.label} · 凭证获取方法'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: SelectionArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, step) in guide.steps.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${index + 1}.'),
                      const SizedBox(width: 8),
                      Expanded(child: Text(step)),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (store == ReviewStore.vivo)
          TextButton.icon(
            onPressed: () =>
                openGuide('https://dev.vivo.com.cn/documentCenter/doc/240'),
            icon: const Icon(Icons.open_in_new),
            label: const Text('在架查询指引'),
          ),
        TextButton.icon(
          onPressed: () => openGuide(guide.helpUrl ?? store.website),
          icon: const Icon(Icons.open_in_new),
          label: Text(guide.helpUrl == null ? '打开开发者平台' : '查看官方指引'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('返回填写'),
        ),
      ],
    );
  }
}
