part of 'store_review_service.dart';

// Request contracts cross-checked against the platform guide and
// https://github.com/junbin-lai/app-publish-hub/tree/main/app_store/stores.
class _GatewayTimeout extends StoreReviewException {
  const _GatewayTimeout() : super('平台网关超时（HTTP 504）');
}

class _OppoUploadUnconfirmed extends StoreReviewException {
  const _OppoUploadUnconfirmed()
    : super('OPPO 上传 APK 时网关超时（HTTP 504），接收结果待确认。未发起提审，可手动重试上传');
}

class _SubmissionRejected extends StoreReviewException {
  const _SubmissionRejected(super.message);
}

abstract class _StoreChannel {
  _StoreChannel(this.http, this.credentials, this.packageName);

  final Dio http;
  final List<String> credentials;
  final String packageName;
  String? token;
  Map<String, String> uploadReference = const {};

  _SendForReview? resume(ReviewArtifact apk) => null;

  String get seconds =>
      (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();

  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target);
  Future<List<ReviewArtifact>> remotePackages() async => const [];
  Future<_SendForReview> stage(File file, ReviewArtifact apk);

  Future<Map<String, dynamic>> request(
    String method,
    String url, {
    Map<String, dynamic>? query,
    Object? data,
    String? contentType,
    Map<String, dynamic>? headers,
    bool expectJson = true,
    Duration? receiveTimeout,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const StoreReviewException('平台返回的上传地址无效');
    }
    try {
      final response = await http.request<Object?>(
        url,
        queryParameters: query,
        data: data,
        options: Options(
          method: method,
          headers: headers,
          contentType: contentType,
          followRedirects: false,
          receiveTimeout: receiveTimeout,
          responseType: expectJson ? ResponseType.json : ResponseType.plain,
        ),
      );
      if (!expectJson) return const {};
      final result = response.data is String
          ? jsonDecode(response.data as String)
          : response.data;
      if (result is Map<String, dynamic>) return result;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 504) throw const _GatewayTimeout();
      throw StoreReviewException(
        status == null ? '无法连接平台或请求超时，请核对网络及官网状态' : '平台请求失败（HTTP $status）',
      );
    } on FormatException {
      throw const StoreReviewException('平台返回了无法解析的响应');
    }
    throw const StoreReviewException('平台返回的数据格式异常');
  }

  Map<String, dynamic> check(Map<String, dynamic> data, Object? code) {
    if (_int(code) == 0) return data;
    // Avoid exposing signed requests or credentials in diagnostics.
    throw StoreReviewException('平台拒绝请求（业务码 ${_int(code) ?? '未知'}）');
  }

  String? _safeMessage(Object? message) {
    if (message is! String ||
        message.trim().isEmpty ||
        !RegExp(
          r'^[\u4e00-\u9fffA-Za-z_0-9 .，。！、：（）():-]{1,260}$',
        ).hasMatch(message) ||
        RegExp(
          r'[A-Za-z0-9]{18,}|[0-9]{7,}|token|secret|sign|https?:',
          caseSensitive: false,
        ).hasMatch(message) ||
        [...credentials, token].any(
          (value) =>
              value != null && value.isNotEmpty && message.contains(value),
        )) {
      return null;
    }
    return message.trim();
  }

  Future<Map<String, dynamic>> form(
    String url,
    Map<String, dynamic> fields, {
    Duration? receiveTimeout,
  }) => request(
    'POST',
    url,
    data: fields,
    contentType: Headers.formUrlEncodedContentType,
    receiveTimeout: receiveTimeout,
  );

  Future<Map<String, dynamic>> upload(
    String url,
    File file,
    Map<String, dynamic> fields, {
    String field = 'file',
    Map<String, dynamic>? headers,
  }) async {
    return request(
      'POST',
      url,
      headers: headers,
      receiveTimeout: const Duration(minutes: 20),
      data: FormData.fromMap({
        ...fields,
        field: await MultipartFile.fromFile(file.path),
      }),
    );
  }

  String hmac(Map<String, dynamic> fields, {String? secret}) {
    final keys = fields.keys.toList()..sort();
    final text = keys.map((key) => '$key=${fields[key]}').join('&');
    return Hmac(
      sha256,
      utf8.encode(secret ?? credentials[1]),
    ).convert(utf8.encode(text)).toString();
  }

  Future<String> checksum(File file) async =>
      (await md5.bind(file.openRead()).first).toString();
}

class _Huawei extends _StoreChannel {
  _Huawei(super.http, super.credentials, super.packageName);

  static const _host = 'https://connect-api.cloud.huawei.com';
  String? _id;

  Future<Map<String, dynamic>> _api(
    String method,
    String path,
    Map<String, dynamic> query, [
    Object? data,
  ]) async {
    token ??= await _fetchAccessToken();
    final result = await request(
      method,
      '$_host/api/publish/v2/$path',
      query: query,
      data: data,
      headers: {'Authorization': 'Bearer $token', 'client_id': credentials[0]},
    );
    final code = _int(_reply(result)['code']);
    final message = _reply(result)['msg']?.toString().toLowerCase() ?? '';
    if (path == 'app-submit' &&
        const {204144660, 204144727}.contains(code) &&
        RegExp(r'parsing|compile|par[s]?e|解析|编译').hasMatch(message)) {
      throw const _HuaweiPackageProcessing();
    }
    return check(result, code);
  }

  Future<String> _fetchAccessToken() async {
    final Map<String, dynamic> response;
    try {
      response = await request(
        'POST',
        '$_host/api/oauth2/v1/token',
        contentType: Headers.jsonContentType,
        data: {
          'grant_type': 'client_credentials',
          'client_id': credentials[0],
          'client_secret': credentials[1],
        },
      );
    } on StoreReviewException catch (error) {
      throw StoreReviewException('华为 Connect API 获取令牌失败。${error.message}');
    }

    final code = _int(_reply(response)['code']);
    final accessToken = response['access_token'];
    if ((code == null || code == 0) &&
        accessToken is String &&
        accessToken.isNotEmpty &&
        !RegExp(r'\s').hasMatch(accessToken)) {
      return accessToken;
    }
    if (code == 203890688) {
      throw const StoreReviewException(
        '华为 Connect API 拒绝了 Client ID 或密钥（203890688）。请核对当前项目的凭证是否来自同一个 Connect API 客户端。',
      );
    }
    final reason = code == null || code == 0 ? '未返回有效令牌' : '错误码 $code';
    throw StoreReviewException(
      '华为 Connect API 获取令牌失败（$reason）。请检查 API 客户端是否有效，以及应用所属站点是否为中国站。',
    );
  }

  Map<String, dynamic> _reply(Map<String, dynamic> data) {
    final reply = data['ret'];
    if (reply is String) {
      try {
        return _map(jsonDecode(reply));
      } on FormatException {
        return const {};
      }
    }
    return _map(reply);
  }

  Future<String> _appId() async {
    if (_id case final id?) return id;
    final result = await _api('GET', 'appid-list', {
      'packageName': packageName,
      'packageTypes': '1',
    });
    final apps = result['appids'];
    // The request has one APK package name. Huawei's pair key is an app title.
    final ids = <String>{
      if (apps is List)
        for (final app in apps.map(_map))
          if (app['value'] case final String value when value.trim().isNotEmpty)
            value.trim()
          else if (app['value'] case final int value)
            value.toString(),
    };
    if (ids.length == 1) return _id = ids.single;
    if (ids.isNotEmpty) {
      throw StoreReviewException(
        '华为为 $packageName 返回了多个 APK 应用，请到 AppGallery Connect 核对应用。',
      );
    }
    throw StoreReviewException(
      '华为未找到 APK 包名 $packageName。请在 AppGallery Connect 核对应用绑定的包名及当前 API 客户端的应用权限。',
    );
  }

