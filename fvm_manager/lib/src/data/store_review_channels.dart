part of 'store_review_service.dart';

// Request contracts cross-checked against the platform guide and
// https://github.com/junbin-lai/app-publish-hub/tree/main/app_store/stores.
abstract class _StoreChannel {
  _StoreChannel(this.http, this.credentials, this.packageName);

  final Dio http;
  final List<String> credentials;
  final String packageName;
  String? token;

  String get seconds =>
      (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();

  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target);
  Future<int?> versionGuard(int versionCode);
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

  String hmac(Map<String, dynamic> fields) {
    final keys = fields.keys.toList()..sort();
    final text = keys.map((key) => '$key=${fields[key]}').join('&');
    return Hmac(
      sha256,
      utf8.encode(credentials[1]),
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
    if (kind == StoreVersionKind.online) {
      final code = _int(
        data['onShelfVersionCode'] ?? (state == 0 ? data['versionCode'] : null),
      );
      final name = _versionName(
        data['onShelfVersionNumber'] ??
            (state == 0 ? data['versionNumber'] : null),
      );
      return StoreVersionStatus(
        code != null || name != null ? '已上架' : '平台未返回线上版本',
        code: code,
        name: name,
      );
    }
    if (state == 0 || state == 2) {
      return StoreVersionStatus('暂无待审版本');
    }
    return StoreVersionStatus(
      switch (state) {
        1 || 8 || 13 => '审核未通过',
        3 => '审核通过，待上架',
        4 || 5 || 12 => '审核中',
        6 => '申请下架',
        7 => '草稿',
        _ => '审核状态待确认',
      },
      code: _int(data['versionCode']),
      name: _versionName(data['versionNumber']),
    );
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final data = await _info();
    final online = _int(data['onShelfVersionCode']);
    final current = _int(data['versionCode']);
    final state = _int(data['releaseState']);
    if (state == 4 || state == 5 || state == 12 || state == 3) {
      throw const StoreReviewException('华为已有审核中或待上架的版本');
    }
    // A bound draft can already report the APK version. The live version
    // must still be older, and a different newer draft remains protected.
    if (state == 7 && current == versionCode && online != null) return online;
    if (online == null) return state == 0 ? current : null;
    return current != null && current > online ? current : online;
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
    return (notes, beforeSubmit) async {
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

class _Honor extends _StoreChannel {
  _Honor(super.http, super.credentials, super.packageName);

  static const _host =
      'https://appmarket-openapi-drcn.cloud.honor.com/openapi/v1/publish';
  String? _id;
  Map<String, dynamic> get _headers => {'Authorization': 'Bearer $token'};

  Future<Map<String, dynamic>> _api(
    String method,
    String path,
    Map<String, dynamic> query, [
    Object? data,
  ]) async {
    token ??= _required(
      (await form('https://iam.developer.hihonor.com/auth/token', {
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
      final code = _int(release['versionCode']);
      final name = _versionName(release['versionName']);
      return StoreVersionStatus(
        code != null || name != null ? '已上架' : '平台未返回线上版本',
        code: code,
        name: name,
      );
    }
    final data = await _current();
    return StoreVersionStatus(
      switch (_int(data['auditResult'])) {
        0 => '审核中',
        1 => '审核通过',
        2 => '审核未通过',
        4 => '草稿',
        _ => '审核状态待确认',
      },
      code: _int(data['versionCode']),
      name: _versionName(data['versionName']),
    );
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final data = await _current();
    final audit = _int(data['auditResult']);
    final current = _int(data['versionCode']);
    if (audit == 0) {
      throw const StoreReviewException('荣耀已有审核中的版本');
    }
    if (audit == 4) {
      final online = _int(
        _map((await _detail())['releaseInfo'])['versionCode'],
      );
      if (online == null) return null;
      return current != null && current > online && current != versionCode
          ? current
          : online;
    }
    return current;
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final query = {'appId': await _appId()};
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
        {'objectId': objectId},
      ],
    });

    return (notes, beforeSubmit) async {
      final draft = await _current();
      if (_int(draft['auditResult']) != 4 ||
          _int(draft['versionCode']) != apk.versionCode) {
        throw const StoreReviewException(
          '荣耀暂未确认当前草稿的 APK 版本，请等待软件包解析或到官网核对后重试',
        );
      }
      final detail = await _detail();
      final languages = detail['languageInfo'];
      if (languages is! List ||
          languages.isEmpty ||
          languages
              .map(_map)
              .any((language) => language['languageId'] == null)) {
        throw const StoreReviewException('荣耀未返回现有语言资料，请到官网补全');
      }
      await _api('POST', 'update-language-info', query, {
        'languageInfoList': [
          for (final language in languages.map(_map))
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
    if (code == 800002) {
      final hint = payload['message'] == '包名不能为空'
          ? '平台未识别包名 $packageName，请核对项目或渠道 APK 的包名'
          : '请求参数未通过校验';
      throw StoreReviewException('OPPO $hint（$path，业务码 $code）');
    }
    return _map(check(result, code)['data']);
  }

  Future<String> _fetchAccessToken() async {
    final result = await request(
      'GET',
      '$_host/developer/v1/token',
      query: {'client_id': credentials[0], 'client_secret': credentials[1]},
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

  Future<Map<String, dynamic>> _info() =>
      _api('GET', 'app/info', {'pkg_name': packageName});

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    final data = await _info();
    final code = _int(data['version_code']);
    final statusCode = _int(data['audit_status']);
    final name = _versionName(data['version_name']);
    final label = _versionName(data['audit_status_name']);
    final live = statusCode == 111;
    if (kind == StoreVersionKind.online) {
      return live
          ? StoreVersionStatus('已上架', name: name, code: code)
          : StoreVersionStatus('平台未返回线上版本，请到官网核对');
    }
    if (live && (target == null || target == code)) {
      return StoreVersionStatus('暂无待审版本');
    }
    if (target != null && target != code && (live || code == null)) {
      final task = await _api('POST', 'app/task-state', {
        'pkg_name': packageName,
        'version_code': target.toString(),
      });
      final taskLabel = switch (_int(task['task_state'])) {
        1 => '传包待处理',
        2 => '传包处理成功',
        3 => '传包处理失败',
        _ => '传包状态待确认',
      };
      return StoreVersionStatus('$taskLabel，审核状态请到官网查看', code: target);
    }
    return StoreVersionStatus(
      label ??
          switch (statusCode) {
            444 => '审核未通过',
            0 => '草稿',
            _ => '审核状态待确认',
          },
      code: code,
      name: name,
    );
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final data = await _info();
    final audit = _int(data['audit_status']);
    if (audit != 111 && audit != 444 && audit != 0) {
      throw const StoreReviewException('OPPO 当前版本状态需要到官网确认');
    }
    return _int(data['version_code']);
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final config = await _api('GET', 'upload/get-upload-url');
    final result = await upload(_required(config['upload_url'], '上传地址'), file, {
      'type': 'apk',
      'sign': _required(config['sign'], '上传签名'),
    });
    final uploadData = _map(check(result, result['errno'])['data']);
    final apkUrl = _required(uploadData['url'], 'APK 地址');
    final md5 = await checksum(file);
    if (uploadData['md5'] != null && uploadData['md5'] != md5) {
      throw const StoreReviewException('OPPO 返回的 APK MD5 与本地文件不一致');
    }
    return (notes, beforeSubmit) async {
      final data = await _info();
      final fields = <String, dynamic>{};
      for (final key in [
        'app_name',
        'second_category_id',
        'third_category_id',
        'summary',
        'detail_desc',
        'privacy_source_url',
        'icon_url',
        'pic_url',
      ]) {
        fields[key] = _required(data[key], key);
      }
      for (final key in [
        'test_desc',
        'business_username',
        'business_email',
        'business_mobile',
        'business_qq',
        'business_wx',
        'business_address',
        'copyright_url',
      ]) {
        if (data[key] case final String value) fields[key] = value;
      }
      await beforeSubmit();
      final submitted = await _api('POST', 'app/upd', {
        ...fields,
        'pkg_name': packageName,
        'version_code': apk.versionCode.toString(),
        'version_name': apk.versionName,
        'update_desc': notes,
        'online_type': '1',
        'apk_url': jsonEncode([
          {'url': apkUrl, 'md5': md5, 'cpu_code': 0},
        ]),
      });
      if (submitted['success'] != true &&
          (submitted['success'] == false || submitted['task_id'] == null)) {
        throw const StoreReviewException('OPPO 未返回明确的提审回执，请到官网确认');
      }
    };
  }
}

class _Vivo extends _StoreChannel {
  _Vivo(super.http, super.credentials, super.packageName);

  static const _host = 'https://developer-api.vivo.com.cn/router/rest';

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
      receiveTimeout: method == 'app.sync.update.app'
          ? const Duration(minutes: 2)
          : null,
    );

    return _checkedData(method, result);
  }

  Map<String, dynamic> _checkedData(
    String method,
    Map<String, dynamic> result,
  ) {
    final code = _int(result['code']);
    if (code == 10018) {
      throw StoreReviewException(
        'vivo 禁止访问（$method，业务码 10018）。'
        '请在开放平台「账号管理 → API 管理」确认已开通 API 传包服务，'
        '并核对当前项目使用的是正式环境的 Access Key 和 Access Secret。',
      );
    }
    return _map(check(result, code)['data']);
  }

  Future<Map<String, dynamic>> _info() => _api('app.query.details');

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    final data = await _info();
    final code = _int(data['versionCode']);
    final name = _versionName(data['versionName']);
    final status = _int(data['status']);
    final live = _int(data['saleStatus']) == 1 && status == 3;
    if (kind == StoreVersionKind.online) {
      return live
          ? StoreVersionStatus('已上架', code: code, name: name)
          : StoreVersionStatus('平台未返回线上版本，请到官网核对');
    }
    if (live) return StoreVersionStatus('暂无待审版本');
    return StoreVersionStatus(
      switch (status) {
        0 => '草稿',
        1 || 2 => '审核中',
        3 => '审核通过',
        4 => '审核未通过',
        _ => '审核状态待确认',
      },
      code: code,
      name: name,
    );
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final data = await _info();
    if (const {1, 2}.contains(_int(data['status']))) {
      throw const StoreReviewException('vivo 已有审核中的版本');
    }
    return _int(data['versionCode']);
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final md5 = await checksum(file);
    final response = await upload(
      _host,
      file,
      _params('app.upload.apk.app', {'fileMd5': md5}),
    );
    final data = _checkedData('app.upload.apk.app', response);
    final serial = _required(data['serialnumber'], '上传流水号');
    return (notes, beforeSubmit) async {
      await beforeSubmit();
      await _api('app.sync.update.app', {
        'versionCode': apk.versionCode.toString(),
        'apk': serial,
        'fileMd5': md5,
        'onlineType': '1',
        'updateDesc': notes,
      });
    };
  }
}

class _Xiaomi extends _StoreChannel {
  _Xiaomi(super.http, super.credentials, super.packageName);

  static const _host = 'https://api.developer.xiaomi.com/devupload/dev';

  String _sign(String payload, String? fileHash) {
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
            if (fileHash != null) {'name': 'apk', 'hash': fileHash},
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

  Future<Map<String, dynamic>> _lookup() async {
    final payload = jsonEncode({
      'packageName': packageName,
      'userName': credentials[0],
    });
    final result = await request(
      'POST',
      '$_host/query',
      data: FormData.fromMap({
        'RequestData': payload,
        'SIG': _sign(payload, null),
      }),
    );
    return check(result, result['result']);
  }

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    final data = _map((await _lookup())['packageInfo']);
    final online = _int(data['onlineVersionCode']);
    final latest = _int(data['versionCode']);
    final name = _versionName(data['versionName']);
    if (kind == StoreVersionKind.online) {
      return StoreVersionStatus(
        online == null ? '平台未返回明确的线上版本' : '已上架',
        code: online,
        name: online != null && online == latest ? name : null,
      );
    }
    final newer = online != null && latest != null && latest > online;
    return StoreVersionStatus(
      '审核状态请到官网查看',
      code: newer ? latest : null,
      name: newer ? name : null,
    );
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final result = await _lookup();
    final allowed = result['updateVersion'];
    if (allowed != true && _int(allowed) != 1) {
      throw const StoreReviewException('小米当前未开放该应用的版本更新');
    }
    final data = _map(result['packageInfo']);
    final online = _int(data['onlineVersionCode']);
    final latest = _int(data['versionCode']);
    if (online != null && latest != null && latest > online) {
      throw const StoreReviewException('小米已有更新版本，审核状态请到官网核对');
    }
    return latest ?? online;
  }

  @override
  Future<_SendForReview> stage(File file, ReviewArtifact apk) async {
    final info = _map((await _lookup())['packageInfo']);
    final privacy = credentials[3].isNotEmpty
        ? credentials[3]
        : info['privacyUrl']?.toString() ?? '';
    final privacyUri = Uri.tryParse(privacy);
    if (privacyUri == null ||
        privacyUri.scheme != 'https' ||
        privacyUri.host.isEmpty) {
      throw const StoreReviewException('请在小米平台配置中填写有效的 HTTPS 隐私政策地址');
    }
    final testAccount = credentials[4];
    if (testAccount.isNotEmpty) {
      try {
        if (jsonDecode(testAccount) is! Map<String, dynamic>) {
          throw const FormatException();
        }
      } on FormatException {
        throw const StoreReviewException('小米测试账号需填写结构化 JSON');
      }
    }
    final md5 = await checksum(file);
    return (notes, beforeSubmit) async {
      final appInfo = <String, dynamic>{
        'appName': _required(info['appName'], '应用名称'),
        'packageName': packageName,
        'versionName': apk.versionName,
        'updateDesc': notes,
        'privacyUrl': privacy,
        if (testAccount.isNotEmpty) 'testAccount': testAccount,
        for (final key in ['category', 'desc', 'keyWords'])
          if (info[key] != null) key: info[key],
      };
      final payload = jsonEncode({
        'userName': credentials[0],
        'synchroType': 1,
        'appInfo': jsonEncode(appInfo),
      });
      final signed = _sign(payload, md5);
      await beforeSubmit();
      final result = await upload('$_host/push', file, {
        'RequestData': payload,
        'SIG': signed,
      }, field: 'apk');
      check(result, result['result']);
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

  Future<int?> _onlineCode() async {
    final detail = await _api('query_app_detail');
    return _int(detail['VersionCode'] ?? detail['version_code']);
  }

  @override
  Future<StoreVersionStatus> query(StoreVersionKind kind, int? target) async {
    if (kind == StoreVersionKind.online) {
      final detail = await _api('query_app_detail');
      final code = _int(detail['VersionCode'] ?? detail['version_code']);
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
    return StoreVersionStatus(switch (_int(audit['audit_status'])) {
      1 => '审核中',
      2 => '审核未通过',
      3 => '审核通过',
      8 => '已撤回',
      _ => '审核状态待确认',
    });
  }

  @override
  Future<int?> versionGuard(int versionCode) async {
    final online = await _onlineCode();
    final review = await _api('query_app_update_status');
    if (_int(review['audit_status']) == 1) {
      throw const StoreReviewException('应用宝已有审核中的版本');
    }
    return online;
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

String? _versionName(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;
