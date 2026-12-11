import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';

class ConsoleWindowService {
  ConsoleWindowService._();

  static final instance = ConsoleWindowService._();

  static const _commandChannel = WindowMethodChannel(
    'fvm_manager/console_commands',
    mode: ChannelMode.unidirectional,
  );

  final Map<String, WindowController> _windows = {};
  final Set<String> _openingWindows = {};
  final Map<String, String> _actionChannelNames = {};
  final Map<String, WindowMethodChannel> _actionChannels = {};
  final Map<String, Map<String, dynamic>> _latestPayloads = {};
  final Map<String, Map<String, dynamic>> _pendingSync = {};
  final Set<String> _syncingProjects = {};
  final Map<String, Completer<void>> _readySignals = {};
  Future<dynamic> Function(MethodCall call)? _mainHandler;
  bool _mainHandlerRegistered = false;
  String _themeMode = 'system';
  set themeMode(String mode) => _themeMode = mode;

  Future<void> syncThemeMode(String mode) async {
    _themeMode = mode;
    for (final payload in _latestPayloads.values) {
      payload['themeMode'] = mode;
    }
    for (final window in _windows.values.toList()) {
      try {
        await window.invokeMethod<void>('themeSync', {'themeMode': mode});
      } on Object {
        // Closed windows do not need appearance updates.
      }
    }
  }

  Future<void> registerMainHandler(
    Future<dynamic> Function(MethodCall call) handler,
  ) async {
    _mainHandler = handler;
    if (_mainHandlerRegistered) return;
    await _commandChannel.setMethodCallHandler(handler);
    _mainHandlerRegistered = true;
  }

  Future<void> openOrFocus({
    required String windowKey,
    required String projectPath,
    required String projectTitle,
    required String commandLog,
    required List<Map<String, String>> tasks,
    required bool showQuickCommands,
    required String consoleMode,
    required String buildTarget,
  }) async {
    if (!_openingWindows.add(windowKey)) return;
    try {
      final actionChannelName = await _actionChannelNameFor(windowKey);
      final payload = _payload(
        windowKey: windowKey,
        projectPath: projectPath,
        projectTitle: projectTitle,
        commandLog: commandLog,
        tasks: tasks,
        showQuickCommands: showQuickCommands,
        consoleMode: consoleMode,
        buildTarget: buildTarget,
        actionChannelName: actionChannelName,
      );
      _latestPayloads[windowKey] = payload;
      final existing = _windows[windowKey];
      if (existing != null) {
        try {
          await existing.show();
          await _syncWhenReady(windowKey, existing);
          return;
        } on Object {
          _windows.remove(windowKey);
        }
      }

      final ready = Completer<void>();
      _readySignals[windowKey] = ready;
      try {
        final window = await WindowController.create(
          WindowConfiguration(
            // 启动参数会被窗口保留，日志由 consoleSync 发送。
            arguments: jsonEncode({...payload, 'commandLog': ''}),
            hiddenAtLaunch: true,
          ),
        );
        if (!identical(_readySignals[windowKey], ready)) {
          await window.hide();
          return;
        }
        _windows[windowKey] = window;
        try {
          await ready.future.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Still show the window if a plugin delays the ready handshake.
        }
        if (!identical(_windows[windowKey], window)) return;
        await window.show();
        await _syncWhenReady(windowKey, window);
      } finally {
        if (identical(_readySignals[windowKey], ready)) {
          _readySignals.remove(windowKey);
        }
      }
    } finally {
      _openingWindows.remove(windowKey);
    }
  }

  Future<void> sync({
    required String windowKey,
    required String projectPath,
    required String projectTitle,
    required String commandLog,
    required List<Map<String, String>> tasks,
    required bool showQuickCommands,
    required String consoleMode,
    required String buildTarget,
  }) async {
    final actionChannelName =
        _latestPayloads[windowKey]?['actionChannelName'] as String?;
    if (actionChannelName == null) return;
    final payload = _payload(
      windowKey: windowKey,
      projectPath: projectPath,
      projectTitle: projectTitle,
      commandLog: commandLog,
      tasks: tasks,
      showQuickCommands: showQuickCommands,
      consoleMode: consoleMode,
      buildTarget: buildTarget,
      actionChannelName: actionChannelName,
    );
    _latestPayloads[windowKey] = payload;
    _pendingSync[windowKey] = payload;
    if (!_syncingProjects.add(windowKey)) return;
    try {
      while (_pendingSync.containsKey(windowKey)) {
        final payload = _pendingSync.remove(windowKey)!;
        final window = _windows[windowKey];
        if (window == null) return;
        try {
          await window
              .invokeMethod<void>('consoleSync', payload)
              .timeout(const Duration(seconds: 2));
        } on Object {
          await _syncWhenReady(windowKey, window);
        }
      }
    } finally {
      _syncingProjects.remove(windowKey);
    }
  }

  bool isTracking(String windowKey) => _latestPayloads.containsKey(windowKey);