  Future<Map<String, dynamic>> _info() async => _map(
    (await _api('GET', 'app-info', {
      'appId': await _appId(),
      'lang': 'zh-CN',
    }))['appInfo'],
  );

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    final data = await _info();
    final state = _int(data['releaseState']);
    final offline = state == 2 || state == 10;
    final publishedCode = _positiveVersionCode(data['onShelfVersionCode']);
    final currentCode = _positiveVersionCode(data['versionCode']);
    final online = offline
        ? null
        : publishedCode ?? (state == 0 ? currentCode : null);
    if (kind == StoreVersionKind.online) {
      if (offline) return const StoreVersionStatus('已下架');
      final name =
          _versionName(data['onShelfVersionNumber']) ??
          (state == 0 && (publishedCode == null || publishedCode == currentCode)
              ? _versionName(data['versionNumber'])
              : null);
      return StoreVersionStatus(
        online != null || name != null ? '已上架' : '平台未返回线上版本',
        code: online,
        name: name,
      );
    }
    if (state == 0 || offline) {
      return StoreVersionStatus.review(
        StoreReviewState.none,
        onlineCode: online,
      );
    }
    return StoreVersionStatus.review(
      switch (state) {
        1 || 8 || 9 || 13 => StoreReviewState.rejected,
        3 => StoreReviewState.pendingRelease,
        4 || 5 || 12 => StoreReviewState.reviewing,
        6 => StoreReviewState.removal,
        7 => StoreReviewState.draft,
        11 => StoreReviewState.withdrawn,
        _ => StoreReviewState.unknown,
      },
      onlineCode: online,
      code: currentCode,
      name: _versionName(data['versionNumber']),
      detail: state == 9 ? '下架审核未通过' : null,
    );
  }

  @override
  Future<List<ReviewArtifact>> remotePackages() async {
    final draft = await query(StoreVersionKind.review, null);
    if (draft.reviewState != StoreReviewState.draft ||
        draft.code == null ||
        draft.name == null) {
      return [];
    }
    final packages = <ReviewArtifact>[];
    var start = 1;
    while (true) {
      final data = await _api('GET', 'package-list', {
        'appId': await _appId(),
        'fromRecCount': start,
        'maxReqCount': 100,
      });
      final list = data['pkgList'];
      if (list is! List || list.isEmpty) break;
      for (final item in list.map(_map)) {
        final file = _versionName(item['fileName']);
        final id = _versionName(item['pkgVersion']);
        if (_int(item['versionCode']) != draft.code ||
            file == null ||
            !file.toLowerCase().endsWith('.apk') ||
            id == null) {
          continue;
        }
        packages.add(
          ReviewArtifact._(
            path: '',
            name: file,
            packageName: packageName,
            versionName: draft.name!,
            versionCode: draft.code!,
            fingerprint: '',
            remotePackageId: id,
          ),
        );
      }
      start += list.length;
      if (start > (_int(data['totalCount']) ?? 0)) break;
    }
    // app-submit submits the current draft, never an arbitrary historical file.
    return packages.length == 1 ? packages : [];
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final query = {'appId': await _appId(), 'releaseType': 1};
    final config = await _api('GET', 'upload-url', {...query, 'suffix': 'apk'});
    final uploadResult =
        await upload(_required(config['uploadUrl'], '上传地址'), file, {
          'authCode': _required(config['authCode'], '上传凭证'),
          'fileCount': '1',
          'name': apk.name,
          'parseType': '0',
        });
    final result = _map(uploadResult['result']);
    final payload = _map(result['UploadFileRsp']);
    if (_int(payload['ifSuccess']) != 1) check(result, result['resultCode']);
    final files = payload['fileInfoList'];
    final first = files is List && files.isNotEmpty
        ? _map(files.first)
        : const {};
    final dest = _required(
      first['fileDestUlr'] ?? first['fileDestUrl'],
      '文件地址',
    );
    await _api('PUT', 'app-file-info', query, {
      'fileType': 5,
      'files': [
        {'fileName': apk.name, 'fileDestUrl': dest},
      ],
    });
    return resume(apk);
  }

  @override
  _SendForReview resume(ReviewArtifact apk) {
    return (notes, beforeSubmit) async {
      final query = {'appId': await _appId(), 'releaseType': 1};
      if (apk.remotePackageId != null &&
          !(await remotePackages()).any(
            (entry) =>
                entry.remotePackageId == apk.remotePackageId &&
                entry.versionCode == apk.versionCode &&
                entry.versionName == apk.versionName,
          )) {
        throw const StoreReviewException('华为草稿已变化，请重新选择已上传的 APK');
      }
      final draft = await _info();
      if (_int(draft['releaseState']) != 7 ||
          _int(draft['versionCode']) != apk.versionCode) {
        throw const StoreReviewException(
          '华为暂未确认当前草稿的 APK 版本，请等待软件包解析或到官网核对后重试',
        );
      }

      await _api(
        'PUT',
        'app-info',
        {...query, 'lang': 'zh-CN'},
        {'newFeatures': notes},
      );
      await beforeSubmit();
      for (var attempt = 0; attempt < 4; attempt++) {
        try {
          await _api('POST', 'app-submit', query);
          return;
        } on _HuaweiPackageProcessing {
          if (attempt == 3) {
            throw const StoreReviewException('华为仍在解析 APK，请到官网查看草稿并完成提审');
          }
          await Future<void>.delayed(const Duration(seconds: 10));
        }
      }
    };
  }
}

class _HuaweiPackageProcessing implements Exception {
  const _HuaweiPackageProcessing();
}

class HonorDraftUnconfirmed extends StoreReviewException {
  const HonorDraftUnconfirmed(
    this.status,
    super.message, {
    this.conflict = false,
  });

  final StoreVersionStatus status;
  final bool conflict;
}

class _Honor extends _StoreChannel {
  _Honor(super.http, super.credentials, super.packageName);

  static const _host =
      'https://appmarket-openapi-drcn.cloud.honor.com/openapi/v1/publish';
  String? _id;
  String? _fingerprintBeforeUpload;
  Map<String, dynamic> get _headers => {'Authorization': 'Bearer $token'};

  Future<Map<String, dynamic>> _api(
    String method,
    String path,
    Map<String, dynamic> query, [
    Object? data,
  ]) async {
    token ??= _required(
      (await form('https://iam.developer.honor.com/auth/token', {
        'grant_type': 'client_credentials',
        'client_id': credentials[0],
        'client_secret': credentials[1],
      }))['access_token'],
      '访问令牌',
    );
    final result = await request(
      method,
      '$_host/$path',
      query: query,
      data: data,
      headers: _headers,
    );
    return check(result, result['code']);
  }

  Future<String> _appId() async {
    if (_id case final id?) return id;
    final apps = (await _api('GET', 'get-app-id', {
      'pkgName': packageName,
    }))['data'];
    if (apps is List) {
      for (final app in apps.map(_map)) {
        if (app['packageName'] == packageName) {
          return _id = _required(app['appId'], 'App ID');
        }
      }
    }
    throw const StoreReviewException('荣耀未找到该包名对应的应用');
  }

  Future<Map<String, dynamic>> _current() async {
    final data = (await _api('GET', 'get-app-current-release', {
      'appId': await _appId(),
    }))['data'];
    return _map(data is List ? data.firstOrNull : data);
  }

