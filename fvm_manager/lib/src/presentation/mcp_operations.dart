import 'dart:async';

/// Keep a single mutation in flight. Slow queries must not change UI selection,
/// interfere with a build, or evict running jobs from the bounded history.
class McpOperations {
  final _jobs = <String, Map<String, dynamic>>{};
  final _session = DateTime.now().microsecondsSinceEpoch;
  int _sequence = 0;
  String? _mutationId;
  bool get busy => _mutationId != null;
  bool Function()? _cancelUpload;

  Map<String, dynamic> start(
    String action,
    String? projectPath,
    Future<Map<String, dynamic>> Function() run, {
    String Function(Object)? describeError,
    bool readOnly = false,
  }) {
    if (busy && !readOnly) throw StateError('已有 MCP 操作进行中，请等待完成后再提交');
    if (_jobs.length >= 100) {
      final finished = _jobs.entries
          .where((entry) => entry.value['status'] != 'running')
          .firstOrNull;
      if (finished == null) throw StateError('进行中的查询过多，请稍后再试');
      _jobs.remove(finished.key);
    }
    final id = 'mcp-$_session-${++_sequence}';
    if (!readOnly) _mutationId = id;
    final job = <String, dynamic>{
      'operationId': id,
      'action': action,
      'projectPath': projectPath,
      'readOnly': readOnly,
      'status': 'running',
      'startedAt': DateTime.now().toIso8601String(),
    };
    _jobs[id] = job;
    unawaited(
      Future<void>(() async {
        try {
          final result = await run();
          job['result'] = result;
          if (job['cancelRequested'] == true) {
            job['status'] = 'cancelled';
          } else if (result['success'] == false) {
            job['status'] = 'failed';
            job['error'] = result['error'] ?? '操作未完成';
          } else {
            job['status'] = 'success';
          }
        } on Object catch (error) {
          job['status'] = job['cancelRequested'] == true
              ? 'cancelled'
              : 'failed';
          job['error'] = describeError?.call(error) ?? error.toString();
        } finally {
          job['finishedAt'] = DateTime.now().toIso8601String();
          if (_mutationId == id) {
            _mutationId = null;
            _cancelUpload = null;
          }
        }
      }),
    );
    return {'accepted': true, ...job};
  }

  void requestCancellation(String action, String? projectPath) {
    final job = _jobs[_mutationId];
    if (job != null &&
        job['action'] == action &&
        (projectPath == null || job['projectPath'] == projectPath)) {
      job['cancelRequested'] = true;
    }
  }

  /// The callback captures the exact transfer instance. The UI may have
  /// cancelled and started a different upload on the same channel in between.
  void bindUpload(bool Function() cancel) => _cancelUpload = cancel;

  bool cancelUpload(String id) {
    final job = _jobs[id];
    if (id != _mutationId ||
        job == null ||
        job['cancelRequested'] == true ||
        _cancelUpload == null) {
      throw StateError('该操作没有可以取消的上传任务');
    }
    final sent = _cancelUpload!();
    job['cancelRequested'] = true;
    job['fileSent'] = sent;
    return sent;
  }

  Map<String, dynamic> get(String id) {
    final job = _jobs[id];
    if (job == null) throw ArgumentError('未知操作 ID：$id');
    return Map.of(job);
  }

  List<Map<String, dynamic>> list() =>
      _jobs.values.map(Map<String, dynamic>.of).toList();
}

const mcpBackgroundQueries = {
  'dependencies',
  'signing_info',
  'parse_log',
  'inspect_artifact',
  'scan_store_artifacts',
  'query_store_versions',
  'list_store_drafts',
  'get_oppo_task',
};

const mcpMutationCommands = {
  'build',
  'configure_project',
  'package_macos',
  'package_windows',
  'upload_pgyer',
  'upload_fir',
  'upload_local_apk',
  'upload_bugly',
  'sign_apk',
  'sign_apks',
  'install_apk',
  'project_action',
  'sdk_action',
  'environment_action',
  'file_action',
  'console_action',
  'create_project',
  'settings',
  'open_store_website',
  'distribution_action',
  'export_mcp_bundle',
};
