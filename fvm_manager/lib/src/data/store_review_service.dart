import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as rsa;

part 'store_review_channels.dart';

enum ReviewStore {
  huawei(
    '华为 AppGallery',
    'https://developer.huawei.com/consumer/cn/console/',
    ['Client ID', 'Client Secret'],
    {1},
  ),
  honor(
    '荣耀应用市场',
    'https://developer.honor.com/',
    ['Client ID', 'Client Secret'],
    {1},
  ),
  oppo(
    'OPPO 软件商店',
    'https://open.oppomobile.com/',
    ['Client ID', 'Client Secret'],
    {1},
  ),
  vivo(
    'vivo 应用商店',
    'https://dev.vivo.com.cn/',
    ['Access Key', 'Access Secret'],
    {1},
  ),
  xiaomi(
    '小米应用商店',
    'https://dev.mi.com/',
    ['账号邮箱', '访问密码', '公钥或证书 PEM', '隐私政策 URL（提审时需要）', '测试账号 JSON（可选）'],
    {1, 4},
    {3, 4},
  ),
  tencent(
    '腾讯应用宝',
    'https://app.open.qq.com/p/home',
    ['User ID', 'Access Secret', 'App ID'],
    {1},
  );

  const ReviewStore(
    this.label,
    this.website,
    this.fields,
    this.secretFields, [
    this.optionalFields = const {},
  ]);

  final String label;
  final String website;
  final List<String> fields;
  final Set<int> secretFields;
  final Set<int> optionalFields;

  bool get bindsDraftOnUpload => this == huawei || this == honor;

  bool acceptsCredentials(List<String> values) =>
      values.length == fields.length &&
      fields.asMap().keys.every(
        (index) =>
            optionalFields.contains(index) || values[index].trim().isNotEmpty,
      );
}

class StoreReviewException implements Exception {
  const StoreReviewException(this.message);
  final String message;

  @override
  String toString() => message;
}

enum StoreVersionKind {
  online('线上版本'),
  review('审核版本');

  const StoreVersionKind(this.label);
  final String label;
}

class StoreVersionStatus {
  const StoreVersionStatus(this.label, {this.code, this.name});

  final String label;
  final int? code;
  final String? name;
}

class ReviewArtifact {
  ReviewArtifact._({
    required this.path,
    required this.name,
    required this.packageName,
    required this.versionName,
    required this.versionCode,
    required this.fingerprint,
  });

  final String path;
  final String name;
  final String packageName;
  final String versionName;
  final int versionCode;
  final String fingerprint;

  static Future<ReviewArtifact> read(
    String path, {
    required Future<
      ({String packageName, String versionName, String versionCode})
    >
    Function(String path)
    inspect,
  }) async {
    final file = File(path);
    final before = await sha256.bind(file.openRead()).first;
    final info = await inspect(path);
    final after = await sha256.bind(file.openRead()).first;
    final code = int.tryParse(info.versionCode);
    if (!isPackageName(info.packageName) ||
        info.versionName.isEmpty ||
        code == null ||
        code <= 0) {
      throw const StoreReviewException(
        '无法读取 APK 包名和版本，请检查 Android SDK Build-Tools 与 APK 文件',
      );
    }
    if (before != after) {
      throw const StoreReviewException('读取期间 APK 已变更，请重新选择');
    }
    return ReviewArtifact._(
      path: path,
      name: file.uri.pathSegments.last,
      packageName: info.packageName,
      versionName: info.versionName,
      versionCode: code,
      fingerprint: after.toString(),
    );
  }

  static bool isPackageName(String text) => RegExp(
    r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$',
  ).hasMatch(text);
}

class ReviewReceipt {
  const ReviewReceipt(
    this.packageName,
    this.versionCode,
    this.fingerprint,
    this.state,
  );

  final String packageName;
  final int versionCode;
  final String fingerprint;
  final String state;

  factory ReviewReceipt.fromMap(Map<String, dynamic> map) => ReviewReceipt(
    map['packageName'] as String,
    map['versionCode'] as int,
    map['sha256'] as String,
    map['state'] as String,
  );

  Map<String, Object> toMap() => {
    'packageName': packageName,
    'versionCode': versionCode,
    'sha256': fingerprint,
    'state': state,
  };
}

class ReviewRecord {
  const ReviewRecord(this.notes, this.channels);

  final String notes;
  final Map<String, ReviewReceipt> channels;
}

typedef _SendForReview =
    Future<void> Function(String notes, Future<void> Function() beforeSubmit);