  Future<Map<String, dynamic>> _detail() async => _map(
    (await _api('GET', 'get-app-detail', {'appId': await _appId()}))['data'],
  );

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    if (kind == StoreVersionKind.online) {
      final detail = await _detail();
      final release = _map(detail['releaseInfo']);
      final code = _positiveVersionCode(release['versionCode']);
      final name = _versionName(release['versionName']);
      return StoreVersionStatus(
        code != null || name != null ? '已上架' : '平台未返回线上版本',
        code: code,
        name: name,
      );
    }
    final data = await _current();
    final audit = _int(data['auditResult']);
    if (audit == 3) return StoreVersionStatus.review(StoreReviewState.none);
    return StoreVersionStatus.review(
      _auditState(audit),
      code: _positiveVersionCode(data['versionCode']),
      name: _versionName(data['versionName']),
      detail: audit == 2 ? _safeMessage(data['auditMessage']) : null,
    );
  }

  StoreReviewState _auditState(int? audit) => switch (audit) {
    0 => StoreReviewState.reviewing,
    1 => StoreReviewState.approved,
    2 => StoreReviewState.rejected,
    4 => StoreReviewState.draft,
    _ => StoreReviewState.unknown,
  };

  List<Map<String, dynamic>> _languages(Map<String, dynamic> detail) {
    final info = detail['languageInfo'];
    final languages = info is List
        ? info.map(_map).toList()
        : <Map<String, dynamic>>[];
    if (languages.isEmpty ||
        languages.any((language) {
          final id = language['languageId'];
          return id is! String || id.trim().isEmpty;
        })) {
      throw const StoreReviewException('荣耀未返回现有语言资料，请到官网补全');
    }
    return languages;
  }

  // Every language must identify the same APK. A missing digest cannot
  // establish which file is bound, even if a local upload record exists.
  ({String? name, String fingerprint})? _boundApk(Map<String, dynamic> detail) {
    final files = detail['fileInfo'];
    if (files is! List) return null;
    final apks = files.map(_map).where((file) => _int(file['fileType']) == 100);
    final hashes = <String?>{
      for (final file in apks)
        if (file['fileSha256'] case final String hash)
          hash.trim().toLowerCase()
        else
          null,
    };
    if (hashes.length != 1 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hashes.single ?? '')) {
      return null;
    }
    return (
      name: _versionName(apks.first['fileName']),
      fingerprint: hashes.single!,
    );
  }

  @override
  Future<List<ReviewArtifact>> remotePackages() async {
    final draft = await query(StoreVersionKind.review, null);
    if (draft.reviewState != StoreReviewState.draft ||
        draft.code == null ||
        draft.name == null) {
      return [];
    }
    final bound = _boundApk(await _detail());
    if (bound == null) return [];
    return [
      ReviewArtifact._(
        path: '',
        name: bound.name ?? '荣耀草稿 APK',
        packageName: packageName,
        versionName: draft.name!,
        versionCode: draft.code!,
        fingerprint: bound.fingerprint,
      ),
    ];
  }

  Future<Map<String, dynamic>> _confirmDraft(ReviewArtifact apk) async {
    // Version and file information can become visible in either order.
    // Only repeat the two reads, never the upload, binding or submission.
    const delays = [0, 1, 2, 4, 8];
    for (final seconds in delays) {
      if (seconds > 0) await Future<void>.delayed(Duration(seconds: seconds));
      final status = await query(StoreVersionKind.review, null);
      if (status.reviewing) throw StoreReviewInProgress(status);
      final code = status.code;
      if (status.reviewState == StoreReviewState.approved &&
          code == apk.versionCode) {
        throw HonorDraftUnconfirmed(status, '荣耀版本 $code 已审核通过，无需重复提审。');
      }
      final targetDraft =
          code == apk.versionCode &&
          (status.reviewState == StoreReviewState.draft ||
              status.reviewState == StoreReviewState.rejected);
      final olderApproval =
          status.reviewState == StoreReviewState.approved &&
          code != null &&
          code < apk.versionCode;
      if (targetDraft || olderApproval) {
        final detail = await _detail();
        final bound = _boundApk(detail);
        final online = _positiveVersionCode(
          _map(detail['releaseInfo'])['versionCode'],
        );
        if (bound?.fingerprint == apk.fingerprint &&
            (targetDraft || online == code)) {
          return detail;
        }
        if (seconds != delays.last) continue;
        if (olderApproval) {
          throw HonorDraftUnconfirmed(
            status,
            '荣耀仍返回已审核通过的版本 $code，暂未确认 APK ${apk.versionCode}。请稍后重试提交审核。',
          );
        }
        if (bound == null) {
          throw HonorDraftUnconfirmed(
            status,
            '荣耀未返回唯一有效的 APK SHA-256，请稍后重试提交审核或核对官网草稿。',
          );
        }
        if (bound.fingerprint == _fingerprintBeforeUpload) {
          throw HonorDraftUnconfirmed(
            status,
            '荣耀仍返回上传前的 APK 校验值，暂未确认版本 $code。请稍后重试提交审核或核对官网草稿。',
          );
        }
        throw HonorDraftUnconfirmed(
          status,
          '荣耀返回的 APK 与所选文件 SHA-256 不一致，请核对官网版本 $code 的安装包。',
          conflict: true,
        );
      }
      if (seconds == delays.last) {
        throw HonorDraftUnconfirmed(
          status,
          '荣耀返回${status.label}，versionCode ${code ?? '未提供'}，'
          '未能确认已绑定 APK ${apk.versionCode}，请核对官网草稿后重试。',
        );
      }
    }
    throw StateError('荣耀草稿校验未执行');
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final query = {'appId': await _appId()};
    final detail = await _detail();
    _fingerprintBeforeUpload = _boundApk(detail)?.fingerprint;
    final online = _int(_map(detail['releaseInfo'])['versionCode']);
    if (online != null && apk.versionCode <= online) {
      throw StoreReviewException('APK 版本号必须大于线上版本号 $online');
    }
    final languageIds = _languages(
      detail,
    ).map((language) => language['languageId'] as String).toSet();
    final config = (await _api('POST', 'get-file-upload-url', query, [
      {
        'fileName': apk.name,
        'fileType': 100,
        'fileSize': await file.length(),
        'fileSha256': apk.fingerprint,
      },
    ]))['data'];
    final slot = _map(config is List ? config.firstOrNull : config);
    final url = _required(slot['uploadUrl'], '上传地址');
    if (Uri.parse(url).host != Uri.parse(_host).host) {
      throw const StoreReviewException('荣耀上传地址与 API 域名不一致，请到官网提交');
    }
    final objectId = _int(slot['objectId']);
    if (objectId == null || objectId <= 0) {
      throw const StoreReviewException('荣耀未返回有效的文件 ID');
    }
    final uploaded = await upload(url, file, {}, headers: _headers);
    check(uploaded, uploaded['code']);
    await _api('POST', 'update-file-info', query, {
      'bindingFileList': [
        for (final id in languageIds) {'objectId': objectId, 'languageId': id},
      ],
    });

    return resume(apk);
  }

  @override
  _SendForReview resume(ReviewArtifact apk) {
    return (notes, beforeSubmit) async {
      final query = {'appId': await _appId()};
      final languages = _languages(await _confirmDraft(apk));
      await _api('POST', 'update-language-info', query, {
        'languageInfoList': [
          for (final language in languages)
            {
              for (final key in [
                'languageId',
                'appName',
                'intro',
                'briefIntro',
              ])
                key: language[key] ?? '',
              'newFeature': notes,
            },
        ],
        'setAll': 0,
      });
      await beforeSubmit();
      await _api('POST', 'submit-audit', query, {'releaseType': 1});
    };
  }
}

class _Oppo extends _StoreChannel {
  _Oppo(super.http, super.credentials, super.packageName);

  static const _host = 'https://oop-openapi-cn.heytapmobi.com';
  String? proofPath;

