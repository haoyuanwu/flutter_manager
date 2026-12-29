import 'dart:io';

import 'process_runner.dart';

class KeystoreReadException implements Exception {
  const KeystoreReadException(this.message, {this.promptForPassword = false});

  final String message;
  final bool promptForPassword;

  @override
  String toString() => message;
}

class SigningInfo {
  const SigningInfo({
    required this.fileName,
    required this.filePath,
    this.certificateAlias,
    this.issuer,
    this.subject,
    this.validFrom,
    this.validTo,
    this.serialNumber,
    this.sha1,
    this.sha256,
    this.md5,
    this.version,
    this.keystorePasswordOmitted = false,
  });

  final String fileName;
  final String filePath;
  final String? certificateAlias;
  final String? issuer;
  final String? subject;
  final String? validFrom;
  final String? validTo;
  final String? serialNumber;
  final String? sha1;
  final String? sha256;
  final String? md5;
  final String? version;
  final bool keystorePasswordOmitted;
}

class SigningInfoService {
  SigningInfoService(this._processRunner);

  final ProcessRunner _processRunner;

  Future<SigningInfo> extractFromApk(String apkPath) async {
    final file = File(apkPath);
    if (!await file.exists()) {
      throw Exception('APK 文件不存在: $apkPath');
    }

    final fileName = apkPath.split(Platform.pathSeparator).last;

    // 使用 apksigner 获取签名信息（如果可用）
    // 否则使用 keytool 尝试读取
    try {
      return await _extractUsingKeytool(apkPath, fileName);
    } catch (e) {
      // 如果 keytool 失败，尝试使用 jarsigner
      return await _extractUsingJarsigner(apkPath, fileName);
    }
  }

  Future<SigningInfo> extractFromJks(String jksPath, {String? password}) async {
    final file = File(jksPath);
    if (!await file.exists()) {
      throw KeystoreReadException('密钥库文件不存在：$jksPath');
    }
    if (await file.length() == 0) {
      throw const KeystoreReadException('密钥库文件为空，请重新选择文件。');
    }

    final fileName = jksPath.split(Platform.pathSeparator).last;
    final storePassword = password ?? '';
    final hasPassword = storePassword.isNotEmpty;
    const passwordKey = 'FVM_MANAGER_KEYSTORE_PASSWORD';
    final ProcessRunResult result;
    try {
      // 不指定文件类型，由 keytool 按内容识别。留空时结束输入以预览公开证书。
      result = await _processRunner.run(
        executable: 'keytool',
        arguments: [
          '-J-Duser.language=en',
          '-J-Duser.country=US',
          '-J-Dfile.encoding=UTF-8',
          '-list',
          '-v',
          '-keystore',
          jksPath,
          if (hasPassword) ...['-storepass:env', passwordKey],
        ],
        environment: hasPassword ? {passwordKey: storePassword} : null,
        closeStdin: true,
        timeout: const Duration(seconds: 30),
      );
    } on ProcessException {
      throw const KeystoreReadException('无法启动 keytool，请检查 JDK 安装和 PATH 设置。');
    }

    if (result.timedOut) {
      throw const KeystoreReadException('读取密钥库超时，请检查文件是否可访问后重试。');
    }
    if (result.exitCode != 0) {
      throw _keystoreError(result, hasPassword: hasPassword);
    }

    final info = _parseKeytoolOutput(
      result.stdout,
      fileName,
      jksPath,
      passwordOmitted: !hasPassword,
    );
    // 部分受保护的密钥库在未解密证书时仍会返回成功和别名。
    if (info.sha256 == null && info.sha1 == null && info.md5 == null) {
      if (!hasPassword) throw _passwordNeeded;
      throw const KeystoreReadException('密钥库中未找到可读取的签名证书，请核对文件。');
    }
    return info;
  }

  static const _passwordNeeded = KeystoreReadException(
    '未能读取公开证书，请填写密钥库密码后重新读取。',
    promptForPassword: true,
  );

