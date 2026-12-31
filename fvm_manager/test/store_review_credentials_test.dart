import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_manager/src/data/store_review_credentials.dart';
import 'package:flutter_manager/src/data/store_review_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_store_keychain.dart';

void main() {
  const scope = '/项目/demo';
  const other = '/项目/other';
  const honor = ['honor-id', 'honor-secret'];
  const huawei = ['huawei-id', 'huawei-secret'];
  final prefix = sha256.convert(utf8.encode(scope)).toString();
  final merged = '$prefix.profile-v2';
  late FakeStoreKeychain keychain;
  StoreReviewCredentials open() => StoreReviewCredentials(keychain: keychain);

  void legacy(ReviewStore store, List<String> values) {
    keychain.items['$prefix.${store.name}'] = utf8.encode(jsonEncode(values));
  }

  setUp(() => keychain = FakeStoreKeychain());

  test(
    'read-only MCP access never migrates or prompts for legacy profiles',
    () async {
      legacy(ReviewStore.honor, honor);
      final credentials = open();
      expect((await credentials.readOnly(scope))[ReviewStore.honor], honor);
      expect(keychain.writes, isEmpty);
      expect(keychain.removals, isEmpty);
      expect(keychain.prompts, isEmpty);
      expect(keychain.items.containsKey(merged), isFalse);
      await credentials.load(scope);
      expect(keychain.items.containsKey(merged), isTrue);
      keychain.locked.add(merged);
      final locked = open();
      expect((await locked.readOnly(scope)).locked, isTrue);
      expect(keychain.prompts, isEmpty);
      await locked.authorize(scope);
      expect((await locked.readOnly(scope))[ReviewStore.honor], honor);
      expect(keychain.prompts, [merged]);
    },
  );

  test(
    'a locked merged profile stays silent until a single explicit grant',
    () async {
      for (final store in ReviewStore.values) {
        legacy(store, List.filled(store.credentialCount, 'stale'));
      }
      keychain.items[merged] = utf8.encode(jsonEncode({'honor': honor}));
      keychain.locked.add(merged);
      final vault = open();
      final reads = await Future.wait([vault.load(scope), vault.load(scope)]);
      final profile = reads.first;
      expect(reads.last, same(profile));
      expect(profile, isEmpty);
      expect(profile.hasSavedEntries, isTrue);
      expect(profile.locked, isTrue);
      expect(profile.pending, isEmpty);
      expect(ReviewStore.values.every(profile.needsAuthorization), isTrue);
      await vault.authorize(scope, store: ReviewStore.honor);
      await expectLater(
        vault.save(scope, ReviewStore.honor, honor),
        throwsA(isA<StoreAuthorizationRequired>()),
      );
      await expectLater(
        vault.remove(scope, ReviewStore.huawei),
        throwsA(isA<StoreAuthorizationRequired>()),
      );
      expect(keychain.reads, [merged]);
      expect(keychain.prompts, isEmpty);

      keychain.cancel = true;
      await expectLater(
        vault.authorize(scope),
        throwsA(isA<StoreAuthorizationRequired>()),
      );
      expect(await vault.load(scope), same(profile));
      expect(keychain.prompts, [merged]);
      expect(keychain.reads, [merged, merged]);

      keychain.cancel = false;
      await Future.wait([vault.authorize(scope), vault.authorize(scope)]);
      expect(await vault.load(scope), {ReviewStore.honor: honor});
      expect((await vault.load(scope)).locked, isFalse);
      await vault.authorize(scope);
      expect(keychain.prompts, [merged, merged]);
      expect(keychain.reads, [merged, merged, merged]);
      expect(keychain.writes, isEmpty);
      expect(keychain.removals, isEmpty);
    },
  );

  test(
    'legacy grants are independent and merge silently only after the last one',
    () async {
      legacy(ReviewStore.huawei, huawei);
      legacy(ReviewStore.honor, honor);
      legacy(ReviewStore.oppo, ['id', 'secret']);
      final original = {...keychain.items};
      keychain.locked.addAll(['$prefix.honor', '$prefix.huawei']);
      final vault = open();
      final partial = await vault.load(scope);
      expect(partial.keys, [ReviewStore.oppo]);
      expect(partial.pending, {ReviewStore.honor, ReviewStore.huawei});
      expect(partial.locked, isFalse);
      expect(partial.hasSavedEntries, isTrue);
      expect(keychain.reads, [
        merged,
        for (final store in ReviewStore.values) '$prefix.${store.name}',
      ]);
      expect(keychain.prompts, isEmpty);
      expect(keychain.writes, isEmpty);

      await vault.authorize(scope, store: ReviewStore.honor);
      final oneLeft = await vault.load(scope);
      expect(oneLeft[ReviewStore.honor], honor);
      expect(oneLeft.pending, {ReviewStore.huawei});
      expect(keychain.prompts, ['$prefix.honor']);
      expect(keychain.writes, isEmpty);

      keychain.cancel = true;
      await expectLater(
        vault.authorize(scope, store: ReviewStore.huawei),
        throwsA(isA<StoreAuthorizationRequired>()),
      );
      expect(await vault.load(scope), same(oneLeft));
      expect(keychain.prompts, ['$prefix.honor', '$prefix.huawei']);
      expect(keychain.items, original);

      keychain.cancel = false;
      await vault.authorize(scope, store: ReviewStore.huawei);
      final ready = await vault.load(scope);
      expect(ready.pending, isEmpty);
      expect(ready[ReviewStore.huawei], huawei);
      expect(ready[ReviewStore.honor], honor);
      expect(ready[ReviewStore.oppo], ['id', 'secret', '']);
      expect(keychain.prompts, [
        '$prefix.honor',
        '$prefix.huawei',
        '$prefix.huawei',
      ]);
      expect(keychain.writes, [merged]);
      expect(keychain.interactiveWrites, isEmpty);
      expect(keychain.removals, isEmpty);
      for (final item in original.entries) {
        expect(keychain.items[item.key], item.value);
      }
      keychain.reads.clear();
      expect(await open().load(scope), ready);
      expect(keychain.reads, [merged]);
    },
  );

  test(
    'six locked legacy stores do not queue new prompts or overwrite a denied entry',
    () async {
      for (final store in ReviewStore.values) {
        legacy(store, List.filled(store.credentialCount, store.name));
      }
      keychain.locked.addAll(keychain.items.keys);
      final vault = open();
      final initial = await vault.load(scope);
      expect(initial, isEmpty);
      expect(initial.pending, unorderedEquals(ReviewStore.values));
      expect(initial.hasSavedEntries, isTrue);
      expect(keychain.prompts, isEmpty);
      await Future.wait([
        for (final store in ReviewStore.values)
          vault.authorize(scope, store: store),
      ]);
      expect(keychain.prompts, ['$prefix.huawei']);
      expect((await vault.load(scope)).pending, hasLength(5));
      await expectLater(
        vault.remove(scope, ReviewStore.honor),
        throwsA(isA<StoreAuthorizationRequired>()),
      );
      await vault.save(scope, ReviewStore.huawei, huawei);
      expect(keychain.writes, ['$prefix.huawei']);
      expect(keychain.items.containsKey(merged), isFalse);
      expect(keychain.removals, isEmpty);
      expect((await vault.load(scope))[ReviewStore.huawei], huawei);
      expect(keychain.prompts, ['$prefix.huawei']);
    },
  );

  test(
    'six existing stores migrate together, then a cold load reads one item',
    () async {
      legacy(ReviewStore.huawei, huawei);
      legacy(ReviewStore.honor, honor);
      legacy(ReviewStore.oppo, ['oppo', 'secret', '/legacy/旧证明.pdf']);
      legacy(ReviewStore.vivo, ['vivo', 'secret']);
      legacy(ReviewStore.xiaomi, ['xiaomi', 'secret', 'pem']);
      legacy(ReviewStore.tencent, ['user', 'secret', 'app-id']);
      final original = {...keychain.items};
      final vault = open();
      final reads = await Future.wait([vault.load(scope), vault.load(scope)]);
      final profile = reads.first;
      expect(reads.last, same(profile));
      expect(profile.keys, unorderedEquals(ReviewStore.values));
      expect(profile[ReviewStore.honor], honor);
      expect(profile[ReviewStore.oppo], ['oppo', 'secret', '']);
      expect(profile[ReviewStore.vivo], ['vivo', 'secret', '', '', '', '', '']);
      expect(profile[ReviewStore.xiaomi], [
        'xiaomi',
        'secret',
        'pem',
        '',
        '',
        '',
      ]);
      expect(() => profile.remove(ReviewStore.honor), throwsUnsupportedError);
      expect(() => profile[ReviewStore.honor]!.clear(), throwsUnsupportedError);
      expect(keychain.reads, [merged, ...original.keys]);
      expect(keychain.writes, [merged]);
      expect(keychain.prompts, isEmpty);
      expect(keychain.interactiveWrites, isEmpty);
      expect(keychain.removals, isEmpty);
      for (final entry in original.entries) {
        expect(keychain.items[entry.key], entry.value);
      }

      keychain.reads.clear();
      expect(await vault.load(scope), same(profile));
      expect(keychain.reads, isEmpty);
      expect(await open().load(scope), profile);
      expect(keychain.reads, [merged]);
      expect(keychain.writes, [merged]);
    },
  );

  test(
    'unexpected legacy read error stops migration without partial state',
    () async {
      legacy(ReviewStore.huawei, huawei);
      legacy(ReviewStore.honor, honor);
      keychain.denied = '$prefix.honor';
      final vault = open();
      await expectLater(
        vault.load(scope),
        throwsA(isA<StoreReviewException>()),
      );
      expect(keychain.reads, [merged, '$prefix.huawei', '$prefix.honor']);
      expect(keychain.writes, isEmpty);
      expect(keychain.removals, isEmpty);
      keychain.denied = null;
      expect(await vault.load(scope), {
        ReviewStore.huawei: huawei,
        ReviewStore.honor: honor,
      });
      expect(keychain.writes, [merged]);
    },
  );

  test(
    'an inaccessible or invalid profile cannot fall back to legacy credentials',
    () async {
      legacy(ReviewStore.huawei, huawei);
      keychain.denied = merged;
      final vault = open();
      await expectLater(
        vault.load(scope),
        throwsA(isA<StoreReviewException>()),
      );
      keychain.denied = null;
      for (final invalid in ['[]', '{"honor":[1]}', '{"unknown":[]}']) {
        keychain.items[merged] = utf8.encode(invalid);
        await expectLater(
          vault.load(scope),
          throwsA(isA<StoreReviewException>()),
        );
      }
      expect(keychain.reads, List.filled(4, merged));
      expect(keychain.writes, isEmpty);
      expect(keychain.removals, isEmpty);
    },
  );

  test(
    'migration write failure preserves all old records for an explicit retry',
    () async {
      legacy(ReviewStore.honor, honor);
      keychain.refuseWrites = true;
      final vault = open();
      await expectLater(
        vault.load(scope),
        throwsA(isA<StoreReviewException>()),
      );
      expect(keychain.items.keys, ['$prefix.honor']);
      keychain.refuseWrites = false;
      expect(await vault.load(scope), {ReviewStore.honor: honor});
      expect(keychain.writes, [merged, merged]);
    },
  );

  test(
    'parallel edits share one profile without mixing projects or general settings',
    () async {
      final vault = open();
      await Future.wait([
        vault.save(scope, ReviewStore.huawei, huawei),
        vault.save(scope, ReviewStore.honor, honor),
        vault.save(other, ReviewStore.honor, ['other', 'token']),
        vault.save(defaultStoreCredentialScope, ReviewStore.honor, [
          'global',
          'token',
        ]),
      ]);
      expect(keychain.items, hasLength(3));
      keychain.reads.clear();
      final reopened = open();
      expect(await reopened.load(scope), {
        ReviewStore.huawei: huawei,
        ReviewStore.honor: honor,
      });
      expect((await reopened.load(other))[ReviewStore.honor], [
        'other',
        'token',
      ]);
      expect(
        (await reopened.load(defaultStoreCredentialScope))[ReviewStore.honor],
        ['global', 'token'],
      );
      expect(keychain.reads, hasLength(3));
      await reopened.save(scope, ReviewStore.honor, ['edited', 'token']);
      expect((await reopened.load(scope))[ReviewStore.honor], [
        'edited',
        'token',
      ]);
      expect(keychain.reads, hasLength(3));
      expect((await open().load(scope))[ReviewStore.huawei], huawei);
    },
  );

  test(
    'removing one store preserves the others and an empty profile stays empty',
    () async {
      legacy(ReviewStore.honor, honor);
      legacy(ReviewStore.huawei, huawei);
      final vault = open();
      await vault.remove(scope, ReviewStore.honor);
      expect(keychain.removals, ['$prefix.honor']);
      expect(await open().load(scope), {ReviewStore.huawei: huawei});
      await vault.remove(scope, ReviewStore.huawei);
      expect(keychain.removals, ['$prefix.honor', '$prefix.huawei']);
      legacy(ReviewStore.honor, honor);
      keychain.reads.clear();
      expect(await open().load(scope), isEmpty);
      expect(keychain.reads, [merged]);
    },
  );
}