  // Only retry preflight GETs. A timed-out upload may already be stored.
  Future<Map<String, dynamic>> _preflight(
    String step,
    Future<Map<String, dynamic>> Function() action,
  ) async {
    try {
      return await action();
    } on _GatewayTimeout {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        return await action();
      } on _GatewayTimeout {
        throw StoreReviewException('OPPO $step网关超时（HTTP 504），重试一次后仍未响应，请稍后再试');
      }
    }
  }

  Future<Map<String, dynamic>> _api(
    String method,
    String path, [
    Map<String, dynamic> fields = const {},
  ]) async {
    token ??= await _fetchAccessToken();
    final params = {...fields, 'access_token': token, 'timestamp': seconds};
    params['api_sign'] = hmac(params);
    final result = method == 'GET'
        ? await request(method, '$_host/resource/v1/$path', query: params)
        : await form(
            '$_host/resource/v1/$path',
            params,
            receiveTimeout: path == 'app/upd'
                ? const Duration(minutes: 2)
                : null,
          );
    final payload = _map(result['data']);
    final code = _int(result['errno']);
    if (path == 'app/upd' && (code == 800002 || code == 911001)) {
      final message =
          payload['message'] ??
          payload['msg'] ??
          payload['err_msg'] ??
          result['message'] ??
          result['msg'] ??
          result['errmsg'];
      final logId = _int(payload['logid'] ?? result['logid']);
      final reference = logId == null ? '' : '，请求编号 $logId';
      final reason =
          _safeMessage(message) ??
          (code == 911001 ? '发布请求被拒绝，请核对官网资质信息及软件版权证明' : '请求参数未通过校验');
      final proof = code == 911001 && reason.contains('版权')
          ? _proofSummary(params)
          : '';
      throw _SubmissionRejected(
        'OPPO $reason（app/upd，业务码 $code$reference）$proof',
      );
    }
    if (code == 800002) {
      final hint = payload['message'] == '包名不能为空'
          ? '平台未识别包名 $packageName，请核对项目或渠道 APK 的包名'
          : '请求参数未通过校验';
      throw StoreReviewException('OPPO $hint（$path，业务码 $code）');
    }
    return _map(check(result, code)['data']);
  }

  String _proofSummary(Map<String, dynamic> fields) {
    final path =
        Uri.tryParse(
          fields['copyright_url']?.toString() ?? '',
        )?.path.toLowerCase() ??
        '';
    final format = path.endsWith('.png')
        ? 'PNG'
        : path.endsWith('.jpg') || path.endsWith('.jpeg')
        ? 'JPG'
        : '已提供';
    return '\n版权证明 $format · 未传电子证书';
  }

  Future<String> _fetchAccessToken() async {
    final result = await _preflight(
      '获取令牌',
      () => request(
        'GET',
        '$_host/developer/v1/token',
        query: {'client_id': credentials[0], 'client_secret': credentials[1]},
      ),
    );
    final payload = _map(result['data']);
    final code = _int(result['errno']);
    final accessToken = payload['access_token'];
    if (code == 0 && accessToken is String && accessToken.trim().isNotEmpty) {
      return accessToken;
    }

    final reason = switch (payload['message']) {
      'Client Id应该包含19个字符。' => '软件商店 API 的 Client ID 应为 19 个字符',
      'Client ID不能为空' => '缺少 Client ID',
      '未找到对应的Client ID' => '未找到该 Client ID',
      'Client Secret长度不正确' => 'Client Secret 长度不正确',
      'Client secret不能为空' => '缺少 Client Secret',
      _ => code == 0 ? '平台未返回有效令牌' : '平台拒绝了令牌请求',
    };
    final errorCode = code == null || code == 0 ? '' : '（业务码 $code）';
    final logId = _int(payload['logid']);
    final reference = logId == null ? '' : ' 请求编号 $logId。';
    throw StoreReviewException(
      'OPPO 获取访问令牌失败$errorCode。$reason。'
      '请在开放平台「我的 API」确认凭证已开通软件商店 API 传包服务。$reference',
    );
  }

  Future<Map<String, dynamic>> _info([int? version]) => _preflight(
    '查询应用信息',
    () => _api('GET', 'app/info', {
      'pkg_name': packageName,
      if (version != null) 'version_code': version.toString(),
    }),
  );

  Future<StoreVersionStatus> onlineVersion(int? lastLive, int? hint) async {
    final latest = await _info();
    StoreVersionStatus? live(Map<String, dynamic> data, [int? expected]) {
      final code = _positiveVersionCode(data['version_code']);
      if (_int(data['audit_status']) != 111 ||
          code == null ||
          (expected != null && expected != code)) {
        return null;
      }
      return StoreVersionStatus(
        '已上架',
        name: _versionName(data['version_name']),
        code: code,
      );
    }

    final current = live(latest);
    if (current != null) return current;
    for (final candidate in {lastLive, hint}) {
      if (candidate == null || candidate == _int(latest['version_code'])) {
        continue;
      }
      try {
        final result = live(await _info(candidate), candidate);
        if (result != null) return result;
      } on StoreReviewException {
        // A remembered build may have been removed.
      }
    }
    return const StoreVersionStatus('未查到已上架版本');
  }

  Future<StoreVersionStatus> _task(int target) async {
    final task = await _api('POST', 'app/task-state', {
      'pkg_name': packageName,
      'version_code': target.toString(),
    });
    if ((task['version_code'] != null &&
            _int(task['version_code']) != target) ||
        (task['pkg_name'] != null && task['pkg_name'] != packageName)) {
      throw const StoreReviewException('OPPO 任务与所选 APK 不匹配');
    }
    final state = _int(task['task_state']);
    final message = _safeMessage(task['err_msg']);
    return StoreVersionStatus.review(
      switch (state) {
        2 => StoreReviewState.processed,
        3 => StoreReviewState.processingFailed,
        _ => StoreReviewState.processing,
      },
      code: target,
      detail: switch (state) {
        1 => 'OPPO 已受理，请稍后刷新审核版本',
        2 => '传包处理成功，请刷新审核版本查看审核结果',
        3 => 'OPPO 发布处理失败 · ${message ?? "请到官网核对任务详情"}',
        _ => 'OPPO 任务结果待确认，请稍后刷新审核版本',
      },
    );
  }

  Future<StoreVersionStatus> waitForTask(int target) async {
    for (final delay in [0, 1, 2]) {
      if (delay > 0) await Future<void>.delayed(Duration(seconds: delay));
      try {
        final task = await _task(target);
        if (task.reviewState != StoreReviewState.processing) return task;
      } on StoreReviewException {
        // A successful app/upd must never be replayed on a task lookup failure.
      }
    }
    return StoreVersionStatus.review(
      StoreReviewState.processing,
      code: target,
      detail: 'OPPO 已受理，任务结果待确认，请稍后刷新审核版本',
    );
  }

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    if (kind == StoreVersionKind.online) return onlineVersion(null, target);
    final latest = await _info();
    var data = latest;
    if (target != null && target != _int(latest['version_code'])) {
      try {
        data = await _info(target);
      } on StoreReviewException {
        return _task(target);
      }
      if (_int(data['version_code']) != target) return _task(target);
    }
    final code = _positiveVersionCode(data['version_code']);
    // Keep leading zeroes: "00" is qualification review, "0" is unpublished.
    final status = data['audit_status']?.toString().trim();
    if (status == '111') {
      return StoreVersionStatus.review(StoreReviewState.none, onlineCode: code);
    }
    final label = _versionName(data['audit_status_name']);
    final state = switch (status) {
      '00' || '1' || '4' => StoreReviewState.reviewing,
      '3' || '5' || '-11' || '444' => StoreReviewState.rejected,
      '2' || '6' || '11' => StoreReviewState.approved,
      '7' => StoreReviewState.pendingRelease,
      '0' => StoreReviewState.draft,
      '222' => StoreReviewState.offline,
      '22' => StoreReviewState.frozen,
      '-22' => StoreReviewState.filed,
      _ => switch (label) {
        '审核中' || '升级审核中' || '预审中' || '审核进行中' => StoreReviewState.reviewing,
        '审核失败' ||
        '审核未通过' ||
        '审核不通过' ||
        '已驳回' ||
        '审核驳回' => StoreReviewState.rejected,
        '审核通过' || '已通过' => StoreReviewState.approved,
        '待上架' || '审核通过，待上架' => StoreReviewState.pendingRelease,
        '已撤回' || '已撤销' => StoreReviewState.withdrawn,
        '草稿' => StoreReviewState.draft,
        _ => StoreReviewState.unknown,
      },
    };
    final detail =
        label ??
        const {
          '00': '资质审核中',
          '3': '测试不通过',
          '4': '运营审核中',
          '5': '运营打回',
          '6': '运营通过',
          '7': '定时发布',
          '11': '资质审核通过',
          '-11': '资质审核不通过',
        }[status];
    return StoreVersionStatus.review(
      state,
      code: code,
      name: _versionName(data['version_name']),
      detail: detail == state.label ? null : detail,
    );
  }

  Future<String> _copyrightUrl(Map<String, dynamic> data) async {
    final path = proofPath ?? credentials.elementAtOrNull(2)?.trim() ?? '';
    if (path.isEmpty) {
      final url = _versionName(data['copyright_url']);
      final uri = url == null ? null : Uri.tryParse(url);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          url == data['electronic_cert_url'] ||
          uri.path.toLowerCase().endsWith('.pdf')) {
        throw const StoreReviewException(
          'OPPO 未返回独立的 copyright_url，请在 OPPO 凭证中选择软件版权证明图片（JPG 或 PNG），无需重新上传 APK',
        );
      }
      return url!;
    }

    try {
      final file = File(path);
      if (!await _isStoreImage(file)) {
        throw const StoreReviewException(
          '软件版权证明必须是 JPG 或 PNG 图片，请在 OPPO 凭证中重新选择',
        );
      }
      final digest = await checksum(file);
      final result = await _uploadResource(file, 'photo', proof: true);
      if (result['md5'] != null &&
          result['md5'].toString().toLowerCase() != digest) {
        throw const StoreReviewException('OPPO 版权证明图片 MD5 校验失败');
      }
      return _required(result['url'], 'OPPO 版权证明图片地址');
    } on FileSystemException {
      throw const StoreReviewException('无法读取版权证明图片，请检查 OPPO 凭证中的文件路径');
    }
  }

  Future<Map<String, dynamic>> _uploadResource(
    File file,
    String type, {
    bool proof = false,
  }) async {
    final config = await _preflight(
      '获取上传地址',
      () => _api('GET', 'upload/get-upload-url'),
    );
    try {
      final result = await upload(
        _required(config['upload_url'], '上传地址'),
        file,
        {'type': type, 'sign': _required(config['sign'], '上传签名')},
      );
      return _map(check(result, result['errno'])['data']);
    } on _GatewayTimeout {
      if (type == 'apk') throw const _OppoUploadUnconfirmed();
      if (proof) {
        throw const StoreReviewException('OPPO 上传版权证明时网关超时（HTTP 504），未发起提审');
      }
      throw const StoreReviewException('OPPO 上传商店截图时网关超时（HTTP 504），请稍后重试提审');
    }
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final uploadData = await _uploadResource(file, 'apk');
    final apkUrl = _required(uploadData['url'], 'APK 地址');
    final md5 = await checksum(file);
    if (uploadData['md5'] != null && uploadData['md5'] != md5) {
      throw const StoreReviewException('OPPO 返回的 APK MD5 与本地文件不一致');
    }
    uploadReference = {'url': apkUrl, 'md5': md5};
    return resume(apk);
  }

  @override
  _SendForReview resume(ReviewArtifact apk) {
    final apkUrl = _required(uploadReference['url'], '上传记录');
    final md5 = _required(uploadReference['md5'], '上传记录');
    return (notes, beforeSubmit) async {
      if (notes.trim().runes.length < 5) {
        throw const StoreReviewException('OPPO 要求更新描述至少 5 个字符');
      }
      final data = await _info();
      final fields = <String, dynamic>{};
      final missing = <String>[];
      for (final key in const [
        'app_name',
        'second_category_id',
        'third_category_id',
        'summary',
        'detail_desc',
        'privacy_source_url',
        'icon_url',
        'pic_url',
        'test_desc',
        'business_username',
        'business_email',
        'business_mobile',
        'age_level',
        'adaptive_equipment',
      ]) {
        final value = data[key]?.toString().trim() ?? '';
        if (value.isEmpty) {
          missing.add(key);
        } else {
          fields[key] = value;
        }
      }
      if (missing.isNotEmpty) {
        throw StoreReviewException('请在 OPPO 官网补齐必填资料：${missing.join('、')}');
      }
      if (!const {4, 5, 6}.contains(_int(fields['adaptive_equipment']))) {
        throw const StoreReviewException('请在 OPPO 官网核对平板适配设置');
      }
      if (const {1, 2}.contains(_int(data['adaptive_type']))) {
        fields['adaptive_type'] = data['adaptive_type'].toString();
      }
      for (final key in const [
        'icp_url',
        'special_url',
        'special_file_url',
        'landscape_pic_url',
      ]) {
        final value = _versionName(data[key]);
        if (value != null) fields[key] = value;
      }
      fields['copyright_url'] = await _copyrightUrl(data);
      for (final key in ['pic_url', 'landscape_pic_url']) {
        if (fields[key] case final String urls) {
          fields[key] = await _prepareScreenshots(urls, key);
        }
      }
      await beforeSubmit();
      final submitted = await _api('POST', 'app/upd', {
        ...fields,
        'pkg_name': packageName,
        'version_code': apk.versionCode.toString(),
        'update_desc': notes,
        'online_type': '1',
        'apk_url': jsonEncode([
          {'url': apkUrl, 'md5': md5, 'cpu_code': 0},
        ]),
      });
      if (submitted['success'] != true) {
        throw const StoreReviewException('OPPO 未返回明确的提审回执，请到官网确认');
      }
    };
  }
}

