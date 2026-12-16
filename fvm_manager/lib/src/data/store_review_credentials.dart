import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import 'store_review_service.dart';

const defaultStoreCredentialScope = '';

class StoreReviewCredentials {
  StoreReviewCredentials();

  static const _service = 'com.flutter-manager.store-review';
  late final DynamicLibrary _keychain = DynamicLibrary.open(
    '/System/Library/Frameworks/Security.framework/Security',
  );
  late final DynamicLibrary _core = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );

  String _key(String scope, ReviewStore store) =>
      '${sha256.convert(utf8.encode(scope))}.${store.name}';

  Future<Map<ReviewStore, List<String>>> load(String scope) async {
    final result = <ReviewStore, List<String>>{};
    for (final store in ReviewStore.values) {
      final key = _key(scope, store);
      final data = Platform.isMacOS
          ? await _loadMacCredential(key)
          : await _readProtectedFile(key);
      if (data == null) continue;
      final values = store.expandCredentials(
        (jsonDecode(utf8.decode(data)) as List).cast<String>(),
      );
      // Older profiles stored an optional local PDF path after the API credentials.
      if (store == ReviewStore.oppo &&
          values.last.toLowerCase().endsWith('.pdf')) {
        values[2] = '';
      }
      result[store] = List.unmodifiable(values);
    }
    return Map.unmodifiable(result);
  }

  Future<void> save(
    String scope,
    ReviewStore store,
    List<String> values,
  ) async {
    if (!store.acceptsCredentials(values)) {
      throw const StoreReviewException('请填写完整的平台 API 凭证');
    }
    final key = _key(scope, store);
    final data = utf8.encode(jsonEncode(values));
    if (Platform.isMacOS) {
      await _saveMacCredential(key, data);
    } else {
      final file = _protectedFile(key);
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
    final key = _key(scope, store);
    if (Platform.isMacOS) {
      await _removeMacCredential(key);
    } else {
      final file = _protectedFile(key);
      if (await file.exists()) await file.delete();
    }
  }

  static Future<Uint8List?> _loadMacCredential(String key) =>
      Isolate.run(() => StoreReviewCredentials()._readKeychain(key));

  static Future<void> _saveMacCredential(String key, Uint8List data) =>
      Isolate.run(() => StoreReviewCredentials()._writeKeychain(key, data));

  static Future<void> _removeMacCredential(String key) =>
      Isolate.run(() => StoreReviewCredentials()._deleteKeychain(key));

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
