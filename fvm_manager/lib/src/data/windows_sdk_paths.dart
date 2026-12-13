import 'dart:io';

import 'package:pub_semver/pub_semver.dart';

Iterable<String> _installedVersions(String root) sync* {
  try {
    for (final entry in Directory(
      '$root\\versions',
    ).listSync(followLinks: false)) {
      if (entry is Directory) yield entry.path.split('\\').last;
    }
  } on FileSystemException {
    // 缓存目录未创建或当前用户无权读取，继续检查其他目录。
  }
}

/// 从已有盘符和 SDK 配置补找 Dart，不依赖启动终端临时设置的 FVM_CACHE_PATH。
List<String> windowsSdkPaths(
  Iterable<String> searchPaths, {
  bool Function(String)? fileExists,
  Iterable<String> cacheRoots = const [],
  Iterable<String> Function(String) installedVersions = _installedVersions,
}) {
  final exists = fileExists ?? (path) => File(path).existsSync();
  final drives = <String>{};
  final candidates = <String>{};
  for (final path in searchPaths) {
    if (RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path)) {
      drives.add(path.substring(0, 2).toUpperCase());
    }
    candidates.add(path);
  }
  for (final drive in drives) {
    for (final root in [
      r'fvm\default',
      'flutter',
      r'src\flutter',
      r'tools\flutter',
    ]) {
      candidates.add('$drive\\$root\\bin');
    }
  }
  final native = [
    for (final bin in candidates)
      if (exists('$bin\\cache\\dart-sdk\\bin\\dart.exe'))
        '$bin\\cache\\dart-sdk\\bin',
  ];
  // Windows 的 default 链接可能失效。只从配置和用户目录中的 FVM 缓存
  // 补找原生 Dart，不改变全局 Flutter 版本，也不依赖 dart.bat。
  final standalone = [
    for (final bin in candidates)
      if (exists('$bin\\dart.exe')) bin,
  ];
  if (native.isEmpty && standalone.isEmpty) {
    for (final root in cacheRoots) {
      final versions = <Version>[];
      for (final name in installedVersions(root)) {
        try {
          versions.add(Version.parse(name));
        } on FormatException {
          // 跳过非版本目录。
        }
      }
      versions.sort((a, b) => b.compareTo(a));
      for (final version in versions) {
        final bin = '$root\\versions\\$version\\bin\\cache\\dart-sdk\\bin';
        if (exists('$bin\\dart.exe')) {
          native.add(bin);
          break;
        }
      }
      if (native.isNotEmpty) break;
    }
  }
  return [
    ...native,
    ...standalone,
    for (final bin in candidates)
      if (!standalone.contains(bin) && exists('$bin\\dart.bat')) bin,
  ];
}