// One detail response supplies both tiles. Never infer an audit result from
// the fact that a newer package exists.
abstract class _SharedVersionChannel extends _StoreChannel {
  _SharedVersionChannel(super.http, super.credentials, super.packageName);

  Future<Map<String, dynamic>> loadDetails();
  StoreVersionStatus readVersion(
    StoreVersionKind kind,
    Map<String, dynamic> data,
  );

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async =>
      readVersion(kind, await loadDetails());

  void checkPackage(Map<String, dynamic> data, String platform) {
    final actual = _versionName(data['packageName']);
    if (actual != null && actual != packageName) {
      throw StoreReviewException('$platform 返回的包名与所选应用不一致，请核对项目及凭证');
    }
  }
}

class VivoDetailsProcessing extends StoreReviewException {
  const VivoDetailsProcessing()
    : super('vivo 应用处理中，请稍后刷新（app.query.details，业务码 11010）');
}

// https://dev.vivo.com.cn/documentCenter/doc/327 (signing), 332, 343, 344, 346.
class _Vivo extends _SharedVersionChannel {
  _Vivo(super.http, super.credentials, super.packageName) {
    configure(credentials);
  }

  static const _host = 'https://developer-api.vivo.com.cn/router/rest';
  static const _update = 'app.sync.update.app';
  late String _device;
  late String _proof;
  late String _testAccount;
  int? _currentDevice;
  bool _game = false;

  void configure(List<String> fields) {
    _device = fields[2];
    _proof = fields[3];
    _testAccount = fields[4];
  }

