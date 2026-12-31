import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as rsa;

import 'process_runner.dart';

part 'store_review_channels.dart';
part 'store_review_materials.dart';
part 'oppo_screenshots.dart';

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
    ['Client ID', 'Client Secret', '软件版权证明图片（可选）'],
    {1},
    {2},
  ),
  vivo(
    'vivo 应用商店',
    'https://dev.vivo.com.cn/',
    [
      'Access Key',
      'Access Secret',
      '兼容设备',
      '版权材料（可选）',
      '测试账号 JSON（可选）',
      '在架查询账号（account）',
      '在架查询密钥（secret）',
    ],
    {1, 4, 6},
    {2, 3, 4, 5, 6},
  ),
  xiaomi(
    '小米应用商店',
    'https://dev.mi.com/',
    [
      '账号邮箱',
      '访问密码',
      '公钥或证书 PEM',
      '隐私政策 URL（提审时需要）',
      '测试账号 JSON（可选）',
      '应用图标（可选）',
    ],
    {1, 4},
    {3, 4, 5},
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
  bool get sharesVersionQuery => this == vivo || this == xiaomi;

  // Submission metadata can change without invalidating an APK or its receipt.
  int get credentialCount => fields.length - optionalFields.length;

  // Optional fields are appended after the account credentials so older
  // keychain/DPAPI entries remain usable without rewriting them on read.
  bool _supportsLength(int count) =>
      count >= credentialCount && count <= fields.length;

  List<String> expandCredentials(List<String> values) {
    if (values.length == fields.length) return values;
    if (_supportsLength(values.length)) {
      return [...values, ...List.filled(fields.length - values.length, '')];
    }
    throw const StoreReviewException('凭证格式无法读取');
  }

  bool acceptsCredentials(List<String> values) =>
      _supportsLength(values.length) &&
      values.take(credentialCount).every((value) => value.trim().isNotEmpty);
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

enum StoreReviewState {
  reviewing('审核中'),
  offline('已下架'),
  frozen('已冻结'),
  filed('报备提交成功'),
  processing('发布处理中'),
  processed('发布处理成功'),
  processingFailed('发布处理失败'),
  rejected('审核未通过'),
  approved('审核通过'),
  pendingRelease('审核通过，待上架'),
  withdrawn('已撤回'),
  removal('申请下架'),
  draft('草稿'),
  none('暂无待审版本'),
  unknown('审核状态待确认');

  const StoreReviewState(this.label);
  final String label;
}

class StoreVersionStatus {
  const StoreVersionStatus(this.label, {this.code, this.name, this.detail})
    : reviewState = null,
      onlineCode = null;

  StoreVersionStatus.review(
    StoreReviewState state, {
    this.code,
    this.name,
    this.onlineCode,
    this.detail,
  }) : reviewState = state,
       label = state.label;

  final StoreReviewState? reviewState;
  final String label;
  final int? code;
  final String? name;
  final String? detail;
  // Some review responses also identify the currently published APK.
  final int? onlineCode;
  bool get reviewing => reviewState == StoreReviewState.reviewing;

  bool get isPublishTask => switch (reviewState) {
    StoreReviewState.processing ||
    StoreReviewState.processed ||
    StoreReviewState.processingFailed => true,
    _ => false,
  };
}

class StoreReviewInProgress extends StoreReviewException {
  StoreReviewInProgress(this.status) : super('当前版本审核中，请等待审核结束后再上传');
  final StoreVersionStatus status;
}

class ReviewArtifact {
  ReviewArtifact._({
    required this.path,
    required this.name,
    required this.packageName,
    required this.versionName,
    required this.versionCode,
    required this.fingerprint,
    this.remotePackageId,
  });

  final String? remotePackageId;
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

class ApkUploadEntry {
  const ApkUploadEntry(
    this.name,
    this.packageName,
    this.versionName,
    this.versionCode,
    this.fingerprint,
    this.uploadedAt, {
    this.confirmed = true,
    this.reference,
  });

  final String name;
  final String packageName;
  final String versionName;
  final int versionCode;
  final String fingerprint;
  final DateTime uploadedAt;
  final bool confirmed;
  final String? reference;
}

class StoreReviewUpload {
  bool historySaved = true;
  StoreReviewUpload._(
    this.store,
    this.artifact,
    this._scope,
    this._channel,
    this._send, {
    this.reviewAtUpload,
  });

  final StoreVersionStatus? reviewAtUpload;
  final ReviewStore store;
  final ReviewArtifact artifact;
  final String _scope;
  final _StoreChannel _channel;
  final _SendForReview? _send;

  StoreVersionStatus? oppoTask;
  void setOppoProof(String path) {
    if (_channel case final _Oppo oppo) oppo.proofPath = path.trim();
  }

  void applySubmissionSettings(List<String> values) {
    if (!matchesCredentials(values)) {
      throw const StoreReviewException('平台账号已变更，请重新选择 APK');
    }
    final settings = store
        .expandCredentials(values)
        .map((v) => v.trim())
        .toList();
    if (_channel case final _Vivo vivo) {
      vivo.configure(settings);
    } else if (_channel case final _Xiaomi mi) {
      mi.configure(settings);
    } else if (_channel is _Oppo) {
      setOppoProof(settings[2]);
    }
  }

  bool matchesCredentials(List<String>? credentials) {
    if (credentials == null || !store.acceptsCredentials(credentials)) {
      return false;
    }
    for (var index = 0; index < store.credentialCount; index++) {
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
  final _lookups =
      <(ReviewStore, String, String), Future<Map<String, dynamic>>>{};
  final _vivoLastLive = <(String, String), StoreVersionStatus>{};
  final _nextXiaomiLookup = <String, DateTime>{};

  // The in-store version guide limits /dev/query to below 1 QPS per account.
  Future<void> _waitForXiaomiLookup(String account) async {
    final now = DateTime.now();
    final next = _nextXiaomiLookup[account];
    final slot = next != null && next.isAfter(now) ? next : now;
    _nextXiaomiLookup[account] = slot.add(const Duration(milliseconds: 1100));
    if (slot.isAfter(now)) await Future<void>.delayed(slot.difference(now));
  }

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

  Future<StoreVersionStatus> refreshOppoTask(
    List<String> credentials,
    String packageName,
    int versionCode,
  ) async {
    final channel =
        _channel(ReviewStore.oppo, credentials, packageName) as _Oppo;
    return channel._task(versionCode);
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
    if (channel is _SharedVersionChannel) {
      if (channel is _Vivo &&
          kind == StoreVersionKind.online &&
          channel.hasOnlineCredentials) {
        return channel.onlineVersion();
      }
      // Only share concurrent reads. A new refresh must always reach the store.
      final account = sha256.convert(
        utf8.encode(
          jsonEncode(channel.credentials.take(store.credentialCount).toList()),
        ),
      );
      final key = (store, packageName, account.toString());
      final pending = _lookups.putIfAbsent(key, channel.loadDetails);
      try {
        if (channel is _Vivo && kind == StoreVersionKind.online) {
          return await _vivoOnlineFallback(channel, pending);
        }
        return channel.readVersion(kind, await pending);
      } finally {
        if (identical(_lookups[key], pending)) _lookups.remove(key);
      }
    }
    if (channel is _Oppo && kind == StoreVersionKind.online) {
      // app/info defaults to the latest version, which can be a rejected build.
      final key = sha256.convert(
        utf8.encode(jsonEncode([credentials.first.trim(), packageName])),
      );
      final cache = File('${_records.path}/oppo-live-$key.txt');
      int? lastLive;
      try {
        if (await cache.exists()) {
          lastLive = int.tryParse(await cache.readAsString());
        }
      } on FileSystemException {
        // A missing cache must not block the live query.
      }
      final status = await channel.onlineVersion(lastLive, versionCode);
      if (status.code != null && status.code != lastLive) {
        try {
          await cache.parent.create(recursive: true);
          await cache.writeAsString(status.code.toString(), flush: true);
        } on FileSystemException {
          // The platform response remains usable without the cache.
        }
      }
      return status;
    }
    return channel.query(kind, versionCode);
  }

  // Existing API-upload profiles can still identify a live version when the
  // details endpoint describes an approved, on-sale build. During a rollout
  // that same endpoint can instead return the draft, or just code 11010.
  Future<StoreVersionStatus> _vivoOnlineFallback(
    _Vivo channel,
    Future<Map<String, dynamic>> pending,
  ) async {
    final key = (channel.credentials.first, channel.packageName);
    final StoreVersionStatus result;
    try {
      result = channel.readVersion(StoreVersionKind.online, await pending);
    } on VivoDetailsProcessing {
      return _previousVivoVersion(
        key,
        const StoreVersionStatus('平台处理中', detail: '请在 vivo 凭证中配置在架查询账号'),
      );
    }
    if (result.code != null) {
      _vivoLastLive[key] = result;
    } else if (result.label == '已下架') {
      _vivoLastLive.remove(key);
    } else {
      return _previousVivoVersion(key, result);
    }
    return result;
  }

  StoreVersionStatus _previousVivoVersion(
    (String, String) key,
    StoreVersionStatus fallback,
  ) {
    final previous = _vivoLastLive[key];
    if (previous == null) return fallback;
    return StoreVersionStatus(
      '上次确认',
      code: previous.code,
      name: previous.name,
      detail: '配置在架查询账号可单独获取线上版本',
    );
  }

  Directory _historyDirectory(ReviewStore store, List<String> credentials) {
    final account = sha256.convert(
      utf8.encode(
        jsonEncode([
          credentials.first.trim(),
          if (store == ReviewStore.tencent) credentials[2].trim(),
        ]),
      ),
    );
    return Directory('${_records.path}/uploads/${store.name}/$account');
  }

  Future<List<ApkUploadEntry>> uploadHistory(
    ReviewStore store,
    List<String> credentials, {
    String? fingerprint,
  }) async {
    final directory = _historyDirectory(store, credentials);
    if (!await directory.exists()) return [];
    final entries = <ApkUploadEntry>[];
    await for (final file in directory.list(followLinks: false)) {
      if (file is! File || !file.path.endsWith('.json')) continue;
      if (fingerprint != null && !file.path.endsWith('-$fingerprint.json')) {
        continue;
      }
      final data = _map(jsonDecode(await file.readAsString()));
      entries.add(
        ApkUploadEntry(
          data['name'] as String,
          data['packageName'] as String,
          data['versionName'] as String,
          data['versionCode'] as int,
          data['sha256'] as String,
          DateTime.parse(data['uploadedAt'] as String).toLocal(),
          confirmed: data['confirmed'] != false,
          reference: data['reference'] as String?,
        ),
      );
    }
    entries.sort((a, b) => b.uploadedAt.compareTo(a.uploadedAt));
    return entries;
  }

  // Bind the encrypted platform reference to this account and exact APK.
  rsa.Encrypter _referenceCipher(
    ReviewStore store,
    _StoreChannel channel,
    ReviewArtifact apk,
  ) {
    final context = jsonEncode([
      'store-upload-v1',
      store.name,
      channel.credentials.first,
      if (store == ReviewStore.tencent) channel.credentials[2],
      apk.packageName,
      apk.versionCode,
      apk.fingerprint,
    ]);
    final key = Hmac(
      sha256,
      utf8.encode(channel.credentials[1]),
    ).convert(utf8.encode(context));
    return rsa.Encrypter(
      rsa.AES(
        rsa.Key(Uint8List.fromList(key.bytes)),
        mode: rsa.AESMode.gcm,
        padding: null,
      ),
    );
  }

  Future<List<ReviewArtifact>> remotePackages(
    ReviewStore store,
    List<String> credentials,
    String packageName,
  ) async {
    if (!ReviewArtifact.isPackageName(packageName)) {
      throw const StoreReviewException('请先选择项目或填写包名');
    }
    return _channel(store, credentials, packageName).remotePackages();
  }

  StoreReviewUpload? selectUploaded(
    ReviewStore store,
    List<String> credentials,
    String scope, {
    ReviewArtifact? remote,
    ApkUploadEntry? entry,
  }) {
    if (entry != null) {
      if (!entry.confirmed || store == ReviewStore.xiaomi) return null;
      final apk = ReviewArtifact._(
        path: '',
        name: entry.name,
        packageName: entry.packageName,
        versionName: entry.versionName,
        versionCode: entry.versionCode,
        fingerprint: entry.fingerprint,
      );
      return restoreUpload(store, credentials, apk, scope, entry);
    }
    if (remote == null || remote.path.isNotEmpty || !store.bindsDraftOnUpload) {
      return null;
    }
    final channel = _channel(store, credentials, remote.packageName);
    final send = channel.resume(remote);
    return send == null
        ? null
        : StoreReviewUpload._(store, remote, scope, channel, send);
  }

  StoreReviewUpload? restoreUpload(
    ReviewStore store,
    List<String> credentials,
    ReviewArtifact apk,
    String scope,
    ApkUploadEntry entry,
  ) {
    if (!entry.confirmed ||
        entry.packageName != apk.packageName ||
        entry.versionCode != apk.versionCode ||
        entry.versionName != apk.versionName ||
        entry.fingerprint != apk.fingerprint ||
        store == ReviewStore.xiaomi) {
      return null;
    }
    final channel = _channel(store, credentials, apk.packageName);
    if (!store.bindsDraftOnUpload) {
      final reference = entry.reference;
      if (reference == null) return null;
      try {
        final bytes = base64Decode(reference);
        final plain = _referenceCipher(store, channel, apk).decrypt(
          rsa.Encrypted(bytes.sublist(12)),
          iv: rsa.IV(bytes.sublist(0, 12)),
        );
        channel.uploadReference = Map<String, String>.from(
          jsonDecode(plain) as Map,
        );
      } on Object {
        return null;
      }
    }
    final send = channel.resume(apk);
    if (send == null) return null;
    return StoreReviewUpload._(store, apk, scope, channel, send);
  }

  Future<bool> _rememberUpload(
    ReviewStore store,
    _StoreChannel channel,
    ReviewArtifact apk, {
    bool confirmed = true,
  }) async {
    final now = DateTime.now().toUtc();
    try {
      final directory = _historyDirectory(store, channel.credentials);
      await directory.create(recursive: true);
      final path =
          '${directory.path}/${now.microsecondsSinceEpoch}-${apk.fingerprint}';
      String? reference;
      if (confirmed && channel.uploadReference.isNotEmpty) {
        final iv = rsa.IV.fromSecureRandom(12);
        final encrypted = _referenceCipher(
          store,
          channel,
          apk,
        ).encrypt(jsonEncode(channel.uploadReference), iv: iv);
        reference = base64Encode([...iv.bytes, ...encrypted.bytes]);
      }
      final temp = File('$path.tmp');
      await temp.writeAsString(
        jsonEncode({
          'name': apk.name,
          'packageName': apk.packageName,
          'versionCode': apk.versionCode,
          'versionName': apk.versionName,
          'sha256': apk.fingerprint,
          'uploadedAt': now.toIso8601String(),
          'confirmed': confirmed,
          'reference': ?reference,
        }),
        flush: true,
      );
      await temp.rename('$path.json');
      return true;
    } on FileSystemException {
      // The remote upload already succeeded. Keep its submission handle usable.
      return false;
    }
  }

  Future<StoreReviewUpload> upload({
    required ReviewStore store,
    required List<String> credentials,
    required ReviewArtifact apk,
    required String releaseScope,
  }) async {
    final channel = _channel(store, credentials, apk.packageName);
    if (store == ReviewStore.vivo || store == ReviewStore.xiaomi) {
      final maxGiB = store == ReviewStore.vivo ? 3 : 2;
      if (await File(apk.path).length() > maxGiB * 1024 * 1024 * 1024) {
        throw StoreReviewException('${store.label} APK 不能超过 $maxGiB GB');
      }
    }
    // Submission receipts protect against duplicate submissions only.
    final review = await channel.query(StoreVersionKind.review, null);
    if (review.reviewing) throw StoreReviewInProgress(review);
    final online = store == ReviewStore.tencent
        ? (await channel.query(StoreVersionKind.online, null)).code
        : review.onlineCode;
    if (online != null && apk.versionCode <= online) {
      throw StoreReviewException('APK 版本号必须大于线上版本号 $online');
    }
    _SendForReview? send;
    if (store != ReviewStore.xiaomi) {
      try {
        send = await _withSnapshot(apk, (file) => channel.stage(file, apk));
      } on _OppoUploadUnconfirmed {
        await _rememberUpload(store, channel, apk, confirmed: false);
        rethrow;
      }
    }
    if (send == null) await _checkFingerprint(File(apk.path), apk);
    final upload = StoreReviewUpload._(
      store,
      apk,
      releaseScope,
      channel,
      send,
      reviewAtUpload: review,
    );
    if (send != null) {
      upload.historySaved = await _rememberUpload(store, channel, apk);
    }
    return upload;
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
    if (notes.trim().isEmpty) {
      throw const StoreReviewException('请输入更新描述');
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
      final receipts = {...?previous?.channels};
      channel.token = null;
      upload.oppoTask = null;
      // Rebuild the OPPO submission from the upload receipt on every attempt.
      final submitRequest = channel is _Oppo
          ? channel.resume(apk)
          : upload._send;
      if (submitRequest == null && store != ReviewStore.xiaomi) {
        throw const StoreReviewException('请先上传或选择已上传的 APK');
      }
      final sent = ReviewRecord(notes, receipts);
      ReviewReceipt receipt(String state) => ReviewReceipt(
        apk.packageName,
        apk.versionCode,
        apk.fingerprint,
        state,
      );
      Future<void> beforeSubmit() async {
        if (store == ReviewStore.honor) onProgress('提交审核…');
        receipts[store.name] = receipt('提交结果待确认');
        await _save(recordFile, sent);
      }

      try {
        if (submitRequest case final send?) {
          onProgress(store == ReviewStore.honor ? '正在核对荣耀草稿…' : '提交审核…');
          await send(notes, beforeSubmit);
        } else {
          onProgress('上传 APK 并提交审核…');
          await _withSnapshot(apk, (file) async {
            final send = await channel.stage(file, apk);
            await send(notes, beforeSubmit);
          });
        }
      } on _SubmissionRejected {
        // A definitive business rejection must not leave an uncertain receipt.
        // A timeout or a malformed response still needs manual verification.
        if (previous == null) {
          await recordFile.delete();
        } else {
          await _save(recordFile, previous);
        }
        rethrow;
      }
      if (channel is _Oppo) {
        onProgress('核对 OPPO 发布任务…');
        final task = await channel.waitForTask(apk.versionCode);
        upload.oppoTask = task;
        if (task.reviewState != StoreReviewState.processed) {
          receipts[store.name] = receipt(task.label);
          await _save(recordFile, sent);
          if (task.reviewState == StoreReviewState.processingFailed) {
            throw StoreReviewException(task.detail ?? task.label);
          }
          onProgress(task.detail ?? task.label);
          return;
        }
      }
      if (store == ReviewStore.xiaomi) {
        upload.historySaved = await _rememberUpload(store, channel, apk);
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
      store.expandCredentials(credentials).map((value) => value.trim()),
    );
    return switch (store) {
      ReviewStore.huawei => _Huawei(_http, values, packageName),
      ReviewStore.honor => _Honor(_http, values, packageName),
      ReviewStore.oppo => _Oppo(_http, values, packageName),
      ReviewStore.vivo => _Vivo(_http, values, packageName),
      ReviewStore.xiaomi => _Xiaomi(
        _http,
        values,
        packageName,
        _waitForXiaomiLookup,
      ),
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
