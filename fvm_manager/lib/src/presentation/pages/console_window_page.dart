import 'dart:async';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../confirm_dialog.dart';
import '../console_search.dart';
import '../console_window_service.dart';
import '../../data/flutter_startup_lock_service.dart';
import '../widgets/flutter_startup_lock_button.dart';
import '../theme/app_theme.dart';
import '../theme/theme_controller.dart';
import '../theme/window_appearance.dart';

class ConsoleWindowApp extends ConsumerWidget {
  const ConsoleWindowApp({
    super.key,
    required this.windowId,
    required this.projectTitle,
    this.tabId,
    required this.projectPath,
    required this.initialCommandLog,
    required this.initialTasks,
    required this.initialShowQuickCommands,
    required this.initialConsoleMode,
    required this.initialBuildTarget,
    required this.initialActionChannelName,
  });

  final String windowId;
  final String projectTitle;
  final String? tabId;
  final String projectPath;
  final String initialCommandLog;
  final List<Map<String, String>> initialTasks;
  final bool initialShowQuickCommands;
  final String initialConsoleMode;
  final String initialBuildTarget;
  final String initialActionChannelName;

  @override
  Widget build(BuildContext context, WidgetRef ref) => MaterialApp(
    title: '$projectTitle - 控制台',
    debugShowCheckedModeBanner: false,
    theme: AppTheme.light,
    darkTheme: AppTheme.dark,
    themeMode: ref.watch(appThemeModeProvider),
    builder: (context, child) =>
        WindowAppearance(mode: ref.watch(appThemeModeProvider), child: child!),
    home: ConsoleWindowPage(
      windowId: windowId,
      tabId: tabId,
      projectTitle: projectTitle,
      projectPath: projectPath,
      initialCommandLog: initialCommandLog,
      initialTasks: initialTasks,
      initialShowQuickCommands: initialShowQuickCommands,
      initialConsoleMode: initialConsoleMode,
      initialBuildTarget: initialBuildTarget,
      initialActionChannelName: initialActionChannelName,
      onThemeModeChanged: (mode) =>
          ref.read(appThemeModeProvider.notifier).applyFromHost(mode),
    ),
  );
}

class ConsoleWindowPage extends StatefulWidget {
  const ConsoleWindowPage({
    super.key,
    required this.projectTitle,
    this.tabId,
    required this.projectPath,
    required this.initialCommandLog,
    required this.initialTasks,
    required this.initialShowQuickCommands,
    required this.initialConsoleMode,
    required this.initialBuildTarget,
    required this.initialActionChannelName,
    this.onThemeModeChanged,
    this.windowId,
  });

  final String projectTitle;
  final String? tabId;
  final String projectPath;
  final String initialCommandLog;
  final List<Map<String, String>> initialTasks;
  final bool initialShowQuickCommands;
  final String initialConsoleMode;
  final String initialBuildTarget;
  final String initialActionChannelName;
  final ValueChanged<String>? onThemeModeChanged;
  final String? windowId;

  @override
  State<ConsoleWindowPage> createState() => _ConsoleWindowPageState();
}

class _ConsoleWindowPageState extends State<ConsoleWindowPage> {
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();
  final _searchWorker = ConsoleSearchWorker();
  final _searchFocusNode = FocusNode();
  final _logViewportKey = GlobalKey();
  final _logTextKey = GlobalKey();
  List<TextRange> _matches = const [];
  int _currentMatch = -1;
  late String _projectTitle;
  late String _commandLog;
  late List<Map<String, String>> _tasks;
  late bool _showQuickCommands;
  late String _consoleMode;
  late String _actionChannelName;
  bool _showSearch = false;
  bool _stickToBottom = true;
  bool _stoppingAndClosing = false;

  @override
  void initState() {
    super.initState();
    _projectTitle = widget.projectTitle;
    _commandLog = widget.initialCommandLog;
    _tasks = widget.initialTasks;
    _showQuickCommands = widget.initialShowQuickCommands;
    _consoleMode = widget.initialConsoleMode;
    _actionChannelName = widget.initialActionChannelName;
    _scrollController.addListener(_handleScroll);
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
    _registerChannel();
    _scrollToBottom();
  }

