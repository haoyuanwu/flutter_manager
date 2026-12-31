import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as rsa;
import 'package:flutter_manager/src/data/apk_signing_service.dart';
import 'package:flutter_manager/src/data/distribution_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/store_review_artifacts.dart';
import 'package:flutter_manager/src/data/store_review_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _Artifacts extends DistributionService {
  @override
  Future<List<DistributionArtifact>> scanArtifacts(
    String projectPath, {
    bool deduplicate = true,
  }) async => [
    for (final name in [
      'app-huawei-release.apk',
      'app-honor-release.apk',
      'app-xiaomi-debug.apk',
      'app-unknown-release.apk',
      'app-vivo-release.apk',
    ])
      DistributionArtifact(
        path: '$projectPath/$name',
        name: name,
        type: DistributionArtifactType.apk,
        size: 1,
        modified: DateTime(2026),
      ),
  ];
}

class _ApkReader extends ApkSigningService {
  _ApkReader() : super(ProcessRunner());

  @override
  Future<ApkInfo> extractApkInfo(String apkPath) async {
    final name = apkPath.split('/').last;
    return ApkInfo(
      path: apkPath,
      name: name,
      packageName: 'com.example.app',
      versionName: name.contains('vivo') ? '1.1.0' : '1.2.0',
      versionCode: '12',
      channel: name.contains('unknown') ? 'OPPO' : '未知',
    );
  }
}

// Disposable offline fixture for verifying the provider's RSA envelope.
// No store credentials, network or external tools are needed by these tests.
const _miPublicKey = '''-----BEGIN PUBLIC KEY-----
MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDCNgnqZokpIxVXJw9R9je1vDxE
U6BiZT1Ig2Yp1W4BBtc7r+1Z++Tl67l51wJDC8f3OmnU0SjCDk/9Kx5T8tcA6E/z
Pb9DBs31T6Z/3tSbkxwLBVMDUyAvZRiOL97w80OHSUtMF3LBM4PZF54BBZ09PGy+
H1kzxKN4umKvbKLznQIDAQAB
-----END PUBLIC KEY-----''';
const _miCertificate = '''-----BEGIN CERTIFICATE-----
MIICGjCCAYOgAwIBAgIUZCAivDXrOgnGCLKj64c7YeCJ2OIwDQYJKoZIhvcNAQEL
BQAwHzEdMBsGA1UEAwwUc3RvcmUtcmV2aWV3LmludmFsaWQwHhcNMjYxMjE1MDYx
NDUxWhcNMjcxMjE1MDYxNDUxWjAfMR0wGwYDVQQDDBRzdG9yZS1yZXZpZXcuaW52
YWxpZDCBnzANBgkqhkiG9w0BAQEFAAOBjQAwgYkCgYEAwjYJ6maJKSMVVycPUfY3
tbw8RFOgYmU9SINmKdVuAQbXO6/tWfvk5eu5edcCQwvH9zpp1NEowg5P/SseU/LX
AOhP8z2/QwbN9U+mf97Um5McCwVTA1MgL2UYji/e8PNDh0lLTBdywTOD2ReeAQWd
PTxsvh9ZM8SjeLpir2yi850CAwEAAaNTMFEwHQYDVR0OBBYEFJFUlmyWwoqmeXWR
dW5H3gTuuD+QMB8GA1UdIwQYMBaAFJFUlmyWwoqmeXWRdW5H3gTuuD+QMA8GA1Ud
EwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADgYEADDK+Kyw55Yq8BV1VXxbjpJlI
wBhFPi6Yl3BxJhXw8uSR99ThWL2AL8bOboX96CEsY2OByVXmUoxSylx4xdT614xI
v8czAzVXYB8MOzFN45SVY6cT8AGVUKdqxo6ge5Q2GgzVEANyOrVfVFe+gEYHlHwV
7FuKm51HV1X5fnKlYfM=
-----END CERTIFICATE-----''';

Map<String, dynamic> _readMiSignature(String sig) {
  final n = rsa.RSAKeyParser().parse(_miPublicKey).modulus!;
  final d = BigInt.parse(
    '16f5d48e45b909880049e1704a3c55b1c2a34d60a5a17c5e96681277f7a79daf'
    '755ab51dd67995422970301b5f4515eb7a2b09c0034a5246e6e60366fe7dc335'
    '3f0bf33948f69a450a4bba12f11ec9ab0ddc79d0663d1dd8c3aa8b43d9495cef'
    '3da27092868ae703f32e71ba9711912db9c7b48b318a01a1b25cee43f2c5f371',
    radix: 16,
  );
  final width = (n.bitLength + 7) ~/ 8 * 2;
  final bytes = <int>[];
  expect(sig, matches(RegExp(r'^[a-f0-9]+$')));
  expect(sig.length % width, 0);
  for (var i = 0; i < sig.length; i += width) {
    final cipher = BigInt.parse(sig.substring(i, i + width), radix: 16);
    final plain = cipher.modPow(d, n).toRadixString(16).padLeft(width, '0');
    final block = rsa.Encrypted.fromBase16(plain).bytes;
    expect(block.take(2), [0, 2]);
    final separator = block.indexOf(0, 2);
    expect(separator, greaterThanOrEqualTo(10));
    bytes.addAll(block.skip(separator + 1));
  }
  return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
}

class _XiaomiApi {
  final dio = Dio();
  final calls = <String>[];
  final requests = <Map<String, dynamic>>[];
  final signatures = <String>[];
  final fileHashes = <Map<String, String>>[];
  final query = <String, dynamic>{
    'result': 0,
    'updateVersion': true,
    'packageInfo': <String, dynamic>{
      'appName': '示例应用',
      'packageName': 'com.example.app',
      'versionName': '1.1.0',
      'versionCode': 11,
      'onlineVersionCode': 6,
    },
  };
  final push = <String, dynamic>{'result': 0};
  bool timeout = false;

  _XiaomiApi() {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final endpoint = options.uri.pathSegments.last;
          calls.add(endpoint);
          final form = options.data as FormData;
          final fields = Map.fromEntries(form.fields);
          requests.add(
            jsonDecode(fields['RequestData']!) as Map<String, dynamic>,
          );
          signatures.add(fields['SIG']!);
          fileHashes.add({
            'RequestData': md5
                .convert(utf8.encode(fields['RequestData']!))
                .toString(),
            for (final entry in form.files)
              entry.key: (await md5.bind(entry.value.finalize()).first)
                  .toString(),
          });
          if (endpoint == 'push' && timeout) {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.receiveTimeout,
              ),
            );
            return;
          }
          handler.resolve(
            Response(
              requestOptions: options,
              data: endpoint == 'query' ? query : push,
            ),
          );
        },
      ),
    );
  }
}

class _VivoApi {
  final Dio dio = Dio();
  final calls = <String>[];
  final requests = <Map<String, dynamic>>[];
  final overrides = <String, Map<String, dynamic>>{};
  String? notes;
  var failSubmission = false;
  var onlineVersion = 6;
  var status = 3;
  var sale = 1;
  int? device = 2;
  String? reason;

