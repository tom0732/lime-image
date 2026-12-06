import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/win_native.dart';
import 'package:path/path.dart' as p;

/// 构造一个最小的 2x2 24bpp BMP 文件，供 WIC 剪贴板与尺寸探测实测使用。
Uint8List _minimalBmp(int w, int h) {
  final rowBytes = ((w * 3 + 3) ~/ 4) * 4;
  final pixelBytes = rowBytes * h;
  final total = 54 + pixelBytes;
  final data = ByteData(total);
  // BITMAPFILEHEADER
  data.setUint8(0, 0x42); // 'B'
  data.setUint8(1, 0x4D); // 'M'
  data.setUint32(2, total, Endian.little);
  data.setUint32(10, 54, Endian.little);
  // BITMAPINFOHEADER
  data.setUint32(14, 40, Endian.little);
  data.setInt32(18, w, Endian.little);
  data.setInt32(22, h, Endian.little);
  data.setUint16(26, 1, Endian.little);
  data.setUint16(28, 24, Endian.little);
  data.setUint32(34, pixelBytes, Endian.little);
  for (var i = 54; i < total; i++) {
    data.setUint8(i, 0x80);
  }
  return data.buffer.asUint8List();
}

/// 构造最小 PNG 文件头（含 IHDR 宽高），供尺寸探测使用。
Uint8List _minimalPngHeader(int w, int h) {
  final data = ByteData(33);
  final sig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (var i = 0; i < sig.length; i++) {
    data.setUint8(i, sig[i]);
  }
  data.setUint32(8, 13, Endian.big); // IHDR len
  // 'IHDR'
  data.setUint8(12, 0x49);
  data.setUint8(13, 0x48);
  data.setUint8(14, 0x44);
  data.setUint8(15, 0x52);
  data.setUint32(16, w, Endian.big);
  data.setUint32(20, h, Endian.big);
  data.setUint8(24, 8);
  data.setUint8(25, 6);
  return data.buffer.asUint8List();
}

/// 构造最小 GIF89a 文件头。
Uint8List _minimalGifHeader(int w, int h) {
  final data = ByteData(16);
  const sig = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61];
  for (var i = 0; i < sig.length; i++) {
    data.setUint8(i, sig[i]);
  }
  data.setUint16(6, w, Endian.little);
  data.setUint16(8, h, Endian.little);
  return data.buffer.asUint8List();
}