  Future<void> _syncWhenReady(String windowKey, WindowController window) async {
    for (var attempt = 0; attempt < 12; attempt++) {
      if (!identical(_windows[windowKey], window)) return;
      final payload = _latestPayloads[windowKey];
      if (payload == null) return;
      try {
        await window
            .invokeMethod<void>('consoleSync', payload)
            .timeout(const Duration(seconds: 2));
        return;
      } on Object {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    // Keep the window tracked if its engine registers late. Discarding the
    // controller here permanently stops live logs in an already visible window.
    // Subsequent output and the ready handshake retry with the latest snapshot.
  }

  Future<void> requestStop(String taskId, {bool waitForExit = false}) =>
      _commandChannel.invokeMethod<void>('stopCommand', {
        'taskId': taskId,
        'waitForExit': waitForExit,
      });

  Future<void> requestStopOn(
    String channelName,
    String taskId, {
    bool waitForExit = false,
  }) => _actionChannel(channelName).invokeMethod<void>('stopCommand', {
    'taskId': taskId,
    'waitForExit': waitForExit,
  });

  Future<void> requestClear(String projectPath, {String? tabId}) =>
      _commandChannel.invokeMethod<void>('clearCommandLog', {
        'projectPath': projectPath,
        'tabId': ?tabId,
      });

  Future<void> requestClearOn(
    String channelName,
    String projectPath, {
    String? tabId,
  }) => _actionChannel(channelName).invokeMethod<void>('clearCommandLog', {
    'projectPath': projectPath,
    'tabId': ?tabId,
  });

  Future<void> close(String windowKey) async {
    final window = _windows.remove(windowKey);
    final latest = _latestPayloads.remove(windowKey);
    final payload = latest == null
        ? null
        : {...latest, 'commandLog': '', 'tasks': const []};
    _pendingSync.remove(windowKey);
    final ready = _readySignals.remove(windowKey);
    if (ready != null && !ready.isCompleted) ready.complete();
    final actionChannelName = _actionChannelNames.remove(windowKey);
    if (actionChannelName != null) {
      final actionChannel = _actionChannels.remove(actionChannelName);
      unawaited(actionChannel?.setMethodCallHandler(null));
    }
    if (window == null) return;
    try {
      await window.hide();
    } on Object {
      // Window may already be closed by the user.
    }
    if (payload == null) return;
    try {
      await window
          .invokeMethod<void>('consoleSync', payload)
          .timeout(const Duration(seconds: 2));
    } on Object {
      // A destroyed window has already released the Dart state.
    }
  }

  Future<void> requestAction(
    String projectPath,
    String action, {
    String? tabId,
  }) => _commandChannel.invokeMethod<void>('runProjectAction', {
    'projectPath': projectPath,
    'action': action,
    'tabId': ?tabId,
  });

  Future<Map<dynamic, dynamic>> requestStartupLock(
    String channelName,
    String projectPath, {
    Map<String, dynamic>? report,
    bool force = false,
  }) async {
    final channel = channelName == 'fvm_manager/console_commands'
        ? _commandChannel
        : _actionChannel(channelName);
    final result = await channel.invokeMethod<dynamic>(
      report == null ? 'inspectStartupLock' : 'stopStartupLock',
      {'projectPath': projectPath, 'report': ?report, 'force': force},
    );
    return result as Map<dynamic, dynamic>;
  }

  Future<void> requestActionOn(
    String channelName,
    String projectPath,
    String action, {
    String? tabId,
  }) => _actionChannel(channelName).invokeMethod<void>('runProjectAction', {
    'projectPath': projectPath,
    'action': action,
    'tabId': ?tabId,
  });

  Future<void> notifyReady(String projectPath, {String? windowId}) =>
      _commandChannel.invokeMethod<void>('consoleReady', {
        'projectPath': projectPath,
        'windowId': ?windowId,
      });

  Future<void> notifyReadyOn(
    String channelName,
    String projectPath, {
    String? windowId,
  }) => _actionChannel(channelName).invokeMethod<void>('consoleReady', {
    'projectPath': projectPath,
    'windowId': ?windowId,
  });

  void markReady(String projectPath, {String? windowId}) {
    // Windows are keyed by console tab, not project path. A project can have
    // several consoles; acknowledge the engine that actually registered.
    for (final entry in _windows.entries.toList()) {
      if (windowId != null
          ? entry.value.windowId != windowId
          : _latestPayloads[entry.key]?['projectPath'] != projectPath) {
        continue;
      }
      final signal = _readySignals[entry.key];
      if (signal != null && !signal.isCompleted) signal.complete();
      unawaited(_syncWhenReady(entry.key, entry.value));
    }
  }

  Future<String> _ensureActionChannel(String windowKey) async {
    final existing = _actionChannelNames[windowKey];
    if (existing != null) return existing;
    final handler = _mainHandler;
    final channelName =
        'fvm_manager/console_commands/${DateTime.now().microsecondsSinceEpoch}';
    _actionChannelNames[windowKey] = channelName;
    if (handler != null) {
      final channel = _actionChannel(channelName);
      await channel.setMethodCallHandler(handler);
    }
    return channelName;
  }

  Future<String> _actionChannelNameFor(String windowKey) {
    if (!Platform.isWindows) {
      return Future.value('fvm_manager/console_commands');
    }
    return _ensureActionChannel(windowKey);
  }

  WindowMethodChannel _actionChannel(String channelName) =>
      _actionChannels.putIfAbsent(
        channelName,
        () =>
            WindowMethodChannel(channelName, mode: ChannelMode.unidirectional),
      );

  Map<String, dynamic> _payload({
    required String windowKey,
    required String projectPath,
    required String projectTitle,
    required String commandLog,
    required List<Map<String, String>> tasks,
    required bool showQuickCommands,
    required String consoleMode,
    required String buildTarget,
    required String actionChannelName,
  }) => {
    'windowType': 'console',
    'tabId': windowKey,
    'themeMode': _themeMode,
    'projectPath': projectPath,
    'projectTitle': projectTitle,
    'commandLog': commandLog,
    'tasks': tasks,
    'showQuickCommands': showQuickCommands,
    'consoleMode': consoleMode,
    'buildTarget': buildTarget,
    'actionChannelName': actionChannelName,
  };
}
