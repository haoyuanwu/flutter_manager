import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_manager/src/presentation/mcp_operations.dart';

void main() {
  test(
    'queries can run during mutations without evicting active jobs',
    () async {
      final jobs = McpOperations();
      final gate = Completer<Map<String, dynamic>>();
      final first =
          jobs.start('build', '/demo', () => gate.future)['operationId']
              as String;
      for (var i = 0; i < 99; i++) {
        jobs.start(
          'dependencies',
          '/other',
          () async => {'index': i},
          readOnly: true,
        );
      }
      expect(
        () => jobs.start('overflow', null, () async => {}, readOnly: true),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      final query = jobs.start(
        'parse_log',
        null,
        () async => {},
        readOnly: true,
      );
      expect(query['readOnly'], isTrue);
      expect(jobs.get(first)['status'], 'running');
      expect(jobs.list(), hasLength(100));
      expect(jobs.busy, isTrue);
      gate.complete({});
      await Future<void>.delayed(Duration.zero);
      expect(jobs.get(first)['status'], 'success');
      expect(jobs.busy, isFalse);
    },
  );

  test(
    'cancellation is bound to one upload, including the file receipt phase',
    () async {
      final jobs = McpOperations();
      final gate = Completer<Map<String, dynamic>>();
      final id =
          jobs.start('upload_local_apk', null, () => gate.future)['operationId']
              as String;
      var requests = 0;
      jobs.bindUpload(() {
        requests++;
        return true;
      });
      expect(() => jobs.cancelUpload('wrong'), throwsStateError);
      expect(jobs.cancelUpload(id), isTrue);
      expect(() => jobs.cancelUpload(id), throwsStateError);
      expect(requests, 1);
      gate.complete({});
      await Future<void>.delayed(Duration.zero);
      expect(jobs.get(id)['status'], 'cancelled');
      expect(jobs.get(id)['fileSent'], isTrue);
      final other = jobs.start('settings', null, () async => {});
      expect(
        () => jobs.cancelUpload(other['operationId'] as String),
        throwsStateError,
      );
      expect(() => jobs.cancelUpload(id), throwsStateError);
      expect(requests, 1);
    },
  );

  test('structured failures preserve per-file results', () async {
    final jobs = McpOperations();
    final id =
        jobs.start(
              'sign_apks',
              null,
              () async => {
                'success': false,
                'error': 'one failed',
                'files': [true, false],
              },
            )['operationId']
            as String;
    await Future<void>.delayed(Duration.zero);
    expect(jobs.get(id)['status'], 'failed');
    expect(jobs.get(id)['error'], 'one failed');
    expect(jobs.get(id)['result']['files'], [true, false]);
  });

  test(
    'operation acceptance is separate from completion and mutation is single-flight',
    () async {
      final jobs = McpOperations();
      final gate = Completer<Map<String, dynamic>>();
      final accepted = jobs.start('upload', '/a', () => gate.future);
      expect(accepted['status'], 'running');
      expect(
        () => jobs.start('upload', '/b', () async => {}),
        throwsStateError,
      );
      gate.complete({'downloadUrl': 'https://example.com/app'});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final complete = jobs.get(accepted['operationId'] as String);
      expect(complete['status'], 'success');
      expect(
        (complete['result'] as Map)['downloadUrl'],
        'https://example.com/app',
      );
      expect(jobs.busy, isFalse);
      expect(accepted['status'], 'running');
    },
  );
  test('stopped build is cancelled rather than reported as success', () async {
    final jobs = McpOperations();
    final gate = Completer<Map<String, dynamic>>();
    final accepted = jobs.start('build', '/a', () => gate.future);
    jobs.requestCancellation('build', '/b');
    expect(
      jobs.get(accepted['operationId'] as String)['cancelRequested'],
      isNull,
    );
    jobs.requestCancellation('build', '/a');
    gate.complete({'stopped': true});
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(jobs.get(accepted['operationId'] as String)['status'], 'cancelled');
  });
  test('failures are retained, redacted and release the lock', () async {
    final jobs = McpOperations();
    final accepted = jobs.start(
      'upload',
      '/a',
      () async => throw StateError('secret'),
      describeError: (_) => 'safe failure',
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final job = jobs.get(accepted['operationId'] as String);
    expect(job['status'], 'failed');
    expect(job['error'], 'safe failure');
    expect(jobs.busy, isFalse);
    expect(() => jobs.get('missing'), throwsArgumentError);
  });
}
