import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_manager/src/data/store_review_credentials.dart';
import 'package:flutter_manager/src/data/store_review_service.dart';

/// All operations stay in memory. An interactive read grants only that read.
class FakeStoreKeychain extends StoreReviewKeychain {
  final items = <String, Uint8List>{};
  final reads = <String>[];
  final writes = <String>[];
  final removals = <String>[];
  final locked = <String>{};
  final prompts = <String>[];
  final interactiveWrites = <String>[];
  Completer<void>? grant;
  bool cancel = false;
  String? denied;
  bool refuseWrites = false;

  @override
  Future<Uint8List?> read(String key, {bool allowInteraction = false}) async {
    reads.add(key);
    if (allowInteraction) {
      prompts.add(key);
      await grant?.future;
    }
    if (locked.contains(key) && (!allowInteraction || cancel)) {
      throw const StoreAuthorizationRequired();
    }
    if (key == denied) throw const StoreReviewException('无法访问钥匙串');
    return items[key];
  }

  @override
  Future<void> write(
    String key,
    Uint8List data, {
    bool allowInteraction = false,
  }) async {
    writes.add(key);
    if (allowInteraction) interactiveWrites.add(key);
    if (refuseWrites) throw const StoreReviewException('保存失败');
    items[key] = data;
  }

  @override
  Future<void> remove(String key) async {
    removals.add(key);
    items.remove(key);
  }
}
