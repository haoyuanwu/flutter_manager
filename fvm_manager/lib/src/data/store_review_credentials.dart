import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import 'store_review_service.dart';

const defaultStoreCredentialScope = '';

/// Only the entries that may be used right now are visible to store APIs.
class StoreCredentialProfile
    extends UnmodifiableMapView<ReviewStore, List<String>> {
  StoreCredentialProfile(
    Map<ReviewStore, List<String>> available, {
    this.locked = false,
    Set<ReviewStore> pending = const {},
  }) : pending = Set.unmodifiable(pending),
       super(Map.unmodifiable(available));

  final bool locked;
  final Set<ReviewStore> pending;
  bool get hasSavedEntries => locked || pending.isNotEmpty || isNotEmpty;
  bool needsAuthorization(ReviewStore store) =>
      locked || pending.contains(store);
}

class StoreAuthorizationRequired extends StoreReviewException {
  const StoreAuthorizationRequired() : super('尚未授权访问钥匙串');
}

class StoreReviewCredentials {
  StoreReviewCredentials({StoreReviewKeychain? keychain})
    : _keychain = keychain ?? (Platform.isMacOS ? StoreReviewKeychain() : null);

  final StoreReviewKeychain? _keychain;
  final _profiles = <String, Future<StoreCredentialProfile>>{};
  bool _authorizing = false;

  String _scopeId(String scope) =>
      sha256.convert(utf8.encode(scope)).toString();

  String _key(String scope, ReviewStore store) =>
      '${_scopeId(scope)}.${store.name}';

  String _profileKey(String scope) => '${_scopeId(scope)}.profile-v2';

  List<String> _values(ReviewStore store, Object? data) {
    if (data is! List || data.any((value) => value is! String)) {
      throw const StoreReviewException('商店凭证格式无法读取');
    }
    final values = store.expandCredentials(List<String>.from(data));
    // Older OPPO profiles stored an optional local PDF path here.
    if (store == ReviewStore.oppo &&
        values.last.toLowerCase().endsWith('.pdf')) {
      values[2] = '';
    }
    return List.unmodifiable(values);
  }

  Future<StoreCredentialProfile> load(String scope) {
    if (_keychain == null) return _readSeparateEntries(scope);
    return _profiles[scope] ?? _track(scope, _readProfile(scope));
  }

  /// MCP queries must never prompt, migrate legacy credentials or write them.
  /// Reuse an already authorized profile, without populating the UI's cache.
  Future<StoreCredentialProfile> readOnly(String scope) {
    if (_keychain == null) return _readSeparateEntries(scope);
    return _profiles[scope] ?? _readProfile(scope, migrate: false);
  }

  // Share each project's in-flight read and last successful result with both
  // pages. Failed reads are only retried by an explicit provider invalidation.
  Future<StoreCredentialProfile> _track(
    String scope,
    Future<StoreCredentialProfile> pending, {
    Future<StoreCredentialProfile>? restore,
  }) async {
    _profiles[scope] = pending;
    try {
      return await pending;
    } catch (_) {
      // A queued edit can also fail because the preceding operation failed.
      // In that case never retain the failed Future as a cached profile.
      if (restore != null) {
        try {
          await restore;
        } catch (_) {
          restore = null;
        }
      }
      if (identical(_profiles[scope], pending)) {
        if (restore == null) {
          _profiles.remove(scope);
        } else {
          _profiles[scope] = restore;
        }
      }
      rethrow;
    }
  }

  Future<StoreCredentialProfile> _readSeparateEntries(String scope) async {
    final result = <ReviewStore, List<String>>{};
    final pending = <ReviewStore>{};
    for (final store in ReviewStore.values) {
      final key = _key(scope, store);
      try {
        final data = await (_keychain?.read(key) ?? _readProtectedFile(key));
        if (data != null) {
          result[store] = _values(store, jsonDecode(utf8.decode(data)));
        }
      } on StoreAuthorizationRequired {
        // Each legacy item has its own ACL. Never prompt in this loop.
        pending.add(store);
      }
    }
    return StoreCredentialProfile(result, pending: pending);
  }

