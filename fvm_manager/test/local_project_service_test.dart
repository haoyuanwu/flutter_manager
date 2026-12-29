import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_manager/src/data/local_project_service.dart';
import 'package:flutter_manager/src/data/distribution_service.dart';
import 'package:flutter_manager/src/data/project_icon_service.dart';
import 'package:flutter_manager/src/domain/project_models.dart';

String _normalizePath(String path) =>
    File(path).absolute.path.replaceAll('/', Platform.pathSeparator);

void main() {
  group('native Android', () {
    late Directory project;
    final service = LocalProjectService();
    setUp(() async {
      project = await Directory.systemTemp.createTemp('native Android ');
    });
    tearDown(() => project.delete(recursive: true));

    Future<File> write(String path, String contents) async {
      final file = File(_normalizePath('${project.path}/$path'));
      await file.create(recursive: true);
      return file.writeAsString(contents);
    }

    test(
      'Groovy channels, version fields and module survive a saved project',
      () async {
        await write(
          'settings.gradle',
          "rootProject.name = 'My Android'\ninclude ':app'",
        );
        const source = '''
apply plugin: 'com.android.application'
android {
    // defaultConfig { versionName 'ignored' }
    defaultConfig {
        applicationId 'com.example.app'
        versionCode 17  // build number
        versionName '1.0' /* release */
    }
    productFlavors {
        /* hidden { } */
        free { dimension 'store'; versionName 'special' }
        paid { dimension 'store'; buildConfigField 'String', 'JSON', '{' }
        all { }
    }
}
''';
        final gradle = await write(
          'app/build.gradle',
          source.replaceAll('\n', '\r\n'),
        );
        final icon = await write(
          'app/src/main/res/mipmap-hdpi/ic_launcher.png',
          '',
        );
        await service.validate(project.path);
        final model = await service.inspectProject(project.path);
        expect(model.isNativeAndroid, isTrue);
        expect(model.name, 'My Android');
        expect(model.nativeAndroidModule, 'app');
        expect(model.hasAndroid, isTrue);
        expect(model.fvmVersion, isNull);
        expect(model.androidFlavors, ['free', 'paid']);
        expect(model.bugly.bundleId, 'com.example.app');
        expect(model.bugly.version, '1.0');
        expect(model.bugly.buildNo, '17');
        expect(FlutterProject.fromMap(model.toMap()), model);
        expect(
          FlutterProject.fromMap(
            {...model.toMap()}..remove('nativeAndroidModule'),
          ).isNativeAndroid,
          isFalse,
        );
        expect(await ProjectIconService().findIcon(project.path), icon.path);
        await service.updateProjectVersion(
          project.path,
          version: '1.1-beta',
          buildNo: '21',
        );
        expect(
          await gradle.readAsString(),
          source
              .replaceAll('\n', '\r\n')
              .replaceFirst('versionCode 17', 'versionCode 21')
              .replaceFirst("'1.0'", "'1.1-beta'"),
        );
        final info = await service.readProjectInfo(project.path);
        expect(info, (
          bundleId: 'com.example.app',
          version: '1.1-beta',
          buildNo: '21',
        ));
        expect(await File('${project.path}/pubspec.yaml').exists(), isFalse);
      },
    );

    test(
      'Kotlin DSL discovers nested application modules and ordered flavor dimensions',
      () async {
        await write('settings.gradle.kts', 'include(":lib", ":clients:phone")');
        await write(
          'build.gradle.kts',
          'plugins { id("com.android.application") version "8.8.0" apply false }',
        );
        await write(
          'lib/build.gradle.kts',
          'plugins { id("com.android.library") }\nandroid { namespace = "example.lib" }',
        );
        final script = await write('clients/phone/build.gradle.kts', '''
plugins { alias(libs.plugins.android.application) }
android {
 namespace = "com.example.kotlin"
 defaultConfig { versionCode = 10; versionName = "1.0" }
 flavorDimensions += listOf(
     "tier",
     "region"
 )
 productFlavors {
   create("cn") { dimension = "region" }
   create("us") { dimension = "region" }
   create("free") { dimension = "tier" }
   create("pro") { dimension = "tier" }
 }
}
''');
        final model = await service.inspectProject(project.path);
        expect(model.nativeAndroidModule, 'clients:phone');
        expect(model.androidFlavors, ['freeCn', 'freeUs', 'proCn', 'proUs']);
        expect(model.bugly.bundleId, 'com.example.kotlin');
        expect(model.buildRoot, script.parent.path);
        await service.updateProjectVersion(
          project.path,
          version: '2.0.0',
          buildNo: '20',
        );
        expect(
          await script.readAsString(),
          contains('versionCode = 20; versionName = "2.0.0"'),
        );
      },
    );

    test(
      'Kotlin mapOf loop passes channel keys to create in declaration order',
      () async {
        await write('app/build.gradle.kts', '''
plugins { id("com.android.application") }
android {
    flavorDimensions += "channel"
    productFlavors {
        val channels = mapOf(
            "official" to 8,
            "huawei" to 2,
            // "disabled" to 10,
            "xiaomi" to 3,
            "meizu" to 4,
            "oppo" to 5,
            "vivo" to 6,
            "honor" to 7,
            "yingyongbao" to 9,
            "samsung" to 13,
        )
        for ((channel, manufacturer) in channels) {
            create(channel) {
                dimension = "channel"
                buildConfigField("int", "MANUFACTURER", manufacturer.toString())
            }
        }
    }
}
''');
        final projectInfo = await service.inspectProject(project.path);
        expect(projectInfo.androidFlavors, [
          'official',
          'huawei',
          'xiaomi',
          'meizu',
          'oppo',
          'vivo',
          'honor',
          'yingyongbao',
          'samsung',
        ]);
      },
    );

    test(
      'Kotlin mapOf loop binds the correct key and preserves mixed dimensions',
      () async {
        await write('app/build.gradle.kts', '''
plugins { id("com.android.application") }
android {
    flavorDimensions += listOf("tier", "store")
    productFlavors {
        val unused = mapOf("ignore" to "test")
        for ((key, value) in unused) { println(key) }
        create("demo") { dimension = "tier" }
        val stores = mapOf("play" to 1, "local" to 2)
        for ((name, id) in stores) {
            create(name) { dimension = "store" }
        }
        create("direct") { dimension = "store" }
        create("full") { dimension = "tier" }
    }
}
''');
        final projectInfo = await service.inspectProject(project.path);
        expect(projectInfo.androidFlavors, [
          'demoPlay',
          'demoLocal',
          'demoDirect',
          'fullPlay',
          'fullLocal',
          'fullDirect',
        ]);
      },
    );

    test(
      'keeps Kotlin channels without blocks in their declaration order',
      () async {
        final file = await write('build.gradle.kts', '''
plugins { id("com.android.application") }
android {
    defaultConfig {
        versionCode = 1
        versionName = "1.2"
        val json = """
            versionCode = 999
            versionName = "unchanged"
        """
    }
    productFlavors {
        create("china")
        val play by creating { applicationIdSuffix = ".play" }
        register("web"); create("store")
        val other by creating
    }
}
''');
        final projectInfo = await service.inspectProject(project.path);
        expect(projectInfo.nativeAndroidModule, '');
        expect(projectInfo.androidFlavors, [
          'china',
          'play',
          'web',
          'store',
          'other',
        ]);
        await service.updateProjectVersion(
          project.path,
          version: '2.0',
          buildNo: '3',
        );
        final updated = await file.readAsString();
        expect(updated, contains('versionName = "2.0"'));
        expect(updated, contains('versionCode = 999'));
        expect(updated, contains('versionName = "unchanged"'));
      },
    );

    test(
      'rejects ambiguous version declarations and invalid Android values',
      () async {
        const original = '''
plugins { id("com.android.application") }
android { defaultConfig { versionCode = 10; versionName = "1.0" } }
''';
        final file = await write('app/build.gradle.kts', original);
        for (final code in ['0', '01', '-5', '2100000001', '1.2']) {
          await expectLater(
            service.updateProjectVersion(
              project.path,
              version: '2.1',
              buildNo: code,
            ),
            throwsException,
          );
        }
        expect(await file.readAsString(), original);
        final ambiguous = original.replaceFirst(
          '10;',
          '10; versionCode = customValue;',
        );
        await file.writeAsString(ambiguous);
        await expectLater(
          service.updateProjectVersion(
            project.path,
            version: '2.1',
            buildNo: '11',
          ),
          throwsException,
        );
        expect(await file.readAsString(), ambiguous);
      },
    );

    test(
      'leaves dynamic Gradle versions and unsupported library projects untouched',
      () async {
        const source = '''
plugins { id("com.android.application") }
android {
 defaultConfig { versionCode = baseCode + 1; versionName = "2.1" }
}
''';
        final file = await write('app/build.gradle.kts', source);
        expect(
          (await service.inspectProject(project.path)).androidFlavors,
          isEmpty,
        );
        await expectLater(
          service.updateProjectVersion(
            project.path,
            version: '2.2',
            buildNo: '10',
          ),
          throwsException,
        );
        expect(await file.readAsString(), source);
        await file.writeAsString(
          source.replaceFirst('com.android.application', 'com.android.library'),
        );
        await expectLater(
          service.inspectProject(project.path),
          throwsException,
        );
        await expectLater(
          service.clearBuildDirectory(project.path),
          throwsException,
        );
      },
    );

    test(
      'scan, delete and clear are scoped to the application build directory',
      () async {
        await write(
          'app/build.gradle',
          "android { defaultConfig { applicationId 'com.example.demo' } }",
        );
        final model = await service.inspectProject(project.path);
        final apk = await write(
          'app/build/outputs/apk/dev/release/demo.apk',
          'apk',
        );
        final bundle = await write(
          'app/build/outputs/bundle/prodRelease/demo.aab',
          'bundle',
        );
        final cache = await write(
          'app/build/intermediates/demo.apk',
          'intermediate',
        );
        await write('app/build/outputs/apk/androidTest/debug/test.apk', 'test');
        final keep = await write('build/root.zip', 'untouched');
        final other = await write(
          'library/build/outputs/apk/release/library.apk',
          'untouched',
        );
        final distribution = DistributionService();
        final files = await distribution.scanArtifacts(project.path);
        expect(
          files.map((a) => a.path),
          unorderedEquals([apk.path, bundle.path]),
        );
        final deleted = await distribution.deleteArtifacts(project.path, [
          files.firstWhere((item) => item.path == apk.path),
        ]);
        expect(deleted.deleted, 1);
        expect(await apk.exists(), isFalse);
        expect(await bundle.exists(), isTrue);
        await expectLater(
          service.clearBuildDirectory(
            project.path,
            expectedBuildDirectory: keep.parent.path,
          ),
          throwsException,
        );
        expect(
          await service.clearBuildDirectory(
            project.path,
            expectedBuildDirectory: model.buildDirectory,
          ),
          isTrue,
        );
        expect(await cache.exists(), isFalse);
        expect(await keep.exists(), isTrue);
        expect(await other.exists(), isTrue);
      },
    );
  });

  test(
    'clearing build removes all outputs and caches only in the selected project',
    () async {
      final root = await Directory.systemTemp.createTemp('artifact_cleanup_');
      addTearDown(() => root.delete(recursive: true));
      final service = LocalProjectService();
      final project = Directory('${root.path}/app');
      final build = Directory('${project.path}/build');
      final pubspec = File('${project.path}/pubspec.yaml');
      final sibling = File('${root.path}/another/build/keep.apk');
      final external = File('${project.path}/keep.dmg');
      await File(
        '${build.path}/app/outputs/flutter-apk/app-release.apk',
      ).create(recursive: true);
      await File(
        '${build.path}/cache/intermediate.bin',
      ).create(recursive: true);
      await sibling.create(recursive: true);
      if (!Platform.isWindows) {
        await Link('${build.path}/linked-output').create(sibling.parent.path);
      }
      await external.create();
      await expectLater(
        service.clearBuildDirectory(project.path),
        throwsException,
      );
      expect(await build.exists(), isTrue);
      await pubspec.writeAsString('name: app\n');
      expect(await service.clearBuildDirectory(project.path), isTrue);
      expect(await build.exists(), isFalse);
      expect(await external.exists(), isTrue);
      expect(await pubspec.exists(), isTrue);
      expect(await sibling.exists(), isTrue);
      expect(await service.clearBuildDirectory(project.path), isFalse);
    },
  );

  test('names macOS DMGs with product version and chip architecture', () {
    expect(
      macosDmgFileName('Demo App', '2.3.0', MacosPackageArchitecture.intel),
      'Demo-App-2.3.0-x86_64.dmg',
    );
    expect(
      macosDmgFileName(
        'Demo App',
        '2.3.0',
        MacosPackageArchitecture.appleSilicon,
      ),
      'Demo-App-2.3.0-arm64.dmg',
    );
  });

  test('reads Flutter platforms, FVM version, and Android flavors', () async {
    final root = await Directory.systemTemp.createTemp(
      'flutter_manager_project_',
    );
    addTearDown(() => root.delete(recursive: true));

    await File('${root.path}/pubspec.yaml').writeAsString('''
name: demo_app
description: Demo project
version: 1.0.0+7
dependencies:
  flutter:
    sdk: flutter
''');
    await File('${root.path}/.fvmrc').writeAsString('{"flutter":"3.44.2"}');
    await Directory('${root.path}/android/app').create(recursive: true);
    await Directory('${root.path}/ios').create();
    await File('${root.path}/android/app/build.gradle.kts').writeAsString('''
android {
  defaultConfig {
    applicationId = "com.example.demo"
    versionCode = 8
    versionName = "1.2.0"
  }
  productFlavors {
    create("dev") { dimension = "env" }
    create("prod") { dimension = "env" }
  }
  buildTypes {
    getByName("debug") { }
    getByName("release") { }
  }
}
''');

    final project = await LocalProjectService().inspectProject(root.path);

    expect(project.name, 'demo_app');
    expect(project.fvmVersion, '3.44.2');
    expect(project.hasAndroid, isTrue);
    expect(project.hasIos, isTrue);
    expect(project.androidFlavors, ['dev', 'prod']);
    expect(project.androidBuildTypes, ['debug', 'release']);
    expect(project.bugly.bundleId, 'com.example.demo');
    expect(project.bugly.version, '1.2.0');
    expect(project.bugly.buildNo, '8');
  });

  test(
    'finds macOS Release app when product name differs from pubspec name',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'flutter_manager_macos_product_',
      );
      addTearDown(() => root.delete(recursive: true));

      final app = Directory(
        '${root.path}/build/macos/Build/Products/Release/Demo App.app',
      );
      await app.create(recursive: true);

      final result = await LocalProjectService().findMacosReleaseApp(
        root.path,
        'demo_app',
      );

      expect(_normalizePath(result.path), _normalizePath(app.path));
    },
  );

  test('uses Flutter generated macOS app filename when available', () async {
    final root = await Directory.systemTemp.createTemp(
      'flutter_manager_macos_filename_',
    );
    addTearDown(() => root.delete(recursive: true));

    final release = Directory(
      '${root.path}/build/macos/Build/Products/Release',
    );
    final expected = Directory('${release.path}/Chosen App.app');
    await expected.create(recursive: true);
    await Directory('${release.path}/Other App.app').create();
    final filename = File('${root.path}/macos/Flutter/ephemeral/.app_filename');
    await filename.create(recursive: true);
    await filename.writeAsString('Chosen App.app\n');

    final result = await LocalProjectService().findMacosReleaseApp(
      root.path,
      'unrelated_package_name',
    );

    expect(_normalizePath(result.path), _normalizePath(expected.path));
  });

  test('updates pubspec version and hardcoded Android version', () async {
    final root = await Directory.systemTemp.createTemp(
      'flutter_manager_project_version_',
    );
    addTearDown(() => root.delete(recursive: true));
    final pubspec = File('${root.path}/pubspec.yaml');
    await pubspec.writeAsString('''
name: demo
version: 1.0.0+1 # old version
''');
    final android = File('${root.path}/android/app/build.gradle.kts');
    await android.create(recursive: true);
    await android.writeAsString('''
android {
  defaultConfig {
    versionName = "1.0.0"
    versionCode = 1
  }
}
''');

    final synchronized = await LocalProjectService().updateProjectVersion(
      root.path,
      version: '2.3.0-beta.1',
      buildNo: '42',
    );

    expect(synchronized, isTrue);
    expect(await pubspec.readAsString(), contains('version: 2.3.0-beta.1+42'));
    final gradle = await android.readAsString();
    expect(gradle, contains('versionName = "2.3.0-beta.1"'));
    expect(gradle, contains('versionCode = 42'));
  });

  test(
    'keeps Android version expressions that already read Flutter config',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'flutter_manager_project_version_expression_',
      );
      addTearDown(() => root.delete(recursive: true));
      await File('${root.path}/pubspec.yaml').writeAsString('''
name: demo
version: 1.0.0+1
''');
      final android = File('${root.path}/android/app/build.gradle.kts');
      await android.create(recursive: true);
      const original = '''
versionName = flutter.versionName
versionCode = flutter.versionCode
''';
      await android.writeAsString(original);

      final synchronized = await LocalProjectService().updateProjectVersion(
        root.path,
        version: '2.0.0',
        buildNo: '9',
      );

      expect(synchronized, isFalse);
      expect(await android.readAsString(), original);
    },
  );
}