/// 构造最小 JPEG（SOI + SOF0 + EOI）。
Uint8List _minimalJpeg(int w, int h) {
  final b = BytesBuilder();
  b.add([0xFF, 0xD8]);
  b.add([0xFF, 0xC0, 0x00, 0x11, 0x08]);
  b.add([(h >> 8) & 0xFF, h & 0xFF]);
  b.add([(w >> 8) & 0xFF, w & 0xFF]);
  b.add([0x03, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1]);
  b.add([0xFF, 0xD9]);
  return b.toBytes();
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
    final ts = DateTime.now().microsecondsSinceEpoch;
    final missing = p.join(
      Directory.systemTemp.path,
      'limeimage_nonexistent_$ts.png',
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
      await bmp.writeAsBytes(_minimalBmp(2, 2));
      expect(await WinNative.copyFileImageToClipboard(bmp.path), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('scanDirectory returns size, modifiedMs and filters properly', () async {
    if (!WinNative.isAvailable) return;
    final dir = await Directory.systemTemp.createTemp('lime_native_scan_');
    try {
      final sub = Directory(p.join(dir.path, 'sub'));
      sub.createSync();
      final f1 = File(p.join(dir.path, 'a.png'));
      f1.writeAsBytesSync(_minimalPngHeader(10, 20));
      final f2 = File(p.join(dir.path, 'b.jpg'));
      f2.writeAsBytesSync(_minimalJpeg(30, 40));
      File(p.join(dir.path, 'note.txt')).writeAsStringSync('ignore');
      final hidden = File(p.join(dir.path, '.hidden.png'));
      hidden.writeAsBytesSync(_minimalPngHeader(5, 5));
      final fSub = File(p.join(sub.path, 'c.bmp'));
      fSub.writeAsBytesSync(_minimalBmp(4, 6));

      final flatOff = await WinNative.scanDirectory(
        dir.path,
        recursive: false,
        includeHidden: false,
        extensions: {'.png', '.jpg', '.bmp'},
      );
      expect(flatOff, isNotNull);
      expect(flatOff!.length, 2);
      final byName = <String, NativeDirEntry>{};
      for (final e in flatOff) {
        byName[p.basename(e.path)] = e;
      }
      expect(byName.keys, containsAll(<String>['a.png', 'b.jpg']));
      expect(byName['a.png']!.size, f1.lengthSync());
      expect(byName['b.jpg']!.size, f2.lengthSync());
      expect(byName['a.png']!.modifiedMs, greaterThan(0));

      final recHidden = await WinNative.scanDirectory(
        dir.path,
        recursive: true,
        includeHidden: true,
        extensions: {'.png', '.jpg', '.bmp'},
      );
      expect(recHidden, isNotNull);
      expect(recHidden!.length, 4);
      expect(recHidden.any((e) => p.equals(e.path, fSub.path)), isTrue);
      expect(recHidden.any((e) => p.basename(e.path) == '.hidden.png'), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('naturalCompareSync and sortNaturalIndices match Explorer', () async {
    if (!WinNative.isAvailable) return;
    expect(WinNative.naturalCompareSync('img2.jpg', 'img10.jpg')!, lessThan(0));

    final names = ['img10.jpg', 'img2.jpg', 'img1.jpg', 'a.png'];
    final ascIdx = WinNative.sortNaturalIndicesSync(names, ascending: true);
    expect(ascIdx, isNotNull);
    final actualAsc = ascIdx!.map((i) => names[i]).toList();
    expect(actualAsc, ['a.png', 'img1.jpg', 'img2.jpg', 'img10.jpg']);

    final descIdx = WinNative.sortNaturalIndicesSync(names, ascending: false);
    final actualDesc = descIdx!.map((i) => names[i]).toList();
    expect(actualDesc, ['img10.jpg', 'img2.jpg', 'img1.jpg', 'a.png']);

    final large = List<String>.generate(300, (i) => 'page_${300 - i}.png');
    final largeIdx = await WinNative.sortNaturalIndices(large, ascending: true);
    expect(largeIdx, isNotNull);
    expect(largeIdx!.length, 300);
    expect(large[largeIdx.first], 'page_1.png');
    expect(large[largeIdx.last], 'page_300.png');
  });

  test('probeImageSizesBatch probes multi-format dimensions', () async {
    if (!WinNative.isAvailable) return;
    final dir = await Directory.systemTemp.createTemp('lime_native_probe_');
    try {
      final png = File(p.join(dir.path, '1.png'));
      png.writeAsBytesSync(_minimalPngHeader(17, 29));
      final gif = File(p.join(dir.path, '2.gif'));
      gif.writeAsBytesSync(_minimalGifHeader(12, 34));
      final bmp = File(p.join(dir.path, '3.bmp'));
      bmp.writeAsBytesSync(_minimalBmp(8, 14));
      final jpg = File(p.join(dir.path, '4.jpg'));
      jpg.writeAsBytesSync(_minimalJpeg(64, 48));
      final bad = File(p.join(dir.path, '5.png'));
      bad.writeAsBytesSync([1, 2, 3, 4]);
      final missing = p.join(dir.path, 'missing.png');

      final paths = [png.path, gif.path, bmp.path, jpg.path, bad.path, missing];
      final sizes = await WinNative.probeImageSizesBatch(paths);
      expect(sizes, [(17, 29), (12, 34), (8, 14), (64, 48), (0, 0), (0, 0)]);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('getShellThumbnail handles cache misses safely', () async {
    if (!WinNative.isAvailable) return;
    final ts = DateTime.now().microsecondsSinceEpoch;
    final missing = p.join(
      Directory.systemTemp.path,
      'limeimage_thumb_missing_$ts.png',
    );
    final miss = await WinNative.getShellThumbnail(
      missing,
      128,
      cacheOnly: true,
    );
    expect(miss, isNull);

    final dir = await Directory.systemTemp.createTemp('lime_native_thumb_');
    try {
      final bmp = File(p.join(dir.path, 's.bmp'));
      bmp.writeAsBytesSync(_minimalBmp(32, 32));
      final res = await WinNative.getShellThumbnail(
        bmp.path,
        128,
        cacheOnly: true,
      );
      if (res != null) {
        expect(res.width, greaterThan(0));
        expect(res.height, greaterThan(0));
        expect(res.bgra.length, res.width * res.height * 4);
      }
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