  Future<StoreCredentialProfile> _readProfile(
    String scope, {
    bool migrate = true,
  }) async {
    final Uint8List? data;
    try {
      data = await _keychain!.read(_profileKey(scope));
    } on StoreAuthorizationRequired {
      // A locked profile is authoritative. Never read its legacy copies.
      return StoreCredentialProfile(const {}, locked: true);
    }
    if (data != null) return _decodeProfile(data);
    final legacy = await _readSeparateEntries(scope);
    if (migrate && legacy.isNotEmpty && legacy.pending.isEmpty) {
      await _writeProfile(scope, legacy, migrating: true);
    }
    return legacy;
  }

  StoreCredentialProfile _decodeProfile(Uint8List data) {
    final entries = jsonDecode(utf8.decode(data));
    if (entries is! Map<String, dynamic>) {
      throw const StoreReviewException('商店凭证格式无法读取');
    }
    final result = <ReviewStore, List<String>>{};
    final stores = ReviewStore.values.asNameMap();
    for (final entry in entries.entries) {
      final store = stores[entry.key];
      if (store == null) throw const StoreReviewException('商店凭证版本暂不支持');
      result[store] = _values(store, entry.value);
    }
    return StoreCredentialProfile(result);
  }

  /// The only interactive read. The caller picks one specific locked item.
  Future<void> authorize(String scope, {ReviewStore? store}) async {
    if (_keychain == null || _authorizing) return;
    _authorizing = true;
    try {
      final previous = load(scope);
      final pending = previous.then((current) async {
        if (store == null
            ? !current.locked
            : !current.pending.contains(store)) {
          return current;
        }
        final key = store == null ? _profileKey(scope) : _key(scope, store);
        final data = await _keychain.read(key, allowInteraction: true);
        if (data == null) {
          throw const StoreReviewException('凭证已移除，请重新加载');
        }
        if (store == null) return _decodeProfile(data);
        final next = StoreCredentialProfile({
          ...current,
          store: _values(store, jsonDecode(utf8.decode(data))),
        }, pending: {...current.pending}..remove(store));
        if (next.pending.isEmpty) {
          await _writeProfile(scope, next, migrating: true);
        }
        return next;
      });
      // Cancelling one authorization must not lose the other unlocked stores.
      await _track(scope, pending, restore: previous);
    } finally {
      _authorizing = false;
    }
  }

  Future<void> _writeProfile(
    String scope,
    Map<ReviewStore, List<String>> profile, {
    required bool migrating,
  }) => _keychain!.write(
    _profileKey(scope),
    utf8.encode(
      jsonEncode({
        for (final entry in profile.entries) entry.key.name: entry.value,
      }),
    ),
    allowInteraction: !migrating,
  );

  Future<void> _updateProfile(
    String scope,
    ReviewStore store,
    List<String>? values,
  ) async {
    // Chain writes for one scope so concurrent edits cannot lose a store.
    final previous = load(scope);
    final pending = previous.then((current) async {
      if (current.needsAuthorization(store)) {
        throw const StoreAuthorizationRequired();
      }
      final next = {...current};
      if (values == null) {
        if (next.remove(store) == null) return current;
        // Only an explicit removal also deletes that store's legacy copy.
        await _keychain!.remove(_key(scope, store));
      } else {
        next[store] = values;
        if (current.pending.isNotEmpty) {
          // Until all legacy entries are accessible, edit only this one.
          await _keychain!.write(
            _key(scope, store),
            utf8.encode(jsonEncode(values)),
            allowInteraction: true,
          );
        }
      }
      // An empty merged record is authoritative, even after the last removal.
      if (current.pending.isEmpty) {
        await _writeProfile(scope, next, migrating: false);
      }
      return StoreCredentialProfile(next, pending: current.pending);
    });
    await _track(scope, pending, restore: previous);
  }

  Future<void> save(
    String scope,
    ReviewStore store,
    List<String> values,
  ) async {
    if (!store.acceptsCredentials(values)) {
      throw const StoreReviewException('请填写完整的平台 API 凭证');
    }
    if (_keychain != null) {
      await _updateProfile(scope, store, _values(store, values));
    } else {
      final data = utf8.encode(jsonEncode(values));
      final file = _protectedFile(_key(scope, store));
      await file.parent.create(recursive: true);
      final temp = await file.parent.createTemp('.write-');
      try {
        final pending = File('${temp.path}/credential');
        await pending.writeAsBytes(_dpapi(data, protect: true), flush: true);
        await pending.rename(file.path);
      } finally {
        await temp.delete(recursive: true);
      }
    }
  }

