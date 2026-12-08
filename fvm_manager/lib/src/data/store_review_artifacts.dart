import 'apk_signing_service.dart';
import 'distribution_service.dart';
import 'store_review_service.dart';

class StoreReviewArtifacts {
  const StoreReviewArtifacts(this._distribution, this._signing);

  final DistributionService _distribution;
  final ApkSigningService _signing;

  Future<Map<String, Map<ReviewStore, ApkInfo>>> scan(
    String projectPath,
  ) async {
    final files = await _distribution.scanArtifacts(
      projectPath,
      deduplicate: false,
    );
    final result = <String, Map<ReviewStore, ApkInfo>>{};
    for (final file in files) {
      if (file.type != DistributionArtifactType.apk) continue;
      final nameTokens = _tokens(file.name);
      if (nameTokens.contains('debug') ||
          nameTokens.contains('profile') ||
          nameTokens.contains('unsigned')) {
        continue;
      }
      // Prefer embedded channel metadata. File names supplement APKs built
      // with Flutter flavors that do not add a CHANNEL_NAME manifest entry.
      final named = _store(nameTokens);
      final apk = await _signing.extractApkInfo(file.path);
      final embedded = _store(_tokens(apk.channel));
      if (embedded != null && named != null && embedded != named) continue;
      final store = embedded ?? named;
      if (store == null ||
          !ReviewArtifact.isPackageName(apk.packageName) ||
          apk.versionName.isEmpty ||
          (int.tryParse(apk.versionCode) ?? 0) <= 0) {
        continue;
      }
      final channels = result.putIfAbsent(apk.versionName, () => {});
      final existing = channels[store];
      if (existing == null ||
          int.parse(apk.versionCode) > int.parse(existing.versionCode)) {
        channels[store] = apk;
      }
    }
    return result;
  }

  static Set<String> _tokens(String value) => value
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
      .toSet();

  static ReviewStore? _store(Set<String> tokens) {
    const aliases = {
      ReviewStore.huawei: {'huawei', 'appgallery', 'hw', '华为'},
      ReviewStore.honor: {'honor', '荣耀'},
      ReviewStore.oppo: {'oppo', 'heytap', '欧珀'},
      ReviewStore.vivo: {'vivo', '维沃'},
      ReviewStore.xiaomi: {'xiaomi', 'mi', '小米'},
      ReviewStore.tencent: {
        'tencent',
        'qq',
        'yingyongbao',
        'yyb',
        '应用宝',
        '腾讯应用宝',
      },
    };
    final matches = aliases.entries.where(
      (entry) => tokens.intersection(entry.value).isNotEmpty,
    );
    return matches.length == 1 ? matches.single.key : null;
  }
}