  KeystoreReadException _keystoreError(
    ProcessRunResult result, {
    required bool hasPassword,
  }) {
    // keytool 常将异常写入 stdout，而 stderr 可能只有密码提示或警告。
    final output = '${result.stdout}\n${result.stderr}'.trim();
    final lower = output.toLowerCase();
    if (lower.contains('password was incorrect') ||
        lower.contains('password is incorrect') ||
        lower.contains('tampered with') ||
        lower.contains('unrecoverablekeyexception') ||
        lower.contains('failed to decrypt')) {
      if (!hasPassword) return _passwordNeeded;
      return const KeystoreReadException(
        '密钥库密码不正确或文件已损坏。请核对密钥库密码后重新读取。',
        promptForPassword: true,
      );
    }
    if (lower.contains('unrecognized keystore format') ||
        lower.contains('invalid keystore format') ||
        lower.contains('not a keystore')) {
      return const KeystoreReadException('无法识别密钥库格式，请选择有效的 JKS 或 PKCS12 密钥库。');
    }
    if (lower.contains('unable to locate a java runtime')) {
      return const KeystoreReadException('找不到 Java 运行环境，请检查 JDK 安装和 PATH 设置。');
    }

    final lines = output
        .split('\n')
        .map((line) => line.trim())
        .where(
          (line) =>
              line.isNotEmpty &&
              !line.startsWith('Picked up ') &&
              !line.startsWith('Enter keystore password:'),
        );
    final reason =
        lines.where((line) => line.startsWith('keytool error:')).firstOrNull ??
        lines.firstOrNull ??
        'keytool 退出码 ${result.exitCode}';
    return KeystoreReadException('读取密钥库失败：$reason');
  }

  Future<SigningInfo> _extractUsingKeytool(
    String filePath,
    String fileName,
  ) async {
    final result = await _processRunner.run(
      executable: 'keytool',
      arguments: ['-printcert', '-jarfile', filePath],
    );

    if (result.exitCode != 0) {
      throw Exception('keytool 失败');
    }

    return _parseCertificateOutput(result.stdout, fileName, filePath);
  }

  Future<SigningInfo> _extractUsingJarsigner(
    String filePath,
    String fileName,
  ) async {
    final result = await _processRunner.run(
      executable: 'jarsigner',
      arguments: ['-verify', '-verbose', '-certs', filePath],
    );

    // jarsigner 返回 0 表示验证成功
    if (result.exitCode != 0 &&
        !result.stdout.toString().contains('verified')) {
      throw Exception('jarsigner 失败: ${result.stderr}');
    }

    return _parseJarsignerOutput(result.stdout, fileName, filePath);
  }

  SigningInfo _parseCertificateOutput(
    String output,
    String fileName,
    String filePath,
  ) {
    final lines = output.split('\n');
    String? owner;
    String? issuer;
    String? serialNumber;
    String? sha256;
    String? sha1;
    String? md5;
    String? validFrom;
    String? validTo;
    String? version;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();

      if (line.startsWith('Owner:') || line.startsWith('所有者:')) {
        owner = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.startsWith('Issuer:') || line.startsWith('发布者:')) {
        issuer = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.startsWith('Serial number:') || line.startsWith('序列号:')) {
        serialNumber = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.startsWith('Valid from:') || line.startsWith('有效期从:')) {
        // 下一行包含有效期信息
        if (i + 1 < lines.length) {
          final dateLine = lines[i + 1].trim();
          final untilIndex = dateLine.indexOf('until');
          if (untilIndex == -1) {
            // 中文格式
            final zhUntilIndex = dateLine.indexOf('至');
            if (zhUntilIndex != -1) {
              validFrom = dateLine.substring(0, zhUntilIndex).trim();
              validTo = dateLine.substring(zhUntilIndex + 1).trim();
            }
          } else {
            validFrom = dateLine.substring(0, untilIndex).trim();
            validTo = dateLine.substring(untilIndex + 5).trim();
          }
        }
      } else if (line.contains('SHA256:') || line.contains('SHA-256:')) {
        sha256 = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.contains('SHA1:') || line.contains('SHA-1:')) {
        sha1 = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.contains('MD5:')) {
        md5 = line.substring(line.indexOf(':') + 1).trim();
      } else if (line.startsWith('Certificate fingerprints') ||
          line.startsWith('证书指纹')) {
        // 下面几行包含指纹信息
        for (var j = i + 1; j < lines.length && j < i + 10; j++) {
          final fingerprintLine = lines[j].trim();
          if (fingerprintLine.contains('SHA-256:') ||
              fingerprintLine.contains('SHA256:')) {
            sha256 = fingerprintLine
                .substring(fingerprintLine.indexOf(':') + 1)
                .trim();
          } else if (fingerprintLine.contains('SHA-1:') ||
              fingerprintLine.contains('SHA1:')) {
            sha1 = fingerprintLine
                .substring(fingerprintLine.indexOf(':') + 1)
                .trim();
          } else if (fingerprintLine.contains('MD5:')) {
            md5 = fingerprintLine
                .substring(fingerprintLine.indexOf(':') + 1)
                .trim();
          }
        }
      } else if (line.contains('Certificate version') ||
          line.startsWith('证书版本')) {
        version = line.substring(line.indexOf(':') + 1).trim();
      }
    }

