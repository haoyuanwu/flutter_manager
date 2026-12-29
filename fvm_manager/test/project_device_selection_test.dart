import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_manager/src/data/apk_install_service.dart';
import 'package:flutter_manager/src/data/local_project_service.dart';
import 'package:flutter_manager/src/data/process_runner.dart';
import 'package:flutter_manager/src/data/project_repository.dart';
import 'package:flutter_manager/src/data/flutter_device_monitor.dart';
import 'package:flutter_manager/src/data/fvm_service.dart';
import 'package:flutter_manager/src/data/pub_environment_service.dart';
import 'package:flutter_manager/src/domain/models.dart';
import 'package:flutter_manager/src/domain/project_models.dart';
import 'package:flutter_manager/src/presentation/providers.dart';

class _Repository extends ProjectRepository {
  List<FlutterProject> saved = [];
  @override
  Future<void> save(List<FlutterProject> projects) async {
    saved = projects;
  }
}

class _Monitor extends FlutterDeviceMonitor {
  _Monitor() : super(FvmService(PubEnvironmentService()));
  void Function(List<Map<String, String>>)? emit;
  void Function(Object)? fail;
  @override
  bool get isRunning => true;
  @override
  Future<void> start({
    required String projectPath,
    required void Function(List<Map<String, String>>) onDevices,
    required void Function(Object) onError,
  }) async {
    emit = onDevices;
    fail = onError;
  }
}

class _DeviceService extends FvmService {
  _DeviceService() : super(PubEnvironmentService());

  final requests = <Completer<List<Map<String, String>>>>[];

  @override
  Future<List<Map<String, String>>> listDevices(String projectPath) {
    final request = Completer<List<Map<String, String>>>();
    requests.add(request);
    return request.future;
  }
}

class _Picker extends LocalProjectService {
  _Picker(this.path);
  final String path;
  @override
  Future<String?> chooseDirectory() async => path;
}

class _AndroidDevices extends ApkInstallService {
  _AndroidDevices() : super(ProcessRunner(), PubEnvironmentService());

  final requests = <Completer<List<AndroidDevice>>>[];

  @override
  Future<List<AndroidDevice>> listDevices() {
    final request = Completer<List<AndroidDevice>>();
    requests.add(request);
    return request.future;
  }
}