  bool get hasOnlineCredentials =>
      credentials[5].isNotEmpty || credentials[6].isNotEmpty;

  // See document 240, 安卓厂商自更新通用技术文档 1.4. The online-version
  // gateway has a separate account and signs a JSON-serialized bizParam.
  Future<StoreVersionStatus> onlineVersion() async {
    final account = credentials[5];
    final secret = credentials[6];
    if (account.isEmpty || secret.isEmpty) {
      throw const StoreReviewException('请在 vivo 凭证中同时填写在架查询账号和密钥');
    }
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final biz = {'packageName': packageName};
    final sign = hmac({
      'account': account,
      'timestamp': timestamp,
      'bizParam': jsonEncode(biz),
    }, secret: secret);
    final response = await request(
      'POST',
      'https://developer-api.vivo.com.cn/gateway/developer/app/publish/v1/get-online-version',
      contentType: Headers.jsonContentType,
      data: {
        'account': account,
        'timestamp': timestamp,
        'bizParam': biz,
        'sign': sign,
      },
    );
    final code = _int(response['code']);
    if (code == 11002) return const StoreVersionStatus('已下架');
    if (code != 0) {
      final hint = switch (code) {
        10001 || 11005 => '请核对「账号信息」中的在架查询账号和密钥',
        10004 || 10018 => '请在 vivo 开放平台确认已开通「商店更新」',
        10005 => '请核对本机时间',
        10006 => '查询过于频繁，请稍后刷新',
        11001 => '未查到该包名，请核对应用与账号',
        11003 || 11004 => '该设备或系统没有匹配的在架版本',
        _ => '暂时无法查询在架版本',
      };
      throw StoreReviewException(
        'vivo $hint（get-online-version，业务码 ${code ?? "未知"}）',
      );
    }
    final data = _map(
      response['data'],
    ).map((key, value) => MapEntry(key.trim(), value));
    checkPackage(data, 'vivo');
    final version = _positiveVersionCode(data['versionCode']);
    final name = _versionName(data['versionName']);
    if (version == null && name == null) {
      return const StoreVersionStatus('未返回在架版本');
    }
    return StoreVersionStatus('已上架', code: version, name: name);
  }

  Map<String, dynamic> _params(String method, Map<String, dynamic> fields) {
    final params = {
      'access_key': credentials[0],
      'timestamp': DateTime.now().millisecondsSinceEpoch.toString(),
      'method': method,
      'v': '1.0',
      'sign_method': 'hmac',
      'format': 'json',
      'target_app_key': 'developer',
      'packageName': packageName,
      ...fields,
    };
    return {...params, 'sign': hmac(params)};
  }

  Future<Map<String, dynamic>> _api(
    String method, [
    Map<String, dynamic> fields = const {},
  ]) async {
    final result = await form(
      _host,
      _params(method, fields),
      receiveTimeout: method == _update ? const Duration(minutes: 2) : null,
    );

    return _checkedData(method, result);
  }

  Map<String, dynamic> _checkedData(
    String method,
    Map<String, dynamic> result,
  ) {
    final code = _int(result['code']);
    final subCode = result['subCode'] == null ? 0 : _int(result['subCode']);
    if (code == null || code == 0 && subCode == null) {
      throw StoreReviewException('vivo 返回码格式异常（$method），请到官网核对');
    }
    final failure = code == 0 ? subCode! : code;
    if (method == 'app.query.details' && failure == 11010) {
      throw const VivoDetailsProcessing();
    }
    if (failure != 0) {
      final hint = switch (failure) {
        10001 => '签名校验失败，请核对 Access Key 和 Access Secret',
        10004 ||
        10018 => '禁止访问，请在「管理中心 → 账号管理 → API 管理」确认已开通 API 传包服务，并核对正式环境凭证',
        10005 => '时间戳失效，请核对电脑时间',
        10006 => '请求频率过高，请稍后重试',
        10011 => '今日接口调用次数已达上限',
        11001 || 12002 => '未找到应用，请核对项目包名及账号',
        12010 => '应用正在审核中，平台暂不允许更新',
        12022 => '应用待上架，平台暂不允许更新',
        15001 => '上传的 APK 包名与应用不符',
        15003 || 15010 => 'APK 版本号低于上次上传的版本',
        15009 => 'APK 的 MD5 与上传文件不符',
        15012 => 'APK 版本号与提审参数不符',
        20002 => 'APK 上传流水号无效，请重新上传 APK',
        20016 => '平台要求新版说明为 5 至 200 个字符，请调整更新描述',
        22005 => '请在 vivo 凭证中选择版权证明图片或电子证书',
        _ => _safeMessage(result['msg']) ?? '请求未通过，请核对平台配置',
      };
      final message = 'vivo $hint（$method，业务码 $failure）';
      if (method == _update) throw _SubmissionRejected(message);
      throw StoreReviewException(message);
    }
    final data = _map(result['data']);
    if (method != _update && data.isEmpty) {
      throw StoreReviewException('vivo 未返回有效数据（$method），请到官网核对');
    }
    checkPackage(data, 'vivo');
    return data;
  }

  @override
  Future<Map<String, dynamic>> loadDetails() async {
    final data = await _api('app.query.details');
    _currentDevice = _int(data['compatibleDevice']);
    _game = _int(data['appType']) == 2;
    return data;
  }

  @override
  StoreVersionStatus readVersion(
    StoreVersionKind kind,
    Map<String, dynamic> data,
  ) {
    final code = _positiveVersionCode(data['versionCode']);
    final name = _versionName(data['versionName']);
    final status = _int(data['status']);
    final sale = _int(data['saleStatus']);
    final live = sale == 1 && status == 3;
    if (kind == StoreVersionKind.online) {
      if (live && code != null) {
        return StoreVersionStatus('已上架', code: code, name: name);
      }
      if (sale == 2) return const StoreVersionStatus('已下架');
      return const StoreVersionStatus('未返回在架版本', detail: '可在 vivo 凭证中配置在架查询账号');
    }
    if (live) {
      return StoreVersionStatus.review(StoreReviewState.none, onlineCode: code);
    }
    return StoreVersionStatus.review(
      switch (status) {
        1 => StoreReviewState.draft,
        2 => StoreReviewState.reviewing,
        3 when sale == 0 => StoreReviewState.pendingRelease,
        3 when sale == 2 => StoreReviewState.offline,
        3 => StoreReviewState.approved,
        4 => StoreReviewState.rejected,
        5 => StoreReviewState.withdrawn,
        _ => StoreReviewState.unknown,
      },
      code: code,
      name: name,
      detail: status == 4 ? _safeMessage(data['unPassReason']) : null,
    );
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    if (_game) {
      throw const StoreReviewException('vivo 返回的是游戏，请使用官网的游戏更新流程');
    }
    final md5 = await checksum(file);
    const method = 'app.upload.apk.app';
    final response = await upload(
      _host,
      file,
      _params(method, {'fileMd5': md5}),
    );
    final data = _checkedData(method, response);
    if (data['fileMd5'] != null &&
        data['fileMd5'].toString().toLowerCase() != md5) {
      throw const StoreReviewException('vivo 返回的 APK MD5 与本地文件不符');
    }
    if (data['versionCode'] != null &&
        _int(data['versionCode']) != apk.versionCode) {
      throw const StoreReviewException('vivo 返回的 APK 版本号与本地文件不符');
    }
    final serial = _required(data['serialnumber'], '上传流水号');
    uploadReference = {'serial': serial, 'md5': md5};
    return resume(apk);
  }