    return SigningInfo(
      fileName: fileName,
      filePath: filePath,
      certificateAlias: owner,
      issuer: issuer,
      subject: owner,
      validFrom: validFrom,
      validTo: validTo,
      serialNumber: serialNumber,
      sha1: sha1?.replaceAll(':', '').toUpperCase(),
      sha256: sha256?.replaceAll(':', '').toUpperCase(),
      md5: md5?.replaceAll(':', '').toUpperCase(),
      version: version,
    );
  }

  SigningInfo _parseKeytoolOutput(
    String output,
    String fileName,
    String filePath, {
    required bool passwordOmitted,
  }) {
    String? alias;
    String? owner;
    String? issuer;
    String? serialNumber;
    String? sha256;
    String? sha1;
    String? md5;
    String? validFrom;
    String? validTo;
    String? version;

    for (final line in output.split('\n')) {
      final separator = line.indexOf(':');
      if (separator < 0) continue;
      final label = line.substring(0, separator).trim();
      final value = line.substring(separator + 1).trim();
      if (value.isEmpty) continue;
      switch (label) {
        case 'Alias name' || '别名':
          alias = value;
        case 'Owner' || '所有者':
          owner = value;
        case 'Issuer' || '发布者':
          issuer = value;
        case 'Serial number' || '序列号':
          serialNumber = value;
        case 'Valid from' || '有效期从':
          final dates = value.split(RegExp(r'\s+(?:until:|至)\s+'));
          if (dates.length == 2) {
            validFrom = dates.first;
            validTo = dates.last;
          }
        case 'Version' || '证书版本':
          version = value;
        case 'SHA-256' || 'SHA256':
          sha256 = value;
        case 'SHA-1' || 'SHA1':
          sha1 = value;
        case 'MD5':
          md5 = value;
      }
    }

    return SigningInfo(
      fileName: fileName,
      filePath: filePath,
      certificateAlias: alias,
      keystorePasswordOmitted: passwordOmitted,
      issuer: issuer,
      subject: owner,
      validFrom: validFrom,
      validTo: validTo,
      serialNumber: serialNumber,
      sha1: sha1?.replaceAll(':', '').toUpperCase(),
      sha256: sha256?.replaceAll(':', '').toUpperCase(),
      md5: md5?.replaceAll(':', '').toUpperCase(),
      version: version,
    );
  }

  SigningInfo _parseJarsignerOutput(
    String output,
    String fileName,
    String filePath,
  ) {
    final lines = output.split('\n');
    String? owner;
    String? sha1;
    String? sha256;
    String? md5;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();

      // jarsigner 输出格式
      if (line.startsWith('X.509') || line.contains('CN=')) {
        // 证书信息行
        final cnMatch = RegExp(r'CN=([^,\]]+)').firstMatch(line);
        if (cnMatch != null) {
          owner ??= cnMatch.group(1);
        }
      }

      // 尝试提取指纹
      if (line.contains('SHA-256:') || line.contains('SHA256:')) {
        sha256 = _extractFingerprint(line);
      } else if (line.contains('SHA-1:') || line.contains('SHA1:')) {
        sha1 = _extractFingerprint(line);
      } else if (line.contains('MD5:')) {
        md5 = _extractFingerprint(line);
      }
    }

    return SigningInfo(
      fileName: fileName,
      filePath: filePath,
      subject: owner,
      sha1: sha1,
      sha256: sha256,
      md5: md5,
    );
  }

  String? _extractFingerprint(String line) {
    final colonIndex = line.indexOf(':');
    if (colonIndex == -1) return null;
    final fingerprint = line.substring(colonIndex + 1).trim();
    return fingerprint.replaceAll(':', '').toUpperCase();
  }
}
