import 'dart:io';

import 'package:dio/dio.dart';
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

class _VivoApi {
  final Dio dio = Dio();
  final calls = <String>[];
  String? notes;
  var failSubmission = false;
  var onlineVersion = 6;

  _VivoApi() {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final raw = request.data;
          final fields = raw is FormData
              ? Map.fromEntries(raw.fields)
              : Map<String, dynamic>.from(raw as Map);
          final method = fields['method'] as String;
          expect(fields['sign'], matches(RegExp(r'^[0-9a-f]{64}$')));
          calls.add(method);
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
              data: {
                'code': 0,
                'data': switch (method) {
                  'app.query.details' => {
                    'status': 3,
                    'saleStatus': 1,
                    'versionCode': onlineVersion,
                  },
                  'app.upload.apk.app' => {'serialnumber': 'fake-upload'},
                  'app.sync.update.app' => {'task_id': 'fake-review'},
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

  test('upload only prepares the remote package and does not submit', () async {
    final staged = await upload();
    expect(api.calls, ['app.query.details', 'app.upload.apk.app']);
    expect(await service.recordFor(scope, apk.versionName), isNull);
    await submit(staged);
    expect(api.calls, [
      'app.query.details',
      'app.upload.apk.app',
      'app.query.details',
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
                },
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
      await huawei.submit(upload: staged, notes: notes, onProgress: (_) {});
      expect(requests.last, 'app-submit');
      expect(requests.where((item) => item == 'app-file-info'), hasLength(1));
    },
  );

  test('Honor upload binds the APK before a separate review request', () async {
    final http = Dio();
    addTearDown(() => http.close(force: true));
    final endpointHistory = <String>[];
    var linked = false;
    const appId = '10002';
    http.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final endpoint = request.uri.pathSegments.last;
          endpointHistory.add(endpoint);
          if (endpoint == 'update-file-info') {
            expect(request.queryParameters['appId'], appId);
            expect(request.data, {
              'bindingFileList': [
                {'objectId': 123},
              ],
            });
            linked = true;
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
                'auditResult': linked ? 4 : 1,
                'versionCode': linked ? apk.versionCode : 11,
              },
            },
            'get-app-detail' => {
              'code': 0,
              'data': {
                'releaseInfo': {'versionCode': 11},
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

    final honor = StoreReviewService(http: http, recordsDirectory: temp);
    final staged = await honor.upload(
      store: ReviewStore.honor,
      credentials: creds,
      apk: apk,
      releaseScope: scope,
    );
    expect(endpointHistory, [
      'token',
      'get-app-id',
      'get-app-current-release',
      'get-file-upload-url',
      'upload-apk',
      'update-file-info',
    ]);
    expect(await honor.recordFor(scope, apk.versionName), isNull);

    await honor.submit(upload: staged, notes: notes, onProgress: (_) {});
    expect(endpointHistory.last, 'submit-audit');
    expect(
      endpointHistory.where((name) => name == 'update-file-info'),
      hasLength(1),
    );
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
      await expectLater(
        submit(staged, description: '另一份描述测试'),
        throwsA(isA<StoreReviewException>()),
      );
      expect(
        api.calls.where((call) => call == 'app.sync.update.app'),
        hasLength(1),
      );
    },
  );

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

  test('refuses an APK at or below the current version', () async {
    api.onlineVersion = 12;
    await expectLater(upload(), throwsA(isA<StoreReviewException>()));
    expect(api.calls, ['app.query.details']);
    expect(await service.recordFor(scope, apk.versionName), isNull);
  });

  test(
    'a timed-out review request also blocks duplicate upload in manual mode',
    () async {
      api.failSubmission = true;
      final staged = await upload();
      await expectLater(submit(staged), throwsA(isA<StoreReviewException>()));
      final record = (await service.recordFor(scope, apk.versionName))!;
      expect(record.channels['vivo']?.state, '提交结果待确认');
      await expectLater(
        upload(releaseScope: 'apk:com.example.app'),
        throwsA(isA<StoreReviewException>()),
      );
      expect(
        api.calls.where((call) => call == 'app.upload.apk.app'),
        hasLength(1),
      );
    },
  );
}