  Future<void> remove(String scope, ReviewStore store) async {
    if (_keychain != null) {
      await _updateProfile(scope, store, null);
    } else {
      final file = _protectedFile(_key(scope, store));
      if (await file.exists()) await file.delete();
    }
  }

  File _protectedFile(String key) {
    if (!Platform.isWindows) {
      throw const StoreReviewException('此系统暂不支持保存商店凭证');
    }
    final home = Platform.environment['LOCALAPPDATA'];
    if (home == null) throw const StoreReviewException('无法确定本地用户数据目录');
    return File('$home/FlutterManager/store_review/$key.dpapi');
  }

  Future<Uint8List?> _readProtectedFile(String key) async {
    final file = _protectedFile(key);
    if (!await file.exists()) return null;
    return _dpapi(await file.readAsBytes(), protect: false);
  }
}

class StoreReviewKeychain {
  static const _service = 'com.flutter-manager.store-review';
  late final DynamicLibrary _keychain = DynamicLibrary.open(
    '/System/Library/Frameworks/Security.framework/Security',
  );
  late final DynamicLibrary _core = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );

  // Security.framework's interaction flag is shared. Serialize the operations
  // so another project or an explicit grant cannot race with its restoration.
  static Future<void> _queue = Future.value();

  static Future<T> _run<T>(
    T Function(StoreReviewKeychain) action, {
    required bool allowInteraction,
  }) {
    final work = _queue.then(
      (_) => Isolate.run(() {
        final vault = StoreReviewKeychain();
        return allowInteraction
            ? action(vault)
            : vault._withoutInteraction(() => action(vault));
      }),
    );
    _queue = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return work;
  }

  T _withoutInteraction<T>(T Function() action) => using((arena) {
    final getAllowed = _keychain
        .lookupFunction<
          Int32 Function(Pointer<Uint8>),
          int Function(Pointer<Uint8>)
        >('SecKeychainGetUserInteractionAllowed');
    final setAllowed = _keychain
        .lookupFunction<Int32 Function(Uint8), int Function(int)>(
          'SecKeychainSetUserInteractionAllowed',
        );
    final previous = arena<Uint8>();
    _checkKeychain(getAllowed(previous));
    if (previous.value == 0) return action();
    _checkKeychain(setAllowed(0));
    try {
      return action();
    } finally {
      _checkKeychain(setAllowed(previous.value));
    }
  });

  Future<Uint8List?> read(String key, {bool allowInteraction = false}) => _run(
    (vault) => vault._readKeychain(key),
    allowInteraction: allowInteraction,
  );

  Future<void> write(
    String key,
    Uint8List data, {
    bool allowInteraction = false,
  }) => _run(
    (vault) => vault._writeKeychain(key, data),
    allowInteraction: allowInteraction,
  );

  Future<void> remove(String key) =>
      _run((vault) => vault._deleteKeychain(key), allowInteraction: true);

  void _deleteKeychain(String key) {
    using((arena) {
      final item = arena<Pointer<Void>>();
      final status = _find(key, arena, item: item);
      if (status == -25300) return;
      _checkKeychain(status);
      try {
        final delete = _keychain
            .lookupFunction<
              Int32 Function(Pointer<Void>),
              int Function(Pointer<Void>)
            >('SecKeychainItemDelete');
        _checkKeychain(delete(item.value));
      } finally {
        _release(item.value);
      }
    });
  }

  int _find(
    String key,
    Arena arena, {
    Pointer<Uint32>? length,
    Pointer<Pointer<Void>>? data,
    Pointer<Pointer<Void>>? item,
  }) {
    final find = _keychain
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Uint32,
            Pointer<Utf8>,
            Uint32,
            Pointer<Utf8>,
            Pointer<Uint32>,
            Pointer<Pointer<Void>>,
            Pointer<Pointer<Void>>,
          ),
          int Function(
            Pointer<Void>,
            int,
            Pointer<Utf8>,
            int,
            Pointer<Utf8>,
            Pointer<Uint32>,
            Pointer<Pointer<Void>>,
            Pointer<Pointer<Void>>,
          )
        >('SecKeychainFindGenericPassword');
    return find(
      nullptr,
      _service.length,
      _service.toNativeUtf8(allocator: arena),
      key.length,
      key.toNativeUtf8(allocator: arena),
      length ?? nullptr,
      data ?? nullptr,
      item ?? nullptr,
    );
  }

  void _checkKeychain(int code) {
    // errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed,
    // errSecUserCanceled. None of these statuses means the item is absent.
    if (code == -25308 || code == -25315 || code == -25293 || code == -128) {
      throw const StoreAuthorizationRequired();
    }
    if (code != 0) throw StoreReviewException('无法访问 macOS 钥匙串（错误 $code）');
  }

  void _release(Pointer<Void> object) =>
      _core.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('CFRelease')(object);

  Uint8List? _readKeychain(String key) => using((arena) {
    final length = arena<Uint32>();
    final data = arena<Pointer<Void>>();
    final status = _find(key, arena, length: length, data: data);
    if (status == -25300) return null;
    _checkKeychain(status);
    try {
      return Uint8List.fromList(
        data.value.cast<Uint8>().asTypedList(length.value),
      );
    } finally {
      _keychain.lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Void>)
      >('SecKeychainItemFreeContent')(nullptr, data.value);
    }
  });

  void _writeKeychain(String key, Uint8List bytes) => using((arena) {
    final item = arena<Pointer<Void>>();
    final data = arena<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final status = _find(key, arena, item: item);
    if (status == -25300) {
      final add = _keychain
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Uint32,
              Pointer<Utf8>,
              Uint32,
              Pointer<Utf8>,
              Uint32,
              Pointer<Void>,
              Pointer<Pointer<Void>>,
            ),
            int Function(
              Pointer<Void>,
              int,
              Pointer<Utf8>,
              int,
              Pointer<Utf8>,
              int,
              Pointer<Void>,
              Pointer<Pointer<Void>>,
            )
          >('SecKeychainAddGenericPassword');
      _checkKeychain(
        add(
          nullptr,
          _service.length,
          _service.toNativeUtf8(allocator: arena),
          key.length,
          key.toNativeUtf8(allocator: arena),
          bytes.length,
          data.cast(),
          nullptr,
        ),
      );
      return;
    }
    _checkKeychain(status);
    try {
      final replace = _keychain
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Void>, int, Pointer<Void>)
          >('SecKeychainItemModifyAttributesAndData');
      _checkKeychain(replace(item.value, nullptr, bytes.length, data.cast()));
    } finally {
      _release(item.value);
    }
  });
}