class _Controller extends FvmController {
  @override
  FvmState build() => FvmState(
    managedProjects: [
      for (final path in ['a', 'b'])
        FlutterProject(name: path, path: path, lastOpened: DateTime(2026)),
      FlutterProject(
        name: 'native',
        path: 'native',
        lastOpened: DateTime(2026),
        hasAndroid: true,
        nativeAndroidModule: 'app',
        selectedDeviceId: 'pixel',
      ),
    ],
    selectedManagedProjectPath: 'a',
    devices: const [
      {'id': 'phone'},
      {'id': 'desktop'},
    ],
  );
  @override
  Future<void> initialize() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'add and drop share the native project and preserve its settings',
    () async {
      final root = await Directory.systemTemp.createTemp('native project ');
      addTearDown(() => root.delete(recursive: true));
      final gradle = await File(
        '${root.path}/app/build.gradle',
      ).create(recursive: true);
      await gradle.writeAsString("""
android {
  defaultConfig { applicationId 'com.example.demo'; versionName '1.0'; versionCode 7 }
  productFlavors { china { } store { } }
}
""");
      final adb = _AndroidDevices();
      final repository = _Repository();
      final container = ProviderContainer(
        overrides: [
          fvmControllerProvider.overrideWith(_Controller.new),
          localProjectServiceProvider.overrideWithValue(_Picker(root.path)),
          projectRepositoryProvider.overrideWithValue(repository),
          flutterDeviceMonitorProvider.overrideWithValue(_Monitor()),
          apkInstallServiceProvider.overrideWithValue(adb),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(fvmControllerProvider.notifier);
      FvmState state() => container.read(fvmControllerProvider);
      await controller.addManagedProject();
      await Future<void>.delayed(Duration.zero);
      adb.requests.single.complete(const [
        AndroidDevice(id: 'usb', status: 'device'),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(state().errorMessage, isNull);
      expect(state().projectBuildTarget, ProjectBuildTarget.apk);
      expect(controller.selectedManagedProject?.isNativeAndroid, isTrue);
      expect(controller.selectedManagedProject?.androidFlavors, [
        'china',
        'store',
      ]);
      controller.selectDevice('usb');
      controller.selectAndroidRunFlavor('china');
      controller.toggleAndroidFlavor('store');
      controller.selectProjectBuildTarget(ProjectBuildTarget.appbundle);
      await controller.updateProjectBuildVersion('2.0', '12');
      expect(
        await gradle.readAsString(),
        contains("versionName '2.0'; versionCode 12"),
      );
      await controller.refreshManagedProject();
      await controller.addProjectByDragDrop(root.path);
      await controller.addManagedProject();
      final saved = repository.saved.singleWhere((p) => p.path == root.path);
      expect(saved.lastBuildTarget, ProjectBuildTarget.appbundle);
      expect(saved.bugly.version, '2.0');
      expect(saved.bugly.buildNo, '12');
      expect(saved.selectedDeviceId, 'usb');
      expect(saved.runFlavor, 'china');
      expect(saved.selectedFlavors, ['store']);
      expect(state().errorMessage, isNull);
    },
  );
  test('switches from Flutter to ADB and ignores late device events', () async {
    final monitor = _Monitor();
    final adb = _AndroidDevices();
    final container = ProviderContainer(
      overrides: [
        fvmControllerProvider.overrideWith(_Controller.new),
        projectRepositoryProvider.overrideWithValue(_Repository()),
        flutterDeviceMonitorProvider.overrideWithValue(monitor),
        apkInstallServiceProvider.overrideWithValue(adb),
      ],
    );
    addTearDown(container.dispose);
    FvmState state() => container.read(fvmControllerProvider);
    final controller = container.read(fvmControllerProvider.notifier);
    await controller.loadDevices();
    controller.selectDevice('desktop');
    await controller.selectManagedProject('native');
    await Future<void>.delayed(Duration.zero);
    monitor.emit!([
      {'id': 'desktop'},
    ]);
    expect(state().devices, isEmpty);
    expect(state().selectedDeviceId, 'pixel');
    adb.requests.single.complete(const [
      AndroidDevice(id: 'pixel', status: 'device', model: 'Pixel'),
      AndroidDevice(id: 'locked', status: 'unauthorized'),
      AndroidDevice(id: 'gone', status: 'offline'),
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(state().devices.single['id'], 'pixel');
    expect(state().selectedDeviceId, 'pixel');
    final second = controller.loadDevices();
    await Future<void>.delayed(Duration.zero);
    expect(adb.requests, hasLength(2));
    await controller.selectManagedProject('a');
    monitor.emit!([
      {'id': 'desktop'},
    ]);
    adb.requests.last.complete(const []);
    await second;
    expect(state().devices.single['id'], 'desktop');
    expect(state().selectedDeviceId, 'desktop');
    expect(
      state().managedProjects
          .singleWhere((p) => p.isNativeAndroid)
          .selectedDeviceId,
      'pixel',
    );
  });
  test('repeated daemon errors share one fallback device scan', () async {
    final monitor = _Monitor();
    final service = _DeviceService();
    final container = ProviderContainer(
      overrides: [
        fvmControllerProvider.overrideWith(_Controller.new),
        flutterDeviceMonitorProvider.overrideWithValue(monitor),
        fvmServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(container.dispose);
    await container.read(fvmControllerProvider.notifier).loadDevices();

    final error = StateError('daemon unavailable');
    monitor.fail!(error);
    monitor.fail!(error);
    expect(service.requests, hasLength(1));

    service.requests.single.completeError(TimeoutException('scan hung'));
    await Future<void>.delayed(Duration.zero);
    monitor.fail!(error);
    expect(service.requests, hasLength(2));
    const devices = [
      {'id': 'phone'},
    ];
    service.requests.last.complete(devices);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(fvmControllerProvider).devices, devices);
  });
  test(
    'legacy config defaults to automatic and device survives serialization',
    () {
      final project = FlutterProject.fromMap({'path': 'a'});
      expect(project.selectedDeviceId, isNull);
      expect(
        FlutterProject.fromMap(
          project.copyWith(selectedDeviceId: 'phone').toMap(),
        ).selectedDeviceId,
        'phone',
      );
    },
  );
  test(
    'projects remember independently and removed device persists automatic',
    () async {
      final repository = _Repository();
      final monitor = _Monitor();
      final container = ProviderContainer(
        overrides: [
          fvmControllerProvider.overrideWith(_Controller.new),
          projectRepositoryProvider.overrideWithValue(repository),
          flutterDeviceMonitorProvider.overrideWithValue(monitor),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(fvmControllerProvider.notifier);
      controller.selectDevice('phone');
      await controller.selectManagedProject('b');
      expect(container.read(fvmControllerProvider).selectedDeviceId, isNull);
      controller.selectDevice('desktop');
      await controller.selectManagedProject('a');
      expect(container.read(fvmControllerProvider).selectedDeviceId, 'phone');
      await controller.loadDevices();
      monitor.emit!([
        {'id': 'desktop'},
      ]);
      expect(container.read(fvmControllerProvider).selectedDeviceId, isNull);
      expect(
        repository.saved.firstWhere((p) => p.path == 'a').selectedDeviceId,
        isNull,
      );
      await controller.selectManagedProject('b');
      expect(container.read(fvmControllerProvider).selectedDeviceId, 'desktop');
      controller.selectDevice(null);
      expect(
        repository.saved.firstWhere((p) => p.path == 'b').selectedDeviceId,
        isNull,
      );
    },
  );
}