class StoreReviewUpload {
  StoreReviewUpload._(
    this.store,
    this.artifact,
    this._scope,
    this._channel,
    this._send,
  );

  final ReviewStore store;
  final ReviewArtifact artifact;
  final String _scope;
  final _StoreChannel _channel;
  final _SendForReview? _send;

  bool matchesCredentials(List<String>? credentials) {
    if (credentials == null ||
        credentials.length != _channel.credentials.length) {
      return false;
    }
    for (var index = 0; index < credentials.length; index++) {
      if (credentials[index].trim() != _channel.credentials[index]) {
        return false;
      }
    }
    return true;
  }
}

class StoreReviewService {
  StoreReviewService({Dio? http, this.recordsDirectory})
    : _http =
          http ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 30),
              receiveTimeout: const Duration(seconds: 45),
              sendTimeout: const Duration(minutes: 20),
              followRedirects: false,
            ),
          );

  final Dio _http;
  final Directory? recordsDirectory;
  bool _submitting = false;

  Directory get _records {
    if (recordsDirectory case final directory?) return directory;
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home == null) throw const StoreReviewException('无法确定用户目录');
    return Directory('$home/.fvm_manager/store_review');
  }

  File _recordFile(String releaseScope, String versionName) {
    final key = sha256.convert(
      utf8.encode(jsonEncode([releaseScope, versionName])),
    );
    return File('${_records.path}/$key.json');
  }

  Future<ReviewRecord?> recordFor(
    String releaseScope,
    String versionName,
  ) async {
    final file = _recordFile(releaseScope, versionName);
    if (!await file.exists()) return null;
    final record = _map(jsonDecode(await file.readAsString()));
    return ReviewRecord(
      record['notes'] as String,
      _map(
        record['channels'],
      ).map((key, value) => MapEntry(key, ReviewReceipt.fromMap(_map(value)))),
    );
  }

  Future<void> _save(File file, ReviewRecord record) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'notes': record.notes,
        'channels': record.channels.map(
          (key, receipt) => MapEntry(key, receipt.toMap()),
        ),
      }),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  Future<StoreVersionStatus> query(
    ReviewStore store,
    List<String> credentials,
    String packageName, {
    required StoreVersionKind kind,
    int? versionCode,
  }) async {
    if (!ReviewArtifact.isPackageName(packageName)) {
      throw const StoreReviewException('请输入有效的 Android 应用包名');
    }
    final channel = _channel(store, credentials, packageName);
    return channel.query(kind, versionCode);
  }

  Future<StoreReviewUpload> upload({
    required ReviewStore store,
    required List<String> credentials,
    required ReviewArtifact apk,
    required String releaseScope,
  }) async {
    final channel = _channel(store, credentials, apk.packageName);
    await _guardVersion(channel, apk);
    final record = await recordFor(releaseScope, apk.versionName);
    if ((record?.channels.containsKey(store.name) ?? false) ||
        await _markerFor(store, apk).exists()) {
      throw const StoreReviewException('该包名和版本已有提审请求，请查询状态或到官网确认');
    }
    final send = store == ReviewStore.xiaomi
        ? null
        : await _withSnapshot(apk, (file) => channel.stage(file, apk));
    if (send == null) await _checkFingerprint(File(apk.path), apk);
    return StoreReviewUpload._(store, apk, releaseScope, channel, send);
  }

  File _markerFor(ReviewStore store, ReviewArtifact apk) {
    final key = sha256.convert(
      utf8.encode(jsonEncode([store.name, apk.packageName, apk.versionCode])),
    );
    return File('${_records.path}/$key.submission');
  }

  Future<void> _guardVersion(_StoreChannel channel, ReviewArtifact apk) async {
    final latest = await channel.versionGuard(apk.versionCode);
    if (latest == null || latest <= 0) {
      throw const StoreReviewException('平台未返回可校验的版本号，请到官网核对');
    }
    if (apk.versionCode <= latest) {
      throw StoreReviewException('APK 版本号必须大于平台当前版本号 $latest');
    }
  }

  Future<void> _checkFingerprint(File file, ReviewArtifact apk) async {
    final hash = await sha256.bind(file.openRead()).first;
    if (hash.toString() != apk.fingerprint) {
      throw const StoreReviewException('APK 文件已变更，请重新选择');
    }
  }

  Future<T> _withSnapshot<T>(
    ReviewArtifact apk,
    Future<T> Function(File) action,
  ) async {
    final directory = await Directory.systemTemp.createTemp(
      'flutter-store-review-',
    );
    try {
      final file = await File(apk.path).copy('${directory.path}/${apk.name}');
      await _checkFingerprint(file, apk);
      return await action(file);
    } on FileSystemException {
      throw const StoreReviewException('无法读取或复制 APK，请检查本地文件');
    } finally {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Cleanup must not mask the platform result.
      }
    }
  }

  Future<void> submit({
    required StoreReviewUpload upload,
    required String notes,
    required void Function(String) onProgress,
  }) async {
    if (_submitting) throw const StoreReviewException('已有提审正在执行');
    if (notes.trim() != notes ||
        notes.runes.length < 5 ||
        notes.runes.length > 200) {
      throw const StoreReviewException('更新描述需要 5–200 字符');
    }
    final StoreReviewUpload(
      :store,
      artifact: apk,
      _scope: releaseScope,
      _channel: channel,
    ) = upload;
    _submitting = true;
    RandomAccessFile? lock;
    try {
      await _records.create(recursive: true);
      final recordFile = _recordFile(releaseScope, apk.versionName);
      lock = await File(
        '${_records.path}/submissions.lock',
      ).open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      final previous = await recordFor(releaseScope, apk.versionName);
      if (previous != null && previous.notes != notes) {
        throw const StoreReviewException('该版本已有提审记录，后续渠道必须使用相同的更新描述');
      }
      final receipts = {...?previous?.channels};
      if (receipts.containsKey(store.name)) {
        throw const StoreReviewException('该版本已有提审请求，请查询状态或到官网确认');
      }
      final marker = _markerFor(store, apk);
      if (await marker.exists()) {
        throw const StoreReviewException('该包名和版本已有提审请求，请查询状态或到官网确认');
      }
      final noteKey = sha256.convert(
        utf8.encode(jsonEncode([apk.packageName, apk.versionName])),
      );
      final sharedNotes = File('${_records.path}/$noteKey.notes');
      if (await sharedNotes.exists() &&
          await sharedNotes.readAsString() != notes) {
        throw const StoreReviewException('该应用版本已保存另一份更新描述，请沿用原更新描述');
      }
      onProgress('核对平台版本…');
      channel.token = null;
      await _guardVersion(channel, apk);
      await _checkFingerprint(File(apk.path), apk);
      final sent = ReviewRecord(notes, receipts);
      ReviewReceipt receipt(String state) => ReviewReceipt(
        apk.packageName,
        apk.versionCode,
        apk.fingerprint,
        state,
      );
      Future<void> beforeSubmit() async {
        receipts[store.name] = receipt('提交结果待确认');
        await _save(recordFile, sent);
        if (!await sharedNotes.exists()) {
          await sharedNotes.writeAsString(notes, flush: true);
        }
        await marker.writeAsString(apk.fingerprint, flush: true);
      }

      if (upload._send case final send?) {
        onProgress('提交审核…');
        await send(notes, beforeSubmit);
      } else {
        onProgress('上传 APK 并提交审核…');
        await _withSnapshot(apk, (file) async {
          final send = await channel.stage(file, apk);
          await send(notes, beforeSubmit);
        });
      }
      receipts[store.name] = receipt('已提交');
      await _save(recordFile, sent);
    } finally {
      try {
        await lock?.close();
      } finally {
        _submitting = false;
      }
    }
  }

  _StoreChannel _channel(
    ReviewStore store,
    List<String> credentials,
    String packageName,
  ) {
    if (!store.acceptsCredentials(credentials)) {
      throw const StoreReviewException('请先填写平台 API 凭证');
    }
    final values = List<String>.unmodifiable(
      credentials.map((value) => value.trim()),
    );
    return switch (store) {
      ReviewStore.huawei => _Huawei(_http, values, packageName),
      ReviewStore.honor => _Honor(_http, values, packageName),
      ReviewStore.oppo => _Oppo(_http, values, packageName),
      ReviewStore.vivo => _Vivo(_http, values, packageName),
      ReviewStore.xiaomi => _Xiaomi(_http, values, packageName),
      ReviewStore.tencent => _Tencent(_http, values, packageName),
    };
  }
}

Map<String, dynamic> _map(Object? data) =>
    data is Map<String, dynamic> ? data : const {};

int? _int(Object? value) => int.tryParse(value?.toString() ?? '');

String _required(Object? value, String label) {
  if (value is String && value.isNotEmpty) return value;
  if (value is int) return value.toString();
  throw StoreReviewException('平台未返回$label');
}