final class _DataBlob extends Struct {
  @Uint32()
  external int length;
  external Pointer<Uint8> data;
}

Uint8List _dpapi(Uint8List bytes, {required bool protect}) => using((arena) {
  final library = DynamicLibrary.open('crypt32.dll');
  final input = arena<_DataBlob>();
  final output = arena<_DataBlob>();
  final buffer = arena<Uint8>(bytes.length);
  buffer.asTypedList(bytes.length).setAll(0, bytes);
  input.ref
    ..data = buffer
    ..length = bytes.length;
  // The second argument is a null description for protect and a null output
  // description pointer for unprotect. Both are passed as null.
  final operation = library
      .lookupFunction<
        Int32 Function(
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<Void>,
          Uint32,
          Pointer<_DataBlob>,
        ),
        int Function(
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<Void>,
          int,
          Pointer<_DataBlob>,
        )
      >(protect ? 'CryptProtectData' : 'CryptUnprotectData');
  const forbidUi = 1;
  if (operation(input, nullptr, nullptr, nullptr, nullptr, forbidUi, output) ==
      0) {
    throw const StoreReviewException('无法访问 Windows 用户凭证保护服务');
  }
  try {
    return Uint8List.fromList(output.ref.data.asTypedList(output.ref.length));
  } finally {
    DynamicLibrary.open('kernel32.dll').lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('LocalFree')(output.ref.data.cast());
  }
});