  Future<void> _registerChannel() async {
    final controller = widget.windowId == null
        ? await WindowController.fromCurrentEngine()
        : WindowController.fromWindowId(widget.windowId!);
    await controller.setWindowMethodHandler((call) async {
      if (!mounted) return;
      if (call.method == 'themeSync') {
        final data = call.arguments as Map<dynamic, dynamic>? ?? const {};
        widget.onThemeModeChanged?.call('${data['themeMode'] ?? 'system'}');
        return;
      }
      if (call.method != 'consoleSync' || !mounted) return;
      final data = call.arguments as Map<dynamic, dynamic>? ?? const {};
      if (data['themeMode'] case final String mode) {
        widget.onThemeModeChanged?.call(mode);
      }
      final tasks = (data['tasks'] as List<dynamic>? ?? const [])
          .whereType<Map<dynamic, dynamic>>()
          .map(
            (task) => task.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            ),
          )
          .toList(growable: false);
      final nextLog = data['commandLog'] as String? ?? _commandLog;
      final logChanged = nextLog != _commandLog;
      setState(() {
        _projectTitle = data['projectTitle'] as String? ?? _projectTitle;
        _commandLog = nextLog;

        _tasks = tasks;
        _showQuickCommands =
            data['showQuickCommands'] as bool? ?? _showQuickCommands;
        _consoleMode = data['consoleMode'] as String? ?? _consoleMode;
        _actionChannelName =
            data['actionChannelName'] as String? ?? _actionChannelName;
      });
      if (logChanged) _updateSearch(_searchController.text);
      if (_stickToBottom && _currentMatch < 0) _scrollToBottom();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_notifyReady());
    });
  }

  Future<void> _notifyReady() async {
    try {
      await _request(
        onGlobal: () => ConsoleWindowService.instance.notifyReady(
          widget.projectPath,
          windowId: widget.windowId,
        ),
        onChannel: () => ConsoleWindowService.instance.notifyReadyOn(
          _actionChannelName,
          widget.projectPath,
          windowId: widget.windowId,
        ),
      );
    } on Object {
      // The main window has a timeout fallback if the handshake is delayed.
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    _scrollController
      ..removeListener(_handleScroll)
      ..dispose();
    _searchWorker.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  bool _handleKeyEvent(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyF &&
        (keyboard.isMetaPressed || keyboard.isControlPressed)) {
      _openSearch();
      return true;
    }
    return false;
  }

  void _handleScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    _stickToBottom = position.maxScrollExtent - position.pixels <= 24;
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      }
    });
  }

  void _openSearch() {
    if (!_showSearch) setState(() => _showSearch = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchFocusNode.requestFocus();
      _searchController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchController.text.length,
      );
    });
  }

  void _closeSearch() {
    _searchFocusNode.unfocus();
    _searchWorker.cancel();
    _searchController.clear();
    setState(() {
      _showSearch = false;
      _matches = const [];
      _currentMatch = -1;
    });
  }

  Future<void> _updateSearch(String query, {bool submit = false}) async {
    setState(() {
      _matches = const [];
      _currentMatch = -1;
    });
    final matches = await _searchWorker.search(
      _commandLog,
      query,
      delay: submit ? Duration.zero : const Duration(milliseconds: 300),
    );
    if (!mounted || matches == null) return;
    setState(() => _matches = matches);
    if (submit) _nextMatch();
  }

  void _submitSearch() {
    if (_matches.isNotEmpty) {
      _nextMatch();
    } else {
      _updateSearch(_searchController.text, submit: true);
    }
  }

  void _nextMatch() {
    if (_matches.isEmpty) return;
    setState(() => _currentMatch = (_currentMatch + 1) % _matches.length);
    _revealCurrentMatch();
  }

  void _previousMatch() {
    if (_matches.isEmpty) return;
    setState(() {
      _currentMatch = _currentMatch < 0
          ? _matches.length - 1
          : (_currentMatch - 1 + _matches.length) % _matches.length;
    });
    _revealCurrentMatch();
  }

  void _revealCurrentMatch() {
    if (_currentMatch < 0 || _currentMatch >= _matches.length) return;
    _stickToBottom = false;
    revealConsoleMatch(
      textKey: _logTextKey,
      viewportKey: _logViewportKey,
      scrollController: _scrollController,
      match: _matches[_currentMatch],
    );
  }

  bool _taskActive(String kind) =>
      _tasks.any((task) => (task['id'] ?? '').startsWith('$kind:'));

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(),
          if (_showQuickCommands) ...[
            const SizedBox(height: 12),
            _quickCommands(),
          ],
          const SizedBox(height: 12),
          Expanded(child: _console()),
        ],
      ),
    ),
  );

  bool get _isNativeAndroid =>
      _consoleMode == 'androidBuild' || _consoleMode == 'androidRun';
  bool get _isBuild =>
      _consoleMode == 'build' || _consoleMode == 'androidBuild';

  Widget _header() => Row(
    children: [
      Icon(_isBuild ? Icons.inventory_2_outlined : Icons.terminal),
      const SizedBox(width: 8),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _isBuild ? '$_projectTitle · 构建控制台' : _projectTitle,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            Text(
              _tasks.isEmpty ? '当前没有运行中的命令' : '正在运行 ${_tasks.length} 个命令',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      _stopButton(),
    ],
  );

  Widget _quickCommands() {
    final running = _taskActive('run');
    final supportsHot =
        running &&
        _tasks.any(
          (task) =>
              task['id']?.startsWith('run::') == true &&
              task['supportsHotActions'] != 'false',
        );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: Text(
                '常用命令',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            FilledButton.icon(
              onPressed: running ? null : () => _runAction('run'),
              icon: const Icon(Icons.play_arrow),
              label: Text(_isNativeAndroid ? '运行应用' : 'Flutter Run'),
            ),
            if (!_isNativeAndroid)
              OutlinedButton.icon(
                onPressed: supportsHot ? () => _runAction('hotReload') : null,
                icon: const Icon(Icons.bolt),
                label: const Text('热重载'),
              ),
            if (!_isNativeAndroid)
              OutlinedButton.icon(
                onPressed: supportsHot ? () => _runAction('hotRestart') : null,
                icon: const Icon(Icons.restart_alt),
                label: const Text('热重启'),
              ),
            OutlinedButton.icon(
              onPressed: running ? () => _runAction('rerun') : null,
              icon: const Icon(Icons.replay),
              label: Text(_isNativeAndroid ? '重新运行' : 'Rerun'),
            ),
            if (!_isNativeAndroid)
              OutlinedButton.icon(
                onPressed: () => _runAction('devtools'),
                icon: const Icon(Icons.open_in_browser),
                label: const Text('DevTools'),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _runAction(String action) async {
    try {
      await _request(
        onGlobal: () => ConsoleWindowService.instance.requestAction(
          widget.projectPath,
          action,
          tabId: widget.tabId,
        ),
        onChannel: () => ConsoleWindowService.instance.requestActionOn(
          _actionChannelName,
          widget.projectPath,
          action,
          tabId: widget.tabId,
        ),
      );
    } on Object catch (error) {
      _showError('执行命令失败：$error');
    }
  }

  Widget _stopButton() {
    if (_tasks.isEmpty) {
      return OutlinedButton.icon(
        onPressed: null,
        icon: const Icon(Icons.stop_circle_outlined),
        label: const Text('结束运行'),
      );
    }
    if (_tasks.length == 1) {
      return OutlinedButton.icon(
        onPressed: () => _confirmStop(_tasks.single),
        icon: const Icon(Icons.stop_circle_outlined),
        label: const Text('结束运行'),
      );
    }
    return PopupMenuButton<String>(
      tooltip: '选择要结束的命令',
      onSelected: (id) =>
          _confirmStop(_tasks.firstWhere((task) => task['id'] == id)),
      itemBuilder: (_) => _tasks
          .map(
            (task) => PopupMenuItem<String>(
              value: task['id'],
              child: Text(task['label'] ?? '运行命令'),
            ),
          )
          .toList(growable: false),
      child: const Chip(
        avatar: Icon(Icons.stop_circle_outlined),
        label: Text('结束运行 ▾'),
      ),
    );
  }

  Future<void> _confirmStop(Map<String, String> task) async {
    if (_stoppingAndClosing) return;
    _stoppingAndClosing = true;
    try {
      final confirmed = await confirmDeletion(
        context,
        title: '确认结束运行？',
        message: '将停止“${task['label'] ?? '运行命令'}”，结束后自动关闭当前控制台窗口。其他命令不受影响。',
        confirmLabel: '结束运行',
      );
      if (!confirmed || !mounted) return;
      var stopped = false;
      try {
        await _request(
          onGlobal: () => ConsoleWindowService.instance.requestStop(
            task['id']!,
            waitForExit: true,
          ),
          onChannel: () => ConsoleWindowService.instance.requestStopOn(
            _actionChannelName,
            task['id']!,
            waitForExit: true,
          ),
        );
        stopped = true;
        if (!mounted) return;
        final window = await WindowController.fromCurrentEngine();
        await window.hide();
      } on Object catch (error) {
        if (mounted) {
          _showError(stopped ? '命令已停止，但关闭窗口失败：$error' : '结束命令失败：$error');
        }
      }
    } finally {
      _stoppingAndClosing = false;
    }
  }

  Widget _console() => Card(
    color: AppColors.consoleBackground,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Row(
            children: [
              Text(
                _tasks.isEmpty ? '命令输出' : '正在执行 ${_tasks.length} 个任务',
                style: const TextStyle(
                  color: Color(0xfff0f6fc),
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                ),
              ),
              const Spacer(),
              if (!_isNativeAndroid)
                FlutterStartupLockButton(
                  compact: true,
                  visible: hasFlutterStartupLockWarning(_commandLog),
                  inspect: () async => FlutterLockReport.fromJson(
                    await ConsoleWindowService.instance.requestStartupLock(
                      _actionChannelName,
                      widget.projectPath,
                    ),
                  ),
                  stop: (report, force) async => FlutterLockReport.fromJson(
                    await ConsoleWindowService.instance.requestStartupLock(
                      _actionChannelName,
                      widget.projectPath,
                      report: report.toJson(),
                      force: force,
                    ),
                  ),
                  rerun: () => _runAction('rerun'),
                ),
              IconButton(
                tooltip: '搜索输出',
                onPressed: _openSearch,
                icon: const Icon(Icons.search, color: Color(0xff9fb0c2)),
              ),
              IconButton(
                tooltip: '清空输出',
                onPressed: _confirmClear,
                icon: const Icon(Icons.delete_sweep, color: Color(0xff9fb0c2)),
              ),
            ],
          ),
          if (_showSearch)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('command-console-search-field'),
                    controller: _searchController,
                    focusNode: _searchFocusNode,
                    style: const TextStyle(color: Color(0xfff0f6fc)),
                    decoration: const InputDecoration(
                      hintText: '搜索输出内容…',
                      hintStyle: TextStyle(color: Color(0xff7f8fa3)),
                      border: OutlineInputBorder(),
                    ),
                    onChanged: _updateSearch,
                    onEditingComplete: () {},
                    onSubmitted: (_) => _submitSearch(),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '共 ${_matches.length} 处 · '
                  '${_currentMatch + 1}/${_matches.length}',
                  style: const TextStyle(color: Color(0xff9fb0c2)),
                ),
                IconButton(
                  tooltip: '上一个结果',
                  onPressed: _matches.isEmpty ? null : _previousMatch,
                  icon: const Icon(Icons.keyboard_arrow_up),
                  color: const Color(0xffd7e0ea),
                ),
                IconButton(
                  tooltip: '下一个结果',
                  onPressed: _matches.isEmpty ? null : _nextMatch,
                  icon: const Icon(Icons.keyboard_arrow_down),
                  color: const Color(0xffd7e0ea),
                ),
                IconButton(
                  tooltip: '关闭搜索',
                  onPressed: _closeSearch,
                  icon: const Icon(Icons.close),
                  color: const Color(0xffd7e0ea),
                ),
              ],
            ),
          const Divider(color: Colors.white24),
          Expanded(
            child: Container(
              key: _logViewportKey,
              child: Scrollbar(
                controller: _scrollController,
                thumbVisibility: true,
                child: SingleChildScrollView(
                  key: const ValueKey('console-window-output-scroll'),
                  controller: _scrollController,
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: SelectableText.rich(
                      TextSpan(children: _spans()),
                      key: _logTextKey,
                      style: const TextStyle(
                        color: Color(0xffc9d1d9),
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Future<void> _confirmClear() async {
    final confirmed = await confirmDeletion(
      context,
      title: '确认清空命令输出？',
      message: '将清空当前控制台中的全部输出内容，此操作不可撤销。',
      confirmLabel: '清空输出',
    );
    if (confirmed) {
      await _request(
        onGlobal: () => ConsoleWindowService.instance.requestClear(
          widget.projectPath,
          tabId: widget.tabId,
        ),
        onChannel: () => ConsoleWindowService.instance.requestClearOn(
          _actionChannelName,
          widget.projectPath,
          tabId: widget.tabId,
        ),
      );
    }
  }

  Future<void> _request({
    required Future<void> Function() onGlobal,
    required Future<void> Function() onChannel,
  }) {
    return _actionChannelName == 'fvm_manager/console_commands'
        ? onGlobal()
        : onChannel();
  }

  List<TextSpan> _spans() {
    final text = _commandLog.isEmpty ? '等待执行命令…' : _commandLog;
    if (_matches.isEmpty) return [TextSpan(text: text)];
    final spans = <TextSpan>[];
    var offset = 0;
    for (var index = 0; index < _matches.length; index++) {
      final match = _matches[index];
      if (match.start > offset) {
        spans.add(TextSpan(text: text.substring(offset, match.start)));
      }
      spans.add(
        TextSpan(
          text: text.substring(match.start, match.end),
          style: TextStyle(
            color: AppColors.consoleBackground,
            backgroundColor: index == _currentMatch
                ? const Color(0xffffc857)
                : const Color(0xfffff3a3),
            fontWeight: index == _currentMatch
                ? FontWeight.w700
                : FontWeight.w500,
          ),
        ),
      );
      offset = match.end;
    }
    if (offset < text.length) spans.add(TextSpan(text: text.substring(offset)));
    return spans;
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}
