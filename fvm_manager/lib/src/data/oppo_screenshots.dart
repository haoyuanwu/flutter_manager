part of 'store_review_service.dart';

extension _OppoScreenshots on _Oppo {
  static const _limit = 1000000;

  Future<String> _prepareScreenshots(String urls, String field) async {
    final pictures = urls.split(',').map((url) => url.trim()).toList();
    for (var i = 0; i < pictures.length; i++) {
      final label = 'OPPO $field 第 ${i + 1} 张截图';
      final uri = Uri.tryParse(pictures[i]);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        throw StoreReviewException('$label 地址无效，请在官网更换');
      }
      final bytes = await _downloadPicture(uri.replace(scheme: 'https'), label);
      if (bytes.length < _limit) continue;

      final folder = await Directory.systemTemp.createTemp('oppo-picture-');
      try {
        final source = await File(
          '${folder.path}/original',
        ).writeAsBytes(bytes);
        final photo = File('${folder.path}/screenshot.jpg');
        await _compressPicture(source, photo, label);
        final uploaded = await _uploadResource(photo, 'photo');
        pictures[i] = _required(uploaded['url'], '$label 上传地址');
      } on ProcessException {
        throw StoreReviewException('$label 压缩工具不可用，请在官网换成小于 1 MB 的图片');
      } finally {
        await folder.delete(recursive: true);
      }
    }
    return pictures.join(',');
  }

  Future<Uint8List> _downloadPicture(Uri uri, String label) async {
    try {
      final response = await http.getUri<ResponseBody>(
        uri,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
        ),
      );
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.data!.stream.timeout(
        const Duration(seconds: 30),
      )) {
        if (bytes.length + chunk.length > 20 * 1024 * 1024) {
          throw StoreReviewException('$label 超过 20 MB，请在官网更换');
        }
        bytes.add(chunk);
      }
      if (bytes.isNotEmpty) return bytes.takeBytes();
    } on Exception catch (error) {
      if (error is StoreReviewException) rethrow;
    }
    throw StoreReviewException('$label 下载失败，请检查网络或官网截图');
  }

  Future<void> _compressPicture(File source, File photo, String label) async {
    final runner = ProcessRunner();
    for (final quality in [92, 82, 70, 55, 40, 25]) {
      final ProcessRunResult result;
      if (Platform.isMacOS) {
        result = await runner.run(
          executable: '/usr/bin/sips',
          arguments: [
            '-s',
            'format',
            'jpeg',
            '-s',
            'formatOptions',
            '$quality',
            source.path,
            '--out',
            photo.path,
          ],
          timeout: const Duration(seconds: 20),
        );
      } else if (Platform.isWindows) {
        result = await runner.run(
          executable: 'powershell.exe',
          arguments: ['-NoProfile', '-NonInteractive', '-Command', _encodeJpeg],
          environment: {
            'OPPO_SOURCE': source.path,
            'OPPO_JPEG': photo.path,
            'OPPO_QUALITY': '$quality',
          },
          timeout: const Duration(seconds: 20),
        );
      } else {
        break;
      }
      if (result.exitCode != 0 || !await photo.exists()) break;
      final size = await photo.length();
      if (size > 0 && size < _limit) return;
    }
    throw StoreReviewException('$label 压缩失败，请在官网换成小于 1 MB 的 JPG 或 PNG');
  }

  static const _encodeJpeg = r'''
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$image = [System.Drawing.Image]::FromFile($env:OPPO_SOURCE)
try {
  $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
    Where-Object { $_.MimeType -eq 'image/jpeg' }
  $parameters = [System.Drawing.Imaging.EncoderParameters]::new(1)
  $parameters.Param[0] = [System.Drawing.Imaging.EncoderParameter]::new(
    [System.Drawing.Imaging.Encoder]::Quality, [long]$env:OPPO_QUALITY)
  $image.Save($env:OPPO_JPEG, $codec, $parameters)
} finally {
  $image.Dispose()
}
''';
}