  // Detail responses contain preview URLs. File-upload updates only accept
  // serial numbers returned by the appropriate attachment endpoint.
  Future<Map<String, String>> _copyright() async {
    if (_proof.isEmpty) return const {};
    final file = File(_proof);
    final pdf = _proof.toLowerCase().endsWith('.pdf');
    final method = pdf ? 'app.upload.ecopyright' : 'app.upload.copyright';
    try {
      final limit = pdf ? 5 : 2;
      if (await file.length() >= limit * 1024 * 1024) {
        throw StoreReviewException('vivo 版权材料需小于 $limit MB');
      }
      if (pdf) {
        final header = await file
            .openRead(0, 5)
            .expand((bytes) => bytes)
            .toList();
        if (String.fromCharCodes(header) != '%PDF-') {
          throw const StoreReviewException('请在 vivo 凭证中选择有效的电子版权证书 PDF');
        }
      } else if (!await _isStoreImage(file)) {
        throw const StoreReviewException('vivo 版权材料支持 JPG、PNG 图片或电子版权证书 PDF');
      }
      final result = await upload(_host, file, _params(method, const {}));
      final data = _checkedData(method, result);
      final serial = _required(data['serialnumber'], 'vivo 版权材料流水号');
      return {if (pdf) 'ecopyright': serial else 'copyrightList': serial};
    } on FileSystemException {
      throw const StoreReviewException('无法读取版权材料，请检查 vivo 凭证中的文件路径');
    }
  }

  @override
  _SendForReview resume(ReviewArtifact apk) {
    final serial = _required(uploadReference['serial'], '上传记录');
    final md5 = _required(uploadReference['md5'], '上传记录');
    return (notes, beforeSubmit) async {
      final invalid = storeTestAccountError(ReviewStore.vivo, _testAccount);
      if (invalid != null) throw StoreReviewException('vivo $invalid');
      if (_device.isEmpty && _currentDevice == null) await loadDetails();
      if (_game) {
        throw const StoreReviewException('vivo 返回的是游戏，请使用官网的游戏更新流程');
      }
      final device = _device.isEmpty ? _currentDevice : _int(_device);
      if (!const {1, 2, 3}.contains(device)) {
        throw const StoreReviewException(
          'vivo 未返回兼容设备，请在 vivo 凭证中选择后再次提交，无需重传 APK',
        );
      }
      final proof = await _copyright();
      await beforeSubmit();
      await _api(_update, {
        'versionCode': apk.versionCode.toString(),
        'apk': serial,
        'fileMd5': md5,
        'onlineType': '1',
        'compatibleDevice': device.toString(),
        'updateDesc': notes,
        if (_testAccount.isNotEmpty) 'testAccount': _testAccount,
        ...proof,
      });
    };
  }
}

// https://dev.mi.com/xiaomihyperos/documentation/detail?pId=1134 and pId=2007.
class _Xiaomi extends _SharedVersionChannel {
  _Xiaomi(
    super.http,
    super.credentials,
    super.packageName,
    this._waitForLookup,
  ) {
    configure(credentials);
  }

  static const _host = 'https://api.developer.xiaomi.com/devupload/dev';
  final Future<void> Function(String) _waitForLookup;
  late String _privacy;
  late String _testAccount;
  late String _icon;

  void configure(List<String> fields) {
    _privacy = fields[3];
    _testAccount = fields[4];
    _icon = fields[5];
  }

  String _sign(String payload, [Map<String, String> hashes = const {}]) {
    try {
      final pem = _publicKeyPem(credentials[2]);
      final key = rsa.RSAKeyParser().parse(pem);
      final blockSize = (key.modulus!.bitLength + 7) ~/ 8 - 11;
      if (blockSize <= 0) throw const FormatException();
      // RSAKeyParser returns an RSA public key for either supported PEM header.
      final cipher = rsa.Encrypter(rsa.RSA(publicKey: key as dynamic));
      final input = utf8.encode(
        jsonEncode({
          'sig': [
            {
              'name': 'RequestData',
              'hash': md5.convert(utf8.encode(payload)).toString(),
            },
            for (final hash in hashes.entries)
              {'name': hash.key, 'hash': hash.value},
          ],
          'password': credentials[1],
        }),
      );
      final encrypted = StringBuffer();
      for (var start = 0; start < input.length; start += blockSize) {
        final end = (start + blockSize).clamp(0, input.length);
        final block = cipher.encryptBytes(input.sublist(start, end));
        encrypted.write(block.base16);
      }
      return encrypted.toString();
    } on Object {
      throw const StoreReviewException('无法读取小米 RSA 公钥，请粘贴开放平台下发的 PEM 公钥或证书');
    }
  }

  void _checkResult(String endpoint, Map<String, dynamic> result) {
    final code = _int(result['result']);
    if (code == 0) return;
    if (code == null) {
      throw StoreReviewException('小米未返回明确结果（$endpoint），请到官网核对');
    }
    final message = _safeMessage(result['message']);
    final hint = switch (code) {
      -7 => '包名已被其他开发者占用，请到官网认领',
      -2 => 'APK 包名与所选应用不一致',
      -32 => '请先在小米官网创建应用包名',
      -92 => 'APK 不符合要求，请核对是否重复提交了相同版本的安装包',
      -20014 => '访问密码无效，请填写自动发布接口生成的最新私钥',
      -20002 => '签名异常，请核对公钥和访问密码',
      -20029 => '请求参数 RequestData 格式异常',
      -20030 => '签名参数 SIG 格式异常',
      -20034 => '请在小米凭证中按新版结构填写测试账号 JSON',
      _ when RegExp(r'图标|icon', caseSensitive: false).hasMatch(message ?? '') =>
        '${message!}，请在小米凭证中选择应用图标',
      _ => message ?? '请求未通过，请核对小米开发者平台配置',
    };
    final error = '小米 $hint（$endpoint，业务码 $code）';
    if (endpoint == 'dev/push') throw _SubmissionRejected(error);
    throw StoreReviewException(error);
  }

  @override
  Future<Map<String, dynamic>> loadDetails() async {
    final payload = jsonEncode({
      'packageName': packageName,
      'userName': credentials[0],
    });
    final signed = _sign(payload);
    await _waitForLookup(credentials[0].toLowerCase());
    final result = await request(
      'POST',
      '$_host/query',
      data: FormData.fromMap({'RequestData': payload, 'SIG': signed}),
    );
    _checkResult('dev/query', result);
    checkPackage(_map(result['packageInfo']), '小米');
    return result;
  }

