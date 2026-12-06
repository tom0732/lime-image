import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/win_native.dart';
import 'package:path/path.dart' as p;

/// 构造一个最小的 2x2 24bpp BMP 文件，供 WIC 剪贴板复制实测使用。
Uint8List _minimalBmp2x2() {
  final data = ByteData(54 + 16);
  // BITMAPFILEHEADER
  data.setUint8(0, 0x42); // 'B'
  data.setUint8(1, 0x4D); // 'M'
  data.setUint32(2, 70, Endian.little);
  data.setUint32(10, 54, Endian.little);
  // BITMAPINFOHEADER
  data.setUint32(14, 40, Endian.little);
  data.setInt32(18, 2, Endian.little);
  data.setInt32(22, 2, Endian.little);
  data.setUint16(26, 1, Endian.little);
  data.setUint16(28, 24, Endian.little);
  data.setUint32(34, 16, Endian.little);
  // 2 行像素（每行 6 字节 + 2 字节补齐 = 8 字节）
  for (var i = 54; i < 70; i++) {
    data.setUint8(i, 0x80);
  }
  return data.buffer.asUint8List();
}

void main() {
  final hasDll =
      Platform.isWindows &&
      (Platform.environment['LIME_NATIVE_DLL']?.isNotEmpty ?? false);

  test('WinNative loads lime_native.dll on Windows CI', () {
    if (!hasDll) return;
    expect(WinNative.isAvailable, isTrue);
  });

  test('moveToTrash returns false safely for missing file', () async {
    if (!WinNative.isAvailable) return;
    final missing = p.join(
      Directory.systemTemp.path,
      'limeimage_nonexistent_${DateTime.now().microsecondsSinceEpoch}.png',
    );
    expect(await WinNative.moveToTrash(missing), isFalse);
  });

  test('WinNative copies RGBA pixels and BMP file to clipboard', () async {
    if (!WinNative.isAvailable) return;
    final rgba = Uint8List.fromList(List<int>.filled(4 * 4 * 4, 255));
    expect(await WinNative.copyRgbaToClipboard(rgba, 4, 4), isTrue);

    final dir = await Directory.systemTemp.createTemp('lime_native_clip_');
    try {
      final bmp = File(p.join(dir.path, 'sample.bmp'));
      await bmp.writeAsBytes(_minimalBmp2x2());
      expect(await WinNative.copyFileImageToClipboard(bmp.path), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