  _VivoApi() {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final raw = request.data;
          final fields = raw is FormData
              ? Map.fromEntries(raw.fields)
              : Map<String, dynamic>.from(raw as Map);
          final method = fields['method'] as String;
          expect(request.method, 'POST');
          expect(
            request.uri.toString(),
            'https://developer-api.vivo.com.cn/router/rest',
          );
          expect(fields['format'], 'json');
          expect(fields['v'], '1.0');
          expect(fields['sign_method'], 'hmac');
          expect(fields['target_app_key'], 'developer');
          expect(fields['packageName'], 'com.example.app');
          expect(fields['timestamp'], matches(RegExp(r'^\d{13}$')));
          final keys = fields.keys.where((key) => key != 'sign').toList()
            ..sort();
          final payload = keys.map((key) => '$key=${fields[key]}').join('&');
          expect(
            fields['sign'],
            Hmac(
              sha256,
              utf8.encode('secret'),
            ).convert(utf8.encode(payload)).toString(),
          );
          if (raw is FormData) {
            expect(raw.files.single.key, 'file');
            expect(fields, isNot(contains('file')));
          }
          calls.add(method);
          requests.add(fields);
          if (method == 'app.sync.update.app') {
            notes = fields['updateDesc'] as String;
            if (failSubmission) {
              handler.reject(
                DioException(
                  requestOptions: request,
                  type: DioExceptionType.receiveTimeout,
                ),
              );
              return;
            }
          }
          handler.resolve(
            Response(
              requestOptions: request,
              data:
                  overrides[method] ??
                  {
                    'code': 0,
                    'subCode': '0',
                    if (method != 'app.sync.update.app')
                      'data': switch (method) {
                        'app.query.details' => {
                          'status': status,
                          'saleStatus': sale,
                          'versionCode': onlineVersion,
                          'compatibleDevice': ?device,
                          'unPassReason': ?reason,
                        },
                        'app.upload.apk.app' => {
                          'serialnumber': 'fake-upload',
                          'versionCode': 12,
                          'fileMd5': md5
                              .convert(utf8.encode('test apk'))
                              .toString(),
                        },
                        'app.upload.copyright' => {
                          'serialnumber': 'image-serial',
                        },
                        'app.upload.ecopyright' => {
                          'serialnumber': 'pdf-serial',
                        },
                        _ => throw StateError('Unexpected call: $method'),
                      },
                  },
            ),
          );
        },
      ),
    );
  }
}

