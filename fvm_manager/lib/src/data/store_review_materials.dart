part of 'store_review_service.dart';

// Both stores accept a JSON string, but the structures are unrelated.
String? storeTestAccountError(ReviewStore store, String input) {
  if (input.trim().isEmpty) return null;
  final Object? value;
  try {
    value = jsonDecode(input);
  } on FormatException {
    return '测试账号需要有效的 JSON';
  }
  bool filled(Object? field) => field is String && field.trim().isNotEmpty;
  if (store == ReviewStore.vivo) {
    if (value is! List ||
        value.isEmpty ||
        value.length > 5 ||
        value.any(
          (item) =>
              item is! Map ||
              !filled(item['testAccount']) ||
              !filled(item['testPassword']),
        )) {
      return '请填写 1 至 5 组 testAccount 和 testPassword 的 JSON 数组';
    }
    return null;
  }
  final zh = _map(value)['zh_CN'];
  if (zh is! Map ||
      !zh.containsKey('accounts') && !zh.containsKey('auditNotes')) {
    return 'zh_CN 需要包含 accounts 数组或 auditNotes，不能使用旧版字符串';
  }
  final notes = zh['auditNotes'];
  if (zh.containsKey('auditNotes') &&
      (notes is! String || notes.runes.length > 500)) {
    return 'auditNotes 需要是 500 字以内的文本';
  }
  if (!zh.containsKey('accounts')) return null;
  final accounts = zh['accounts'];
  if (accounts is! List || accounts.length > 5) {
    return 'accounts 需要是数组，最多 5 组测试账号';
  }
  for (final account in accounts) {
    if (account is! Map ||
        account['t'] is! int ||
        !{1, 2}.contains(account['t'])) {
      return '登录方式 t 请填写数字 1 或 2';
    }
    for (final field in ['a', 'p', 'c']) {
      final text = account[field];
      if (account.containsKey(field) &&
          (text is! String || text.runes.length > 50)) {
        return '测试账号中的 $field 需要是 50 字以内的文本';
      }
    }
    if (filled(account['a']) != filled(account['p'])) {
      return '账号与密码或手机号与验证码需要成对填写';
    }
  }
  return null;
}

bool _validPrivacyUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null &&
      const {'http', 'https'}.contains(uri.scheme) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !RegExp(r'\s').hasMatch(url);
}

Future<bool> _isStoreImage(File file) async {
  final header = await file
      .openRead(0, 8)
      .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
  final png = header.length == 8 && base64Encode(header) == 'iVBORw0KGgo=';
  final jpeg =
      header.length >= 3 &&
      header[0] == 255 &&
      header[1] == 216 &&
      header[2] == 255;
  return png && file.path.toLowerCase().endsWith('.png') ||
      jpeg && RegExp(r'\.jpe?g$', caseSensitive: false).hasMatch(file.path);
}
