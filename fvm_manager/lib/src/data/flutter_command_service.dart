import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'fvm_service.dart';
import 'process_runner.dart';

/// 按控制台标签（会话/任务 ID）隔离日志，避免不同命令互相干扰。
class ProjectCommandLogBuffer {
  static const maxLogLength = 128 * 1024;
  static const _tailLength = 2000;
  final Map<String, String> _logs = {};

  String logFor(String tabId) => _logs[tabId] ?? '';

  /// 返回是否淘汰了旧日志，以便增量读取方刷新偏移量。
  bool append(String tabId, String output) {
    final previous = logFor(tabId);
    final overflow = previous.length + output.length - maxLogLength;
    if (output.length >= maxLogLength) {
      _logs[tabId] = _suffix(output, output.length - maxLogLength);
    } else {
      _logs[tabId] = overflow > 0
          ? '${_suffix(previous, overflow)}$output'
          : '$previous$output';
    }
    return overflow > 0;
  }

  String tailFor(String tabId) {
    final log = logFor(tabId);
    return log.length <= _tailLength
        ? log
        : _suffix(log, log.length - _tailLength);
  }

  void clear(String tabId) => _logs.remove(tabId);

  void remove(String tabId) => clear(tabId);

  String _suffix(String text, int start) {
    // 避免截断 UTF-16 代理对后把半个字符发给独立窗口。
    final first = text.codeUnitAt(start);
    return text.substring(
      first >= 0xdc00 && first <= 0xdfff ? start + 1 : start,
    );
  }

  /// 合并某项目下全部标签日志（MCP 兼容用）。
  String logForProject(String projectPath, Iterable<String> tabIds) {
    final buffer = StringBuffer();
    for (final id in tabIds) {
      final log = logFor(id);
      if (log.isEmpty) continue;
      if (buffer.isNotEmpty) buffer.writeln('\n${'─' * 48}\n');
      buffer.write(log);
    }
    return buffer.toString();
  }
}

class FlutterCommandService {
  FlutterCommandService(this._fvmService, this._processRunner);

  final FvmService _fvmService;
  final ProcessRunner _processRunner;

  bool isRunning(String taskId) => _processRunner.isRunning(taskId);

  Future<int> run({
    required String taskId,
    required String projectPath,
    required List<String> arguments,
    required void Function(String output) onOutput,
  }) async {
    if (isRunning(taskId)) throw Exception('该任务已在运行');
    final process = await _processRunner.startManaged(
      taskId: taskId,
      starter: () => _fvmService.startFlutterCommand(
        projectPath: projectPath,
        arguments: arguments,
      ),
    );
    onOutput(
      r'$ flutter '
      '${arguments.join(' ')}\n\n',
    );
    return _readOutputUntilExit(process, onOutput);
  }

  Future<int> runDart({
    required String taskId,
    required String projectPath,
    required List<String> arguments,
    required void Function(String output) onOutput,
  }) async {
    if (isRunning(taskId)) throw Exception('该任务已在运行');
    final process = await _processRunner.startManaged(
      taskId: taskId,
      starter: () => _fvmService.startDartCommand(
        projectPath: projectPath,
        arguments: arguments,
      ),
    );
    onOutput(
      r'$ dart '
      '${arguments.join(' ')}\n\n',
    );
    return _readOutputUntilExit(process, onOutput);
  }

  Future<int> runExternal({
    required String taskId,
    required String executable,
    required String workingDirectory,
    required List<String> arguments,
    List<String>? displayArguments,
    Map<String, String>? environment,
    bool? runInShell,
    required void Function(String output) onOutput,
  }) async {
    if (isRunning(taskId)) throw Exception('该任务已在运行');
    final process = await _processRunner.start(
      taskId: taskId,
      executable: executable,
      arguments: arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      runInShell: runInShell ?? Platform.isWindows,
    );
    onOutput(
      r'$ '
      '$executable ${(displayArguments ?? arguments).join(' ')}\n\n',
    );
    return _readOutputUntilExit(process, onOutput);
  }

  Future<int> _readOutputUntilExit(
    Process process,
    void Function(String) onOutput,
  ) async {
    const decoder = Utf8Decoder(allowMalformed: true);
    final stdout = process.stdout.transform(decoder).listen(onOutput);
    final stderr = process.stderr.transform(decoder).listen(onOutput);
    (Object, StackTrace)? outputError;
    final drained =
        Future.wait([
          stdout.asFuture<void>(),
          stderr.asFuture<void>(),
        ]).then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            outputError = (error, stack);
          },
        );
    try {
      final exitCode = await process.exitCode;
      // 子进程可能继承管道。保留末尾输出，也避免退出后永久持有订阅。
      try {
        await drained.timeout(const Duration(seconds: 1));
      } on TimeoutException {
        // 命令已退出，取消仍未关闭的输出流。
      }
      if (outputError case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
      return exitCode;
    } finally {
      await Future.wait([stdout.cancel(), stderr.cancel()]);
    }
  }

  Future<void> stop(String taskId, {bool gracefulFlutterRun = false}) async {
    await _processRunner.stop(
      taskId,
      gracefulStop: gracefulFlutterRun ? _quitFlutterRun : null,
    );
  }

  Future<bool> _quitFlutterRun(Process process) async {
    try {
      process.stdin.writeln('q');
      await process.stdin.flush();
      await process.exitCode.timeout(const Duration(seconds: 5));
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> hotReload(String taskId) => _sendRuntimeCommand(taskId, 'r');

  Future<void> hotRestart(String taskId) => _sendRuntimeCommand(taskId, 'R');

  Future<void> _sendRuntimeCommand(String taskId, String command) async {
    final process = _processRunner.processFor(taskId);
    if (process == null) throw Exception('Flutter Run 当前未运行');
    process.stdin.writeln(command);
    await process.stdin.flush();
  }
}
