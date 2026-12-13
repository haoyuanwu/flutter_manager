import 'package:flutter_manager/src/data/windows_sdk_paths.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('broken default uses newest complete SDK before stale dart.bat', () {
    const root = r'D:\custom cache';
    const native = r'D:\custom cache\versions\3.47.10\bin\cache\dart-sdk\bin';
    final files = {
      r'D:\flutter\bin\dart.bat',
      r'D:\custom cache\versions\3.47.7\bin\cache\dart-sdk\bin\dart.exe',
      '$native\\dart.exe',
    };
    final paths = windowsSdkPaths(
      [r'D:\flutter\bin'],
      fileExists: files.contains,
      cacheRoots: [root],
      installedVersions: (path) {
        expect(path, root);
        return ['3.47.7', 'stable', '3.47.10', '3.50.0'];
      },
    );
    expect(paths.first, native);
    expect(windowsSdkPaths(paths, fileExists: files.contains).first, native);
  });

  test('working default skips version scan', () {
    expect(
      windowsSdkPaths(
        [r'D:\fvm\default\bin'],
        fileExists: (path) => path.endsWith(r'cache\dart-sdk\bin\dart.exe'),
        cacheRoots: [r'D:\fvm'],
        installedVersions: (_) => fail('unnecessary scan'),
      ).first,
      r'D:\fvm\default\bin\cache\dart-sdk\bin',
    );
  });
  test('finds SDK after reboot when PATH points to a removed Flutter', () {
    final files = {
      r'D:\fvm\default\bin\dart.bat',
      r'D:\fvm\default\bin\cache\dart-sdk\bin\dart.exe',
    };
    expect(
      windowsSdkPaths([
        r'C:\Windows',
        r'D:\flutter\bin',
      ], fileExists: files.contains),
      [r'D:\fvm\default\bin\cache\dart-sdk\bin', r'D:\fvm\default\bin'],
    );
  });
  test('does not add missing SDKs', () {
    expect(windowsSdkPaths([r'E:\Apps'], fileExists: (_) => false), isEmpty);
  });
}