void main() {
  const creds = ['id', 'secret'];
  const scope = '/example/project';
  const notes = '修复启动时的显示问题';
  late Directory temp;
  late ReviewArtifact apk;
  late _VivoApi api;
  late StoreReviewService service;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('store-review-test-');
    final file = await File('${temp.path}/demo.apk').writeAsString('test apk');
    apk = await ReviewArtifact.read(
      file.path,
      inspect: (_) async => (
        packageName: 'com.example.app',
        versionName: '1.2.0',
        versionCode: '12',
      ),
    );
    api = _VivoApi();
    service = StoreReviewService(http: api.dio, recordsDirectory: temp);
  });

  tearDown(() async {
    api.dio.close(force: true);
    await temp.delete(recursive: true);
  });

  Future<StoreReviewUpload> upload({String releaseScope = scope}) =>
      service.upload(
        store: ReviewStore.vivo,
        credentials: creds,
        apk: apk,
        releaseScope: releaseScope,
      );

  Future<void> submit(StoreReviewUpload staged, {String description = notes}) =>
      service.submit(upload: staged, notes: description, onProgress: (_) {});

  group('Xiaomi', () {
    const account =
        '{"zh_CN":{"accounts":[{"t":1,"a":"demo","p":"example"}],"auditNotes":"登录测试"}}';
    const profile = [
      'example@sample.invalid',
      'test-access-value',
      _miCertificate,
      'https://sample.invalid/privacy',
      account,
    ];
    late _XiaomiApi mi;
    late StoreReviewService client;
    setUp(() {
      mi = _XiaomiApi();
      client = StoreReviewService(http: mi.dio, recordsDirectory: temp);
    });
    tearDown(() => mi.dio.close(force: true));
    Future<StoreReviewUpload> prepare() => client.upload(
      store: ReviewStore.xiaomi,
      credentials: profile,
      apk: apk,
      releaseScope: scope,
    );
    Future<StoreVersionStatus> lookup(StoreVersionKind kind) =>
        client.query(ReviewStore.xiaomi, profile, apk.packageName, kind: kind);
    Future<void> send(StoreReviewUpload upload) =>
        client.submit(upload: upload, notes: notes, onProgress: (_) {});

    test(
      'online and latest versions differ without implying active review',
      () async {
        mi.query['updateVersion'] = false;
        final tiles = await Future.wait(StoreVersionKind.values.map(lookup));
        expect(mi.calls, ['query']);
        expect(tiles.first.code, 6);
        expect(tiles.first.name, isNull);
        expect(tiles.last.code, 11);
        expect(tiles.last.name, '1.1.0');
        expect(tiles.last.reviewState, StoreReviewState.unknown);
        expect(tiles.last.detail, contains('官网'));
        expect(mi.requests.single, {
          'userName': profile[0],
          'packageName': apk.packageName,
        });
      },
    );

    test('zero onlineVersionCode is not on sale', () async {
      (mi.query['packageInfo'] as Map)['onlineVersionCode'] = 0;
      final online = await lookup(StoreVersionKind.online);
      expect(online.code, isNull);
      expect(online.name, isNull);
      expect(online.label, '未上架');
    });

    for (final icon in ['', 'assets/images/app_logo.png']) {
      test(
        'push signs exactly the attached bytes with icon = ${icon.isNotEmpty}',
        () async {
          final staged = await prepare();
          expect(mi.calls, ['query']);
          expect(
            await client.uploadHistory(ReviewStore.xiaomi, profile),
            isEmpty,
          );
          staged.applySubmissionSettings([...profile, icon]);
          await send(staged);
          expect(mi.calls, ['query', 'query', 'push']);
          for (final (i, sig) in mi.signatures.indexed) {
            expect(_readMiSignature(sig), {
              'password': profile[1],
              'sig': unorderedEquals([
                for (final hash in mi.fileHashes[i].entries)
                  {'name': hash.key, 'hash': hash.value},
              ]),
            });
          }
          final request = mi.requests.last;
          expect(request['synchroType'], 1);
          expect(request['userName'], profile[0]);
          expect(jsonDecode(request['appInfo'] as String), {
            'appName': '示例应用',
            'packageName': apk.packageName,
            'versionName': apk.versionName,
            'privacyUrl': profile[3],
            'updateDesc': notes,
            'testAccount': account,
          });
          expect(
            mi.fileHashes.last.keys,
            unorderedEquals([
              'RequestData',
              'apk',
              if (icon.isNotEmpty) 'icon',
            ]),
          );
          expect(
            mi.fileHashes.last['apk'],
            md5.convert(await File(apk.path).readAsBytes()).toString(),
          );
          if (icon.isNotEmpty) {
            expect(
              mi.fileHashes.last['icon'],
              md5.convert(await File(icon).readAsBytes()).toString(),
            );
          }
          final history = await client.uploadHistory(
            ReviewStore.xiaomi,
            profile,
          );
          expect(history.single.fingerprint, apk.fingerprint);
          expect(
            (await client.recordFor(
              scope,
              apk.versionName,
            ))!.channels['xiaomi']!.state,
            '已提交',
          );
        },
      );
    }

    test(
      'permission denied does not push or invent an audit outcome',
      () async {
        final staged = await prepare();
        mi.query['updateVersion'] = false;
        await expectLater(
          send(staged),
          throwsA(
            isA<StoreReviewException>().having(
              (e) => e.message,
              'message',
              contains('updateVersion=false'),
            ),
          ),
        );
        expect(mi.calls, ['query', 'query']);
        expect(await client.recordFor(scope, apk.versionName), isNull);
      },
    );

    test(
      'explicit push rejection can retry with the same prepared file',
      () async {
        final staged = await prepare();
        mi.push.addAll({'result': -100, 'message': '应用图标不能为空'});
        await expectLater(
          send(staged),
          throwsA(
            isA<StoreReviewException>().having(
              (e) => e.message,
              'message',
              contains('小米凭证中选择应用图标'),
            ),
          ),
        );
        expect(await client.recordFor(scope, apk.versionName), isNull);
        expect(
          await client.uploadHistory(ReviewStore.xiaomi, profile),
          isEmpty,
        );
        staged.applySubmissionSettings([
          ...profile,
          'assets/images/app_logo.png',
        ]);
        mi.push['result'] = 0;
        await send(staged);
        expect(mi.fileHashes.last, contains('icon'));
        expect(
          await client.uploadHistory(ReviewStore.xiaomi, profile),
          hasLength(1),
        );
      },
    );

    test(
      'timeout keeps the uncertain receipt and never repeats push',
      () async {
        mi.timeout = true;
        await expectLater(
          send(await prepare()),
          throwsA(isA<StoreReviewException>()),
        );
        expect(
          (await client.recordFor(
            scope,
            apk.versionName,
          ))!.channels['xiaomi']!.state,
          '提交结果待确认',
        );
        expect(mi.calls.where((call) => call == 'push'), hasLength(1));
      },
    );

    test('account schemas reject legacy text and validate nested fields', () {
      String? validate(Object value) => storeTestAccountError(
        ReviewStore.xiaomi,
        jsonEncode({'zh_CN': value}),
      );
      expect(storeTestAccountError(ReviewStore.xiaomi, account), isNull);
      expect(storeTestAccountError(ReviewStore.xiaomi, ''), isNull);
      expect(storeTestAccountError(ReviewStore.vivo, account), isNotNull);
      expect(validate('old format'), isNotNull);
      expect(validate({'auditNotes': '字' * 501}), isNotNull);
      expect(
        validate({
          'accounts': List.filled(6, {'t': 1}),
        }),
        isNotNull,
      );
      for (final bad in [
        {'t': 3},
        {'t': 1, 'p': 'no account'},
        {'t': 2, 'c': 'x' * 51},
      ]) {
        expect(
          validate({
            'accounts': [bad],
          }),
          isNotNull,
        );
      }
    });
  });

  for (final description in ['修', '更新内容\n' * 100 + '完成']) {
    test(
      'forwards all ${description.length} release note characters',
      () async {
        await submit(await upload(), description: description);
        expect(api.notes, description);
        expect(
          (await service.recordFor(scope, apk.versionName))!.notes,
          description,
        );
      },
    );
  }

  test(
    'upload history survives restart and isolates accounts and files',
    () async {
      await upload();
      final restarted = StoreReviewService(
        http: api.dio,
        recordsDirectory: temp,
      );
      final entries = await restarted.uploadHistory(
        ReviewStore.vivo,
        creds,
        fingerprint: apk.fingerprint,
      );
      expect(entries.single.name, apk.name);
      expect(entries.single.versionCode, apk.versionCode);
      expect(entries.single.packageName, apk.packageName);
      expect(entries.single.fingerprint, apk.fingerprint);
      expect(await restarted.uploadHistory(ReviewStore.oppo, creds), isEmpty);
      expect(
        await restarted.uploadHistory(ReviewStore.vivo, ['other', 'secret']),
        isEmpty,
      );
      expect(
        await restarted.uploadHistory(
          ReviewStore.vivo,
          creds,
          fingerprint: '0' * 64,
        ),
        isEmpty,
      );
      await upload();
      expect(
        await restarted.uploadHistory(ReviewStore.vivo, creds),
        hasLength(2),
      );
      expect(
        api.calls.where((call) => call == 'app.upload.apk.app'),
        hasLength(2),
      );
    },
  );

  test('upload only prepares the remote package and does not submit', () async {
    final staged = await upload();
    expect(api.calls, ['app.query.details', 'app.upload.apk.app']);
    expect(await service.recordFor(scope, apk.versionName), isNull);
    await submit(staged);
    expect(api.requests.last, containsPair('compatibleDevice', '2'));
    expect(api.requests.last, containsPair('apk', 'fake-upload'));
    expect(api.requests.last['fileMd5'], api.requests[1]['fileMd5']);
    expect(api.requests.last, isNot(contains('copyrightList')));
    expect(api.requests.last, isNot(contains('ecopyright')));
    expect(api.calls, [
      'app.query.details',
      'app.upload.apk.app',
      'app.sync.update.app',
    ]);
  });

  test(
    'Huawei upload reports an API-client rejection before requesting an upload slot',
    () async {
      for (final ret in <Object>[
        {'code': 203890688, 'msg': 'sensitive response body'},
        '{"code":"203890688","msg":"sensitive response body"}',
      ]) {
        final http = Dio();
        addTearDown(() => http.close(force: true));
        var requests = 0;
        http.interceptors.add(
          InterceptorsWrapper(
            onRequest: (request, handler) {
              requests++;
              expect(
                request.uri.toString(),
                'https://connect-api.cloud.huawei.com/api/oauth2/v1/token',
              );
              expect(request.method, 'POST');
              expect(request.contentType, Headers.jsonContentType);
              expect(request.data, {
                'grant_type': 'client_credentials',
                'client_id': creds[0],
                'client_secret': creds[1],
              });
              handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 200,
                  data: {'ret': ret},
                ),
              );
            },
          ),
        );
        final huawei = StoreReviewService(http: http, recordsDirectory: temp);
        await expectLater(
          huawei.upload(
            store: ReviewStore.huawei,
            credentials: creds,
            apk: apk,
            releaseScope: scope,
          ),
          throwsA(
            isA<StoreReviewException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('203890688'),
                contains('Client ID'),
                isNot(contains('sensitive response body')),
              ),
            ),
          ),
        );
        expect(requests, 1);
        expect(await huawei.recordFor(scope, apk.versionName), isNull);
      }
    },
  );

  test(
    'Huawei resolves an APK by its package and separates online and review versions',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      final requests = <String>[];
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            requests.add(request.path);
            if (!request.path.endsWith('/token')) {
              expect(request.headers['Authorization'], 'Bearer mock-token');
              expect(request.headers['client_id'], creds[0]);
            }
            if (request.path.endsWith('/appid-list')) {
              expect(request.queryParameters, {
                'packageName': apk.packageName,
                'packageTypes': '1',
              });
            }
            if (request.path.endsWith('/app-info')) {
              expect(request.queryParameters['appId'], '10001');
            }
            final data = switch (request.path) {
              final path when path.endsWith('/token') => {
                'access_token': 'mock-token',
              },
              final path when path.endsWith('/appid-list') => {
                'ret': {'code': 0},
                'appids': [
                  {'key': '应用展示名称', 'value': '10001'},
                ],
              },
              final path when path.endsWith('/app-info') => {
                'ret': '{"code":0}',
                'appInfo': {
                  'releaseState': 5,
                  'onShelfVersionCode': 11,
                  'onShelfVersionNumber': '1.1.0',
                  'versionCode': 12,
                  'versionNumber': '1.2.0',
                },
              },
              _ => throw StateError('Unexpected Huawei request'),
            };
            handler.resolve(
              Response(requestOptions: request, statusCode: 200, data: data),
            );
          },
        ),
      );
      final huawei = StoreReviewService(http: http, recordsDirectory: temp);
      final status = await huawei.query(
        ReviewStore.huawei,
        creds,
        apk.packageName,
        kind: StoreVersionKind.online,
      );
      expect((status.name, status.code), ('1.1.0', 11));
      final review = await huawei.query(
        ReviewStore.huawei,
        creds,
        apk.packageName,
        kind: StoreVersionKind.review,
      );
      expect((review.name, review.code, review.label), ('1.2.0', 12, '审核中'));
      expect(requests, hasLength(6));
    },
  );

  test(
    'Huawei upload binds the APK and submits only on explicit request',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      final requests = <String>[];
      var linked = false;
      var draftVersion = apk.versionCode;
      var packageId = 'draft-id';
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final endpoint = request.uri.pathSegments.last;
            requests.add(endpoint);
            if (endpoint == 'upload-url') {
              expect(request.queryParameters['appId'], '10001');
            }
            if (endpoint == 'app-file-info') {
              expect(request.method, 'PUT');
              expect(request.queryParameters['appId'], '10001');
              expect(request.data['files'], [
                {'fileName': apk.name, 'fileDestUrl': 'mock-uploaded-apk'},
              ]);
              linked = true;
            }
            final data = switch (endpoint) {
              'token' => {'access_token': 'mock-token'},
              'appid-list' => {
                'ret': {'code': 0},
                'appids': [
                  {'key': '商店展示名称', 'value': '10001'},
                ],
              },
              'app-info' => {
                'ret': {'code': 0},
                'appInfo': {
                  'releaseState': linked ? 7 : 0,
                  'onShelfVersionCode': 11,
                  'versionCode': linked ? draftVersion : 11,
                  'versionNumber': apk.versionName,
                },
              },
              'package-list' => {
                'ret': {'code': 0},
                'pkgList': [
                  {
                    'pkgVersion': 'old',
                    'versionCode': 11,
                    'fileName': 'old.apk',
                  },
                  {
                    'pkgVersion': packageId,
                    'versionCode': draftVersion,
                    'fileName': 'draft.apk',
                  },
                ],
              },
              'upload-url' => {
                'ret': {'code': 0},
                'uploadUrl': 'https://upload.example.test/apk',
                'authCode': 'mock-auth',
              },
              'apk' => {
                'result': {
                  'UploadFileRsp': {
                    'ifSuccess': 1,
                    'fileInfoList': [
                      {'fileDestUrl': 'mock-uploaded-apk'},
                    ],
                  },
                },
              },
              'app-file-info' || 'app-submit' => {
                'ret': {'code': 0},
              },
              _ => throw StateError(
                'Unexpected Huawei upload request: $endpoint',
              ),
            };
            handler.resolve(Response(requestOptions: request, data: data));
          },
        ),
      );

      final huawei = StoreReviewService(http: http, recordsDirectory: temp);
      final staged = await huawei.upload(
        store: ReviewStore.huawei,
        credentials: creds,
        apk: apk,
        releaseScope: scope,
      );
      expect(requests, [
        'token',
        'appid-list',
        'app-info',
        'upload-url',
        'apk',
        'app-file-info',
      ]);
      expect(await huawei.recordFor(scope, apk.versionName), isNull);

      draftVersion = 11;
      await expectLater(
        huawei.submit(upload: staged, notes: notes, onProgress: (_) {}),
        throwsA(isA<StoreReviewException>()),
      );
      expect(requests, isNot(contains('app-submit')));

      draftVersion = apk.versionCode;
      final packages = await huawei.remotePackages(
        ReviewStore.huawei,
        creds,
        apk.packageName,
      );
      expect(packages.single.name, 'draft.apk');
      final selected = huawei.selectUploaded(
        ReviewStore.huawei,
        creds,
        scope,
        remote: packages.single,
      )!;
      packageId = 'changed';
      await expectLater(
        huawei.submit(upload: selected, notes: notes, onProgress: (_) {}),
        throwsA(isA<StoreReviewException>()),
      );
      expect(requests, isNot(contains('app-submit')));
      packageId = 'draft-id';
      await huawei.submit(upload: selected, notes: notes, onProgress: (_) {});
      expect(requests.last, 'app-submit');
      expect(requests.where((item) => item == 'app-file-info'), hasLength(1));
    },
  );

  group('Honor', () {
    final oldHash = '0' * 64;
    late Dio http;
    late StoreReviewService honor;
    late StoreReviewUpload staged;
    late List<String> endpointHistory;
    late List<String> progress;
    late int readsAfterBinding;
    late int Function() audit;
    late int Function() currentCode;
    late List<String?> Function() hashes;

    setUp(() async {
      http = Dio();
      addTearDown(() => http.close(force: true));
      endpointHistory = [];
      progress = [];
      var linked = false;
      readsAfterBinding = 0;
      audit = () => 4;
      currentCode = () => apk.versionCode;
      hashes = () => [apk.fingerprint];
      const appId = '10002';
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final endpoint = request.uri.pathSegments.last;
            endpointHistory.add(endpoint);
            if (endpoint == 'token') {
              expect(request.uri.host, 'iam.developer.honor.com');
            }
            if (endpoint == 'update-file-info') {
              expect(request.queryParameters['appId'], appId);
              expect(request.data, {
                'bindingFileList': [
                  {'objectId': 123, 'languageId': 'zh-CN'},
                ],
              });
              linked = true;
            }
            if (endpoint == 'get-file-upload-url') {
              expect(request.data.single['fileSha256'], apk.fingerprint);
            }
            if (endpoint == 'get-app-current-release' && linked) {
              readsAfterBinding++;
            }
            if (endpoint == 'update-language-info') {
              expect(
                request.data['languageInfoList'].single['newFeature'],
                notes,
              );
            }
            final data = switch (endpoint) {
              'token' => {'access_token': 'mock-token'},
              'get-app-id' => {
                'code': 0,
                'data': [
                  {'packageName': apk.packageName, 'appId': appId},
                ],
              },
              'get-app-current-release' => {
                'code': 0,
                'data': {
                  'auditResult': linked ? audit() : 1,
                  'versionName': apk.versionName,
                  'versionCode': linked ? currentCode() : 11,
                },
              },
              'get-app-detail' => {
                'code': 0,
                'data': {
                  'releaseInfo': {'versionCode': 11},
                  'fileInfo': [
                    for (final hash in linked ? hashes() : [oldHash])
                      {'fileType': 100, 'fileSha256': hash},
                    {'fileType': 1, 'fileSha256': 'icon-hash'},
                  ],
                  'languageInfo': [
                    {'languageId': 'zh-CN', 'appName': '测试应用'},
                  ],
                },
              },
              'get-file-upload-url' => {
                'code': 0,
                'data': [
                  {
                    'uploadUrl':
                        'https://appmarket-openapi-drcn.cloud.honor.com/upload-apk',
                    'objectId': 123,
                  },
                ],
              },
              'upload-apk' ||
              'update-file-info' ||
              'update-language-info' ||
              'submit-audit' => {'code': 0},
              _ => throw StateError('Unexpected Honor endpoint: $endpoint'),
            };
            handler.resolve(Response(requestOptions: request, data: data));
          },
        ),
      );

      honor = StoreReviewService(http: http, recordsDirectory: temp);
      staged = await honor.upload(
        store: ReviewStore.honor,
        credentials: creds,
        apk: apk,
        releaseScope: scope,
      );
      expect(endpointHistory, [
        'token',
        'get-app-id',
        'get-app-current-release',
        'get-app-detail',
        'get-file-upload-url',
        'upload-apk',
        'update-file-info',
      ]);
      expect(await honor.recordFor(scope, apk.versionName), isNull);
    });

    // Advance only the draft verification backoff. File I/O and the Dio
    // interceptors still run asynchronously and exercise the real service.
    Future<void> send(StoreReviewService client, StoreReviewUpload upload) =>
        runZoned(
          () => client.submit(
            upload: upload,
            notes: notes,
            onProgress: progress.add,
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                  zone,
                  const {1, 2, 4, 8}.contains(duration.inSeconds)
                      ? Duration.zero
                      : duration,
                  callback,
                ),
          ),
        );

    Future<void> expectBlocked(Matcher error) async {
      await expectLater(send(honor, staged), throwsA(error));
      expect(progress, ['正在核对荣耀草稿…']);
      expect(endpointHistory, isNot(contains('update-language-info')));
      expect(endpointHistory, isNot(contains('submit-audit')));
      expect(await honor.recordFor(scope, apk.versionName), isNull);
      expect(endpointHistory.where((e) => e == 'upload-apk'), hasLength(1));
      expect(
        endpointHistory.where((e) => e == 'update-file-info'),
        hasLength(1),
      );
    }

    for (final staleApproval in [false, true]) {
      test(
        'checks restored uploads with stale approval = $staleApproval',
        () async {
          audit = () => staleApproval ? 1 : 4;
          currentCode = () =>
              readsAfterBinding >= 3 && !staleApproval ? apk.versionCode : 11;
          hashes = () => [staleApproval ? oldHash : 'f' * 64];
          await expectBlocked(
            isA<HonorDraftUnconfirmed>()
                .having((e) => e.conflict, 'conflict', !staleApproval)
                .having(
                  (e) => e.message,
                  'message',
                  staleApproval
                      ? allOf(
                          contains('11'),
                          contains('12'),
                          isNot(contains('不一致')),
                        )
                      : allOf(contains('SHA-256'), contains('不一致')),
                ),
          );
          expect(readsAfterBinding, greaterThanOrEqualTo(4));
          hashes = () => [apk.fingerprint.toUpperCase()];
          final reopened = StoreReviewService(
            http: http,
            recordsDirectory: temp,
          );
          final remote = await reopened.remotePackages(
            ReviewStore.honor,
            creds,
            apk.packageName,
          );
          if (staleApproval) {
            expect(remote, isEmpty);
          } else {
            expect(remote.single.fingerprint, apk.fingerprint);
          }
          final entries = await reopened.uploadHistory(
            ReviewStore.honor,
            creds,
          );
          final restored = reopened.restoreUpload(
            ReviewStore.honor,
            creds,
            apk,
            scope,
            entries.single,
          );
          await send(reopened, restored!);
          expect(endpointHistory.last, 'submit-audit');
          expect(
            endpointHistory.where((name) => name == 'upload-apk'),
            hasLength(1),
          );
          expect(
            endpointHistory.where((name) => name == 'update-file-info'),
            hasLength(1),
          );
        },
      );
    }

    test('rechecks a stale hash after the draft version has changed', () async {
      hashes = () => readsAfterBinding == 1 ? [oldHash] : [apk.fingerprint];
      await send(honor, staged);
      expect(readsAfterBinding, 2);
      expect(progress, ['正在核对荣耀草稿…', '提交审核…']);
      expect(endpointHistory.skip(7), [
        'token',
        'get-app-current-release',
        'get-app-detail',
        'get-app-current-release',
        'get-app-detail',
        'update-language-info',
        'submit-audit',
      ]);
    });

    test(
      'keeps the pre-upload file pending if the detail never catches up',
      () async {
        hashes = () => [oldHash.toUpperCase()];
        await expectBlocked(
          isA<HonorDraftUnconfirmed>()
              .having((e) => e.conflict, 'conflict', isFalse)
              .having((e) => e.message, 'message', contains('上传前')),
        );
        expect(readsAfterBinding, 5);
      },
    );

    test(
      'does not trust an old approval unless it identifies the live version',
      () async {
        audit = () => 1;
        currentCode = () => 10;
        await expectBlocked(isA<HonorDraftUnconfirmed>());
        expect(readsAfterBinding, 5);
      },
    );

    test(
      'does not submit a different draft version even with a matching hash',
      () async {
        currentCode = () => apk.versionCode + 1;
        await expectBlocked(isA<HonorDraftUnconfirmed>());
        expect(
          endpointHistory.where((e) => e == 'get-app-detail'),
          hasLength(1),
        );
      },
    );

    test(
      'accepts a matching rejected draft with consistent language entries',
      () async {
        audit = () => 2;
        hashes = () => [apk.fingerprint, ' ${apk.fingerprint.toUpperCase()} '];
        await send(honor, staged);
        expect(readsAfterBinding, 1);
        expect(endpointHistory.last, 'submit-audit');
      },
    );

    test('waits for a hash even with a local path and matching code', () async {
      hashes = () => readsAfterBinding == 1 ? [null] : [apk.fingerprint];
      await send(honor, staged);
      expect(readsAfterBinding, 2);
      expect(endpointHistory.last, 'submit-audit');
    });

    for (final scenario in [
      'absent',
      'missing',
      'invalid',
      'mixed',
      'incomplete',
    ]) {
      test(
        'blocks $scenario hashes in both draft selection and submission',
        () async {
          hashes = () => switch (scenario) {
            'absent' => [],
            'missing' => [null],
            'invalid' => ['invalid'],
            'incomplete' => [apk.fingerprint, null],
            _ => [apk.fingerprint, oldHash],
          };
          expect(
            await honor.remotePackages(
              ReviewStore.honor,
              creds,
              apk.packageName,
            ),
            isEmpty,
          );
          await expectBlocked(
            isA<StoreReviewException>().having(
              (e) => e.message,
              'message',
              contains('SHA-256'),
            ),
          );
        },
      );
    }

    test(
      'does not resubmit the target after approval on the website',
      () async {
        audit = () => 1;
        await expectBlocked(
          isA<HonorDraftUnconfirmed>().having(
            (e) => e.status.reviewState,
            'status',
            StoreReviewState.approved,
          ),
        );
        expect(readsAfterBinding, 1);
        expect(endpointHistory.last, 'get-app-current-release');
      },
    );

    test('stops if the website submits during verification', () async {
      audit = () => readsAfterBinding == 1 ? 4 : 0;
      hashes = () => [oldHash];
      await expectBlocked(
        isA<StoreReviewInProgress>().having(
          (e) => (e.status.reviewing, e.status.code),
          'review status',
          (true, apk.versionCode),
        ),
      );
      expect(readsAfterBinding, 2);
      expect(endpointHistory.last, 'get-app-current-release');
    });
  });

  test(
    'Huawei stops upload when package lookup returns no unique App ID',
    () async {
      for (final apps in [
        <Map<String, String>>[],
        [
          {'key': '应用 A', 'value': '10001'},
          {'key': '应用 B', 'value': '10002'},
        ],
      ]) {
        final http = Dio();
        addTearDown(() => http.close(force: true));
        final requests = <String>[];
        http.interceptors.add(
          InterceptorsWrapper(
            onRequest: (request, handler) {
              final endpoint = request.uri.pathSegments.last;
              requests.add(endpoint);
              final data = switch (endpoint) {
                'token' => {'access_token': 'mock-token'},
                'appid-list' => {
                  'ret': {'code': 0},
                  'appids': apps,
                },
                _ => throw StateError(
                  'Package lookup must succeed before upload',
                ),
              };
              handler.resolve(Response(requestOptions: request, data: data));
            },
          ),
        );
        final huawei = StoreReviewService(http: http, recordsDirectory: temp);
        await expectLater(
          huawei.upload(
            store: ReviewStore.huawei,
            credentials: creds,
            apk: apk,
            releaseScope: scope,
          ),
          throwsA(
            isA<StoreReviewException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains(apk.packageName),
                contains(apps.isEmpty ? '未找到' : '多个'),
              ),
            ),
          ),
        );
        expect(requests, ['token', 'appid-list']);
      }
    },
  );

  test(
    'OPPO retries a 504 for the upload URL but never replays APK bytes',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      var slots = 0;
      var transfers = 0;
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final endpoint = request.uri.pathSegments.last;
            if (endpoint == 'upload') transfers++;
            if (endpoint == 'upload' ||
                (endpoint == 'get-upload-url' && ++slots == 1)) {
              handler.reject(
                DioException(
                  requestOptions: request,
                  response: Response(requestOptions: request, statusCode: 504),
                ),
              );
              return;
            }
            final data = switch (endpoint) {
              'token' => {'access_token': 'test-token'},
              'info' => {'version_code': 11, 'audit_status': 111},
              'get-upload-url' => {
                'upload_url': 'https://example.org/upload',
                'sign': 'signature',
              },
              _ => throw StateError(endpoint),
            };
            handler.resolve(
              Response(
                requestOptions: request,
                data: {'errno': 0, 'data': data},
              ),
            );
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      await expectLater(
        oppo.upload(
          store: ReviewStore.oppo,
          credentials: creds,
          apk: apk,
          releaseScope: scope,
        ),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'message',
            allOf(contains('上传 APK'), contains('504'), contains('待确认')),
          ),
        ),
      );
      expect(slots, 2);
      expect(transfers, 1);
      expect(await oppo.recordFor(scope, apk.versionName), isNull);
      final history = await oppo.uploadHistory(
        ReviewStore.oppo,
        creds,
        fingerprint: apk.fingerprint,
      );
      expect(history.single.confirmed, isFalse);
    },
  );

  test(
    'OPPO parameter rejection allows retry and preserves other receipts',
    () async {
      await submit(await upload());
      final http = Dio();
      addTearDown(() => http.close(force: true));
      var attempts = 0;
      final canCompress = Platform.isMacOS || Platform.isWindows;
      final picture = await File('assets/images/app_logo.png').readAsBytes();
      const small = 'https://example.org/small';
      const large = 'https://example.org/large';
      const replacement = 'https://example.org/compressed.jpg';
      var photoUploads = 0;
      var proofUploads = 0;
      var taskCalls = 0;
      var noProof = false;
      var noAge = false;
      var taskFailure = false;
      var taskPending = false;
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final endpoint = request.uri.pathSegments.last;
            if (endpoint == 'small' || endpoint == 'large') {
              final bytes = endpoint == 'large' && canCompress
                  ? [...picture, ...List.filled(1000000, 0)]
                  : picture;
              handler.resolve(
                Response(
                  requestOptions: request,
                  data: ResponseBody.fromBytes(bytes, 200),
                ),
              );
              return;
            }
            final type = endpoint == 'upload'
                ? Map.fromEntries((request.data as FormData).fields)['type']
                : null;
            final photo = type == 'photo';
            expect(type, isNot('resource'));
            final proof =
                photo &&
                (request.data as FormData).files.single.value.filename ==
                    'app_logo.png';
            if (proof) {
              proofUploads++;
            } else if (photo) {
              photoUploads++;
              final file = (request.data as FormData).files.single.value;
              expect(file.length, inInclusiveRange(1, 999999));
              expect(file.filename, endsWith('.jpg'));
            }
            if (endpoint == 'upd') {
              final form = Map<String, dynamic>.from(request.data as Map);
              final signature = form.remove('api_sign');
              final keys = form.keys.toList()..sort();
              final signed = keys.map((key) => '$key=${form[key]}').join('&');
              expect(
                signature,
                Hmac(
                  sha256,
                  utf8.encode(creds[1]),
                ).convert(utf8.encode(signed)).toString(),
              );
              expect(
                request.data['pic_url'],
                '$small,${canCompress ? replacement : large},$small',
              );
              expect(request.data['business_mobile'], '123456');
              expect(request.data['icp_url'], '备案号');
              expect(form.containsKey('electronic_cert_url'), isFalse);
              expect(form.containsKey('version_name'), isFalse);
              expect(form['age_level'], '3');
              expect(form['adaptive_equipment'], '4');
              expect(form.containsKey('adaptive_type'), isFalse);
              expect(
                form['copyright_url'],
                attempts == 0
                    ? 'https://example.org/proof.jpg'
                    : 'https://example.org/image.png',
              );
              expect(form['test_desc'], 'test');
              attempts++;
            }
            final data = switch (endpoint) {
              'token' => {'access_token': 'test-token'},
              'info' => {
                'version_code': 11,
                'audit_status': 111,
                'app_name': '示例',
                'second_category_id': 1,
                'third_category_id': 2,
                'summary': '简介',
                'detail_desc': '应用描述',
                'privacy_source_url': 'privacy',
                'icon_url': 'icon',
                'pic_url': '$small,$large,$small',
                if (!noAge) 'age_level': '3',
                'adaptive_equipment': 4,
                'adaptive_type': '0',
                'business_email': 'test@example.org',
                'business_username': '示例',
                'test_desc': 'test',
                'business_mobile': 123456,
                'icp_url': '备案号',
                'electronic_cert_url': attempts == 0
                    ? ' '
                    : 'https://example.org/cert.pdf',
                'copyright_url': !noProof
                    ? 'https://example.org/proof.jpg'
                    : '',
                'customer_contact': {'type': 1},
              },
              'get-upload-url' => {
                'upload_url': 'https://example.org/upload',
                'sign': 'signature',
              },
              'upload' => {
                'url': proof
                    ? 'https://example.org/image.png'
                    : photo
                    ? replacement
                    : 'https://example.org/demo.apk',
              },
              'upd' when attempts == 1 => {'message': '测试说明不能为空', 'logid': 123},
              'upd' when attempts == 2 => {'message': '版权证书无效', 'logid': 456},
              'upd' => {'success': true},
              'task-state' => {
                'task_state': taskPending
                    ? '1'
                    : taskFailure
                    ? '3'
                    : ++taskCalls == 1
                    ? '1'
                    : '2',
                'err_msg': '包名不匹配',
              },
              _ => throw StateError(endpoint),
            };
            handler.resolve(
              Response(
                requestOptions: request,
                data: {
                  'errno': endpoint == 'upd'
                      ? const [0, 800002, 911001, 0, 0, 0][attempts]
                      : 0,
                  'data': data,
                },
              ),
            );
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      Future<StoreReviewUpload> stage() => oppo.upload(
        store: ReviewStore.oppo,
        credentials: creds,
        apk: apk,
        releaseScope: scope,
      );
      await stage();
      final restarted = StoreReviewService(http: http, recordsDirectory: temp);
      final entry = (await restarted.uploadHistory(
        ReviewStore.oppo,
        creds,
      )).single;
      expect(entry.reference, isNotNull);
      expect(
        restarted.restoreUpload(
          ReviewStore.oppo,
          ['id', 'wrong'],
          apk,
          scope,
          entry,
        ),
        isNull,
      );
      final staged = restarted.restoreUpload(
        ReviewStore.oppo,
        creds,
        apk,
        scope,
        entry,
      )!;
      noAge = true;
      await expectLater(
        submit(staged),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'missing',
            contains('age_level'),
          ),
        ),
      );
      noAge = false;
      noProof = true;
      await expectLater(
        submit(staged),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'missing',
            contains('copyright_url'),
          ),
        ),
      );
      staged.setOppoProof('invalid.pdf');
      await expectLater(submit(staged), throwsA(isA<StoreReviewException>()));
      expect(attempts, 0);
      staged.setOppoProof('');
      noProof = false;
      await expectLater(
        oppo.submit(upload: staged, notes: notes, onProgress: (_) {}),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'message',
            allOf(contains('测试说明不能为空'), contains('800002'), contains('123')),
          ),
        ),
      );
      expect((await oppo.recordFor(scope, apk.versionName))!.channels.keys, [
        'vivo',
      ]);
      noProof = true;
      staged.setOppoProof('assets/images/app_logo.png');
      await expectLater(
        oppo.submit(upload: staged, notes: notes, onProgress: (_) {}),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('版权证书无效'),
              contains('911001'),
              contains('456'),
              contains('未传电子证书'),
              contains('版权证明 PNG'),
              isNot(contains('example.org')),
            ),
          ),
        ),
      );
      expect((await oppo.recordFor(scope, apk.versionName))!.channels.keys, [
        'vivo',
      ]);
      await oppo.submit(upload: staged, notes: '修改后的更新描述', onProgress: (_) {});
      expect(staged.matchesCredentials(creds), isTrue);
      final updated = (await oppo.recordFor(scope, apk.versionName))!;
      expect(updated.notes, '修改后的更新描述');
      expect(updated.channels.keys, containsAll(['vivo', 'oppo']));
      expect(attempts, 3);
      expect(await oppo.uploadHistory(ReviewStore.oppo, creds), hasLength(1));
      expect(photoUploads, canCompress ? 3 : 0);
      expect(proofUploads, 2);
      expect(taskCalls, 2);
      expect(
        (await oppo.recordFor(scope, apk.versionName))!.channels['oppo']!.state,
        '已提交',
      );
      taskFailure = true;
      await expectLater(
        submit(staged),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'task',
            contains('包名不匹配'),
          ),
        ),
      );
      expect(
        (await oppo.recordFor(scope, apk.versionName))!.channels['oppo']!.state,
        '发布处理失败',
      );
      expect(attempts, 4);
      taskFailure = false;
      taskPending = true;
      await submit(staged);
      expect(staged.oppoTask?.reviewState, StoreReviewState.processing);
      expect(
        (await oppo.recordFor(scope, apk.versionName))!.channels['oppo']!.state,
        '发布处理中',
      );
      taskPending = false;
      final task = await oppo.refreshOppoTask(
        creds,
        apk.packageName,
        apk.versionCode,
      );
      expect(task.reviewState, StoreReviewState.processed);
      expect(attempts, 5);
    },
  );

  test(
    'OPPO reports the exact token validation problem before querying versions',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      var calls = 0;
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            calls++;
            expect(request.uri.path, '/developer/v1/token');
            expect(request.queryParameters, {
              'client_id': creds[0],
              'client_secret': creds[1],
            });
            handler.resolve(
              Response(
                requestOptions: request,
                data: {
                  'errno': 800002,
                  'data': {'message': 'Client Id应该包含19个字符。', 'logid': 123456},
                },
              ),
            );
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      await expectLater(
        oppo.query(
          ReviewStore.oppo,
          creds,
          apk.packageName,
          kind: StoreVersionKind.online,
        ),
        throwsA(
          isA<StoreReviewException>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('获取访问令牌失败'),
              contains('800002'),
              contains('19 个字符'),
              contains('123456'),
            ),
          ),
        ),
      );
      expect(calls, 1);
    },
  );

  test(
    'OPPO distinguishes a version lookup failure from a token failure with the same code',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            if (request.uri.path.endsWith('/app/info')) {
              expect(request.queryParameters['pkg_name'], apk.packageName);
              expect(request.queryParameters['access_token'], 'test-token');
            }
            final data = switch (request.uri.path) {
              '/developer/v1/token' => {
                'errno': 0,
                'data': {'access_token': 'test-token'},
              },
              '/resource/v1/app/info' => {
                'errno': 800002,
                'data': {'message': '包名不能为空'},
              },
              _ => throw StateError('Unexpected OPPO request'),
            };
            handler.resolve(Response(requestOptions: request, data: data));
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      await expectLater(
        oppo.query(
          ReviewStore.oppo,
          creds,
          apk.packageName,
          kind: StoreVersionKind.online,
        ),
        throwsA(
          isA<StoreReviewException>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('未识别包名'),
              contains(apk.packageName),
              contains('800002'),
              isNot(contains('令牌')),
            ),
          ),
        ),
      );
    },
  );

  test(
    'vivo 10018 reports the denied endpoint without displaying the response body',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            expect(request.data['method'], 'app.query.details');
            handler.resolve(
              Response(
                requestOptions: request,
                data: {'code': 10018, 'msg': 'sensitive response body'},
              ),
            );
          },
        ),
      );
      final vivo = StoreReviewService(http: http, recordsDirectory: temp);
      await expectLater(
        vivo.query(
          ReviewStore.vivo,
          creds,
          apk.packageName,
          kind: StoreVersionKind.online,
        ),
        throwsA(
          isA<StoreReviewException>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('禁止访问'),
              contains('10018'),
              contains('app.query.details'),
              contains('API 传包服务'),
              isNot(contains('sensitive response body')),
            ),
          ),
        ),
      );
    },
  );

  test('groups channel APKs by version and excludes debug builds', () async {
    final versions = await StoreReviewArtifacts(
      _Artifacts(),
      _ApkReader(),
    ).scan(scope);
    expect(versions['1.2.0']!.keys, [
      ReviewStore.huawei,
      ReviewStore.honor,
      ReviewStore.oppo,
    ]);
    expect(versions['1.1.0']![ReviewStore.vivo]?.name, 'app-vivo-release.apk');
  });

  test(
    'passes the shared description to the channel and stores the receipt',
    () async {
      final staged = await upload();
      await submit(staged);
      expect(api.notes, notes);
      final record = (await service.recordFor(scope, apk.versionName))!;
      expect(record.notes, notes);
      expect(record.channels['vivo']?.fingerprint, apk.fingerprint);
      expect(record.channels['vivo']?.state, '已提交');
      await submit(staged, description: '另一份描述测试');
      expect(
        api.calls.where((call) => call == 'app.sync.update.app'),
        hasLength(2),
      );
    },
  );

  test(
    'OPPO rechecks remembered live builds and requests the selected review code',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      final requests = <String?>[];
      var online = true;
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final token = request.uri.pathSegments.last == 'token';
            final code = request.queryParameters['version_code']?.toString();
            if (!token) requests.add(code);
            handler.resolve(
              Response(
                requestOptions: request,
                data: {
                  'errno': 0,
                  'data': token
                      ? {'access_token': 'mock-token'}
                      : {
                          'version_code': code ?? '140',
                          'audit_status': code == '136'
                              ? (online ? '111' : '222')
                              : '444',
                        },
                },
              ),
            );
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      Future<StoreVersionStatus> query(StoreVersionKind kind, [int? code]) =>
          oppo.query(
            ReviewStore.oppo,
            creds,
            apk.packageName,
            kind: kind,
            versionCode: code,
          );
      expect((await query(StoreVersionKind.online, 136)).code, 136);
      expect((await query(StoreVersionKind.online)).code, 136);
      expect((await query(StoreVersionKind.review, 139)).code, 139);
      expect(requests, [null, '136', null, '136', null, '139']);
      online = false;
      expect((await query(StoreVersionKind.online)).code, isNull);
    },
  );

  test(
    'OPPO normalizes review results and keeps transfer details separate',
    () async {
      final http = Dio();
      addTearDown(() => http.close(force: true));
      Object audit = 1;
      String? label;
      http.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            final data = switch (request.uri.pathSegments.last) {
              'token' => {'access_token': 'test-token'},
              'info' => {
                'version_code': audit == 111 ? 11 : 12,
                'audit_status': audit,
                'audit_status_name': label,
              },
              'task-state' => {'task_state': 2},
              _ => throw StateError('Unexpected OPPO upload'),
            };
            handler.resolve(
              Response(
                requestOptions: request,
                data: {'errno': 0, 'data': data},
              ),
            );
          },
        ),
      );
      final oppo = StoreReviewService(http: http, recordsDirectory: temp);
      Future<StoreVersionStatus> review() => oppo.query(
        ReviewStore.oppo,
        creds,
        apk.packageName,
        kind: StoreVersionKind.review,
        versionCode: apk.versionCode,
      );
      await expectLater(
        oppo.upload(
          store: ReviewStore.oppo,
          credentials: creds,
          apk: apk,
          releaseScope: scope,
        ),
        throwsA(isA<StoreReviewInProgress>()),
      );
      for (final entry in {
        '00': '审核中',
        '0': '草稿',
        '4': '审核中',
        '-11': '审核未通过',
        '3': '审核未通过',
        '5': '审核未通过',
        '2': '审核通过',
        '6': '审核通过',
        '11': '审核通过',
        '7': '审核通过，待上架',
        '22': '已冻结',
        '222': '已下架',
        '-22': '报备提交成功',
      }.entries) {
        audit = entry.key;
        expect((await review()).label, entry.value);
      }
      audit = 444;
      label = '审核不通过';
      expect((await review()).label, '审核未通过');
      audit = 999;
      label = '平台未说明';
      expect((await review()).reviewState, StoreReviewState.unknown);
      audit = 111;
      final task = await review();
      expect(task.label, '发布处理成功');
      expect(task.detail, contains('传包处理成功'));
    },
  );

  test('vivo online lookup stays independent of the review and 11010', () async {
    const profile = [...creds, '', '', '', 'shop-account', 'shop-secret'];
    final http = Dio();
    addTearDown(() => http.close(force: true));
    final client = StoreReviewService(http: http, recordsDirectory: temp);
    var detailsBusy = false;
    http.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final fields = request.data as Map;
          if (request.uri.path.endsWith('get-online-version')) {
            expect(
              request.uri.toString(),
              'https://developer-api.vivo.com.cn/gateway/developer/app/publish/v1/get-online-version',
            );
            expect(request.method, 'POST');
            expect(request.contentType, Headers.jsonContentType);
            expect(fields['account'], 'shop-account');
            expect(fields['timestamp'], isA<int>());
            expect(fields['bizParam'], {'packageName': apk.packageName});
            final canonical =
                'account=shop-account&bizParam={"packageName":"com.example.app"}&timestamp=${fields["timestamp"]}';
            expect(
              fields['sign'],
              Hmac(
                sha256,
                utf8.encode('shop-secret'),
              ).convert(utf8.encode(canonical)).toString(),
            );
            expect(
              fields.keys,
              unorderedEquals(['account', 'timestamp', 'bizParam', 'sign']),
            );
            handler.resolve(
              Response(
                requestOptions: request,
                data: {
                  'code': 0,
                  'data': {
                    'packageName': apk.packageName,
                    'versionCode': '136',
                    'versionName': '1.3.6',
                  },
                },
              ),
            );
            return;
          }
          expect(fields['method'], 'app.query.details');
          expect(fields['access_key'], 'id');
          handler.resolve(
            Response(
              requestOptions: request,
              data: detailsBusy
                  ? {'code': 0, 'subCode': '11010'}
                  : {
                      'code': 0,
                      'data': {
                        'status': 2,
                        'saleStatus': 1,
                        'versionCode': 140,
                        'versionName': '1.4.0',
                      },
                    },
            ),
          );
        },
      ),
    );
    final pair = await Future.wait([
      for (final kind in StoreVersionKind.values)
        client.query(ReviewStore.vivo, profile, apk.packageName, kind: kind),
    ]);
    expect((pair.first.code, pair.first.name), (136, '1.3.6'));
    expect((pair.last.code, pair.last.reviewing), (140, true));
    detailsBusy = true;
    final online = await client.query(
      ReviewStore.vivo,
      profile,
      apk.packageName,
      kind: StoreVersionKind.online,
    );
    expect(online.code, 136);
    final oldProfile = await client.query(
      ReviewStore.vivo,
      creds,
      apk.packageName,
      kind: StoreVersionKind.online,
    );
    expect(oldProfile.code, isNull);
    expect(oldProfile.label, '平台处理中');
  });

  test('status can be refreshed independently of submission', () async {
    final status = await service.query(
      ReviewStore.vivo,
      creds,
      apk.packageName,
      kind: StoreVersionKind.online,
    );
    expect(status.label, '已上架');
    expect(status.code, 6);
    expect(api.calls, ['app.query.details']);
  });

  test(
    'vivo maps audit and sale separately, sharing only concurrent lookups',
    () async {
      Future<StoreVersionStatus> query(StoreVersionKind kind) =>
          service.query(ReviewStore.vivo, creds, apk.packageName, kind: kind);
      for (final (status, sale, expected) in [
        (1, 1, StoreReviewState.draft),
        (2, 1, StoreReviewState.reviewing),
        (3, 0, StoreReviewState.pendingRelease),
        (3, 1, StoreReviewState.none),
        (3, 2, StoreReviewState.offline),
        (4, 1, StoreReviewState.rejected),
        (5, 1, StoreReviewState.withdrawn),
        (0, 1, StoreReviewState.unknown),
      ]) {
        api.status = status;
        api.sale = sale;
        api.reason = '请补充审核材料';
        api.calls.clear();
        final tiles = await Future.wait(StoreVersionKind.values.map(query));
        expect(api.calls, ['app.query.details']);
        expect(tiles.first.code, status == 3 && sale == 1 ? 6 : null);
        expect(tiles.last.reviewState, expected);
        expect(tiles.last.detail, status == 4 ? api.reason : null);
      }
    },
  );

  test(
    'vivo checks both response codes at every step and allows explicit retry',
    () async {
      for (final (method, error) in [
        ('app.query.details', '11001'),
        ('app.upload.apk.app', '15009'),
      ]) {
        api.overrides[method] = {'code': 0, 'subCode': error, 'msg': 'secret'};
        await expectLater(
          upload(),
          throwsA(
            isA<StoreReviewException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains(error),
                contains(method),
                isNot(contains('secret')),
              ),
            ),
          ),
        );
        expect(await service.uploadHistory(ReviewStore.vivo, creds), isEmpty);
        api.overrides.clear();
      }
      final staged = await upload();
      api.overrides['app.sync.update.app'] = {'code': '0', 'subCode': 20016};
      await expectLater(
        submit(staged),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'message',
            contains('20016'),
          ),
        ),
      );
      expect(await service.recordFor(scope, apk.versionName), isNull);
      final entry = (await service.uploadHistory(
        ReviewStore.vivo,
        creds,
      )).single;
      final restored = service.selectUploaded(
        ReviewStore.vivo,
        creds,
        scope,
        entry: entry,
      );
      api.overrides.clear();
      api.calls.clear();
      await submit(restored!);
      expect(api.calls, ['app.query.details', 'app.sync.update.app']);
      expect(api.requests.last['compatibleDevice'], '2');
      expect(api.requests.last['apk'], 'fake-upload');
      api.overrides['app.sync.update.app'] = {'code': 0, 'subCode': '22005'};
      await expectLater(
        submit(restored, description: '新的说明'),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'error',
            contains('版权证明'),
          ),
        ),
      );
      final saved = await service.recordFor(scope, apk.versionName);
      expect(saved!.notes, notes);
      expect(saved.channels['vivo']?.state, '已提交');
    },
  );

  test(
    'vivo rejects inconsistent upload receipts before saving the serial',
    () async {
      for (final conflict in [
        {'packageName': 'com.example.other'},
        {'fileMd5': 'not-the-apk'},
        {'versionCode': 13},
      ]) {
        api.overrides['app.upload.apk.app'] = {
          'code': 0,
          'data': {'serialnumber': 'wrong', ...conflict},
        };
        await expectLater(upload(), throwsA(isA<StoreReviewException>()));
      }
      expect(await service.uploadHistory(ReviewStore.vivo, creds), isEmpty);
      expect(api.calls, isNot(contains('app.sync.update.app')));
    },
  );

  test(
    'vivo sends one selected attachment serial only on submission',
    () async {
      api.device = null;
      final staged = await upload();
      await expectLater(
        submit(staged),
        throwsA(
          isA<StoreReviewException>().having(
            (e) => e.message,
            'message',
            contains('兼容设备'),
          ),
        ),
      );
      expect(await service.recordFor(scope, apk.versionName), isNull);
      const account = '[{"testAccount":"demo","testPassword":"example"}]';
      final pdf = await File(
        '${temp.path}/sample.pdf',
      ).writeAsString('%PDF-1.7');
      for (final (path, method, key, serial) in [
        (
          'assets/images/app_logo.png',
          'app.upload.copyright',
          'copyrightList',
          'image-serial',
        ),
        (pdf.path, 'app.upload.ecopyright', 'ecopyright', 'pdf-serial'),
      ]) {
        final settings = [...creds, '3', path, account];
        expect(staged.matchesCredentials(settings), isTrue);
        expect(staged.matchesCredentials(['other', 'secret']), isFalse);
        staged.applySubmissionSettings(settings);
        api.calls.clear();
        await submit(staged);
        expect(api.calls, [method, 'app.sync.update.app']);
        final fields = api.requests.last;
        expect(fields['apk'], 'fake-upload');
        expect(fields['compatibleDevice'], '3');
        expect(fields['testAccount'], account);
        expect(fields[key], serial);
        expect(
          fields,
          isNot(contains(key == 'ecopyright' ? 'copyrightList' : 'ecopyright')),
        );
        expect(jsonEncode(fields), isNot(contains(path)));
      }
      expect(
        await service.uploadHistory(ReviewStore.vivo, creds),
        hasLength(1),
      );
    },
  );

  test('refuses an APK at or below the current version', () async {
    api.onlineVersion = 12;
    await expectLater(upload(), throwsA(isA<StoreReviewException>()));
    expect(api.calls, ['app.query.details']);
    expect(await service.recordFor(scope, apk.versionName), isNull);
  });

  test(
    'same build can be submitted after rejection using the selected upload',
    () async {
      await submit(await upload());
      api.status = 4;
      api.onlineVersion = apk.versionCode;
      final replacement = await upload();
      expect(
        replacement.reviewAtUpload?.reviewState,
        StoreReviewState.rejected,
      );
      await submit(replacement);
      expect(api.calls.where((c) => c == 'app.sync.update.app'), hasLength(2));
    },
  );

  test('only active review blocks reupload of a non-live build', () async {
    api.onlineVersion = apk.versionCode;
    api.status = 2;
    await expectLater(upload(), throwsA(isA<StoreReviewInProgress>()));
    expect(api.calls, isNot(contains('app.upload.apk.app')));
    for (final state in [0, 1, 4, 5, 99]) {
      api.status = state;
      await upload();
    }
    expect(api.calls.where((c) => c == 'app.upload.apk.app'), hasLength(5));
  });

  test('a timeout does not lock a subsequent explicit submission', () async {
    api.failSubmission = true;
    final staged = await upload();
    await expectLater(submit(staged), throwsA(isA<StoreReviewException>()));
    final record = (await service.recordFor(scope, apk.versionName))!;
    expect(record.channels['vivo']?.state, '提交结果待确认');
    api.failSubmission = false;
    for (final releaseScope in [scope, 'apk:com.example.app']) {
      final retry = await upload(releaseScope: releaseScope);
      await submit(retry);
    }
    expect(api.calls.where((c) => c == 'app.upload.apk.app'), hasLength(3));
    expect(api.calls.where((c) => c == 'app.sync.update.app'), hasLength(3));
  });
}