  @override
  StoreVersionStatus readVersion(
    StoreVersionKind kind,
    Map<String, dynamic> result,
  ) {
    final data = _map(result['packageInfo']);
    final online = _int(data['onlineVersionCode']);
    final live = online != null && online > 0 ? online : null;
    final latest = _int(data['versionCode']);
    final name = _versionName(data['versionName']);
    if (kind == StoreVersionKind.online) {
      return StoreVersionStatus(
        data.isEmpty
            ? '未找到应用'
            : online == 0
            ? '未上架'
            : live == null
            ? '平台未返回明确的线上版本'
            : '已上架',
        code: live,
        name: live != null && live == latest ? name : null,
      );
    }
    // updateVersion is permission to push, never an audit status.
    final newer =
        latest != null && latest > 0 && (live == null || latest > live);
    return StoreVersionStatus.review(
      StoreReviewState.unknown,
      detail: data.isEmpty ? '未找到应用，请核对账号与包名' : '审核结果请到官网查看',
      onlineCode: live,
      code: newer ? latest : null,
      name: newer ? name : null,
    );
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final invalid = storeTestAccountError(ReviewStore.xiaomi, _testAccount);
    if (invalid != null) throw StoreReviewException('小米 $invalid');
    final result = await loadDetails();
    final info = _map(result['packageInfo']);
    if (info.isEmpty) {
      throw const StoreReviewException('小米未找到该应用，请先到官网创建或认领包名');
    }
    if (result['updateVersion'] == false) {
      throw const StoreReviewException(
        '小米当前不允许更新版本（updateVersion=false），请到官网核对应用状态',
      );
    }
    final privacy = _privacy.isNotEmpty
        ? _privacy
        : info['privacyUrl']?.toString() ?? '';
    if (!_validPrivacyUrl(privacy)) {
      throw const StoreReviewException('请在小米凭证中填写有效的 HTTP 或 HTTPS 隐私政策地址');
    }
    final hashes = {'apk': await checksum(file)};
    MultipartFile? icon;
    if (_icon.isNotEmpty) {
      try {
        final source = File(_icon);
        if (!await _isStoreImage(source)) {
          throw const StoreReviewException('请在小米凭证中选择 JPG 或 PNG 应用图标');
        }
        // Use the same snapshot for the signature and the multipart body.
        final extension = source.path.split('.').last.toLowerCase();
        final snapshot = await source.copy(
          '${file.parent.path}/icon.$extension',
        );
        hashes['icon'] = await checksum(snapshot);
        icon = await MultipartFile.fromFile(snapshot.path);
      } on FileSystemException {
        throw const StoreReviewException('无法读取应用图标，请检查小米凭证中的文件路径');
      }
    }
    return (notes, beforeSubmit) async {
      final appInfo = <String, dynamic>{
        'appName': _required(info['appName'], '应用名称'),
        'packageName': packageName,
        'versionName': apk.versionName,
        'updateDesc': notes,
        'privacyUrl': privacy,
        if (_testAccount.isNotEmpty) 'testAccount': _testAccount,
      };
      // Match the official Java and Python update examples. appInfo and
      // testAccount are JSON strings, not additional multipart fields.
      final payload = jsonEncode({
        'userName': credentials[0],
        'synchroType': 1,
        'appInfo': jsonEncode(appInfo),
      });
      final signed = _sign(payload, hashes);
      await beforeSubmit();
      final pushed = await upload('$_host/push', file, {
        'RequestData': payload,
        'SIG': signed,
        'icon': ?icon,
      }, field: 'apk');
      _checkResult('dev/push', pushed);
    };
  }
}

// Extract SubjectPublicKeyInfo from a PEM X.509 certificate. The RSA parser
// handles the resulting standard public key and the standalone PEM formats.
String _publicKeyPem(String pem) {
  if (pem.startsWith('-----BEGIN PUBLIC KEY-----') ||
      pem.startsWith('-----BEGIN RSA PUBLIC KEY-----')) {
    return pem;
  }
  final certificate = RegExp(
    r'^-----BEGIN CERTIFICATE-----\s+([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----$',
  ).firstMatch(pem);
  if (certificate == null) throw const FormatException();
  final bytes = base64Decode(certificate[1]!.replaceAll(RegExp(r'\s'), ''));
  final envelope = _derElement(bytes, 0);
  final subject = _derElement(bytes, envelope.start);
  if (bytes[0] != 0x30 ||
      bytes[envelope.start] != 0x30 ||
      subject.end > envelope.end ||
      subject.start >= subject.end) {
    throw const FormatException();
  }
  var cursor = subject.start;
  if (bytes[cursor] == 0xa0) cursor = _derElement(bytes, cursor).end;
  for (var i = 0; i < 5; i++) {
    cursor = _derElement(bytes, cursor).end;
  }
  final publicKey = _derElement(bytes, cursor);
  if (bytes[cursor] != 0x30 || publicKey.end > subject.end) {
    throw const FormatException();
  }
  final body = base64Encode(bytes.sublist(cursor, publicKey.end));
  return '-----BEGIN PUBLIC KEY-----\n$body\n-----END PUBLIC KEY-----';
}

({int start, int end}) _derElement(Uint8List bytes, int offset) {
  var cursor = offset + 1;
  var length = bytes[cursor++];
  if (length >= 128) {
    final count = length & 127;
    if (count < 1 || count > 4) throw const FormatException();
    length = 0;
    for (var i = 0; i < count; i++) {
      length = (length << 8) | bytes[cursor++];
    }
  }
  final end = cursor + length;
  if (end > bytes.length) throw const FormatException();
  return (start: cursor, end: end);
}

class _Tencent extends _StoreChannel {
  _Tencent(super.http, super.credentials, super.packageName);

  static const _host = 'https://p.open.qq.com/open_file/developer_api';

  Future<Map<String, dynamic>> _api(
    String command, [
    Map<String, dynamic> fields = const {},
  ]) async {
    final params = {
      'pkg_name': packageName,
      'app_id': credentials[2],
      'user_id': credentials[0],
      'timestamp': seconds,
      ...fields,
    };
    final result = await form(
      '$_host/$command',
      {...params, 'sign': hmac(params)},
      receiveTimeout: command == 'update_app'
          ? const Duration(seconds: 90)
          : null,
    );

    return check(result, result['ret']);
  }

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    if (kind == StoreVersionKind.online) {
      final detail = await _api('query_app_detail');
      final code = _positiveVersionCode(
        detail['VersionCode'] ?? detail['version_code'],
      );
      final name = _versionName(
        detail['VersionName'] ?? detail['version_name'],
      );
      return StoreVersionStatus(
        code != null || name != null ? '已上架' : '平台未返回线上版本',
        code: code,
        name: name,
      );
    }
    final audit = await _api('query_app_update_status');
    return StoreVersionStatus.review(
      switch (_int(audit['audit_status'])) {
        1 => StoreReviewState.reviewing,
        2 => StoreReviewState.rejected,
        3 => StoreReviewState.approved,
        8 => StoreReviewState.withdrawn,
        _ => StoreReviewState.unknown,
      },
      code: _positiveVersionCode(audit['VersionCode'] ?? audit['version_code']),
      name: _versionName(audit['VersionName'] ?? audit['version_name']),
    );
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final input = InputFileStream(file.path);
    late final String slot;
    try {
      final abis = ZipDecoder()
          .decodeStream(input)
          .files
          .map(
            (entry) =>
                RegExp(r'^lib/([^/]+)/[^/]').firstMatch(entry.name)?.group(1),
          )
          .nonNulls
          .toSet();
      const only64 = {'arm64-v8a', 'x86_64', 'mips64', 'mips64r2', 'riscv64'};
      slot = abis.isNotEmpty && abis.every(only64.contains) ? 'apk64' : 'apk32';
    } finally {
      await input.close();
    }
    final config = await _api('get_file_upload_info', {
      'file_type': 'apk',
      'file_name': apk.name,
    });
    final serial = _required(config['serial_number'], '上传流水号');
    final md5 = await checksum(file);
    await request(
      'PUT',
      _required(config['pre_sign_url'], 'COS 上传地址'),
      data: file.openRead(),
      contentType: 'application/octet-stream',
      headers: {Headers.contentLengthHeader: await file.length()},
      expectJson: false,
      receiveTimeout: const Duration(minutes: 20),
    );
    uploadReference = {'serial': serial, 'md5': md5, 'slot': slot};
    return resume(apk);
  }

  @override
  _SendForReview resume(ReviewArtifact apk) {
    final serial = _required(uploadReference['serial'], '上传记录');
    final md5 = _required(uploadReference['md5'], '上传记录');
    final slot = _required(uploadReference['slot'], '上传记录');
    return (notes, beforeSubmit) async {
      await beforeSubmit();
      await _api('update_app', {
        '${slot}_flag': '1',
        '${slot}_file_serial_number': serial,
        '${slot}_file_md5': md5,
        'feature': notes,
        'deploy_type': '1',
      });
    };
  }
}

int? _positiveVersionCode(Object? value) {
  final code = _int(value);
  return code != null && code > 0 ? code : null;
}

String? _versionName(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;
