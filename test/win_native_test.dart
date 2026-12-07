import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/batch/engine/convert_engine.dart';
import 'package:limeimage/batch/engine/pixels.dart';
import 'package:limeimage/core/platform_ops.dart';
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

/// 构造合法 2x2 多帧 GIF89a（帧 0 全红 60ms，帧 1 偏移 (1,1) 局部绿 120ms）。
/// [corruptThirdFrame] 为 true 时追加一帧带非法 LZW 码且截断的第 3 帧。
Uint8List _animatedGif2x2({bool corruptThirdFrame = false}) {
  final b = BytesBuilder();
  // Header + Logical Screen Descriptor (2x2, 4-color global palette)
  b.add([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]);
  b.add([0x02, 0x00, 0x02, 0x00, 0x91, 0x00, 0x00]);
  // Global Color Table: 0=Red, 1=Green, 2=Blue, 3=Black
  b.add([255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0]);
  // NETSCAPE2.0 loop extension
  b.add([
    0x21, 0xFF, 0x0B, 0x4E, 0x45, 0x54, 0x53, 0x43, 0x41, 0x50, 0x45, 0x32, //
    0x2E, 0x30, 0x03, 0x01, 0x00, 0x00, 0x00,
  ]);
  // Frame 0: GCE (disposal=1, delay=6cs=60ms) + 2x2 solid color 0 (Red)
  b.add([0x21, 0xF9, 0x04, 0x04, 0x06, 0x00, 0x00, 0x00]);
  b.add([0x2C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00]);
  b.add([0x02, 0x03, 0x04, 0x00, 0x05, 0x00]);
  // Frame 1: GCE (disposal=1, delay=12cs=120ms) + 1x1 at (1,1) color 1 (Green)
  b.add([0x21, 0xF9, 0x04, 0x04, 0x0C, 0x00, 0x00, 0x00]);
  b.add([0x2C, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]);
  b.add([0x02, 0x02, 0x4C, 0x01, 0x00]);
  if (corruptThirdFrame) {
    // Frame 2: 头部合法但 LZW 出现越界非法码 (code=7 > avail=6) 且缺少结尾
    b.add([0x21, 0xF9, 0x04, 0x04, 0x0A, 0x00, 0x00, 0x00]);
    b.add([0x2C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00]);
    b.add([0x02, 0x03, 0x3C, 0x00, 0x00]);
  } else {
    b.addByte(0x3B);
  }
  return b.toBytes();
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

/// 构造最小未压缩 32bpp 顶向下 TGA（含 RGBA 像素）。
Uint8List _minimalTga32(int w, int h, List<int> rgba) {
  final out = BytesBuilder();
  // Header 18 bytes: type=2 (true-color), top-left origin (0x28 = 8-bit alpha + top)
  out.add([0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  out.add([w & 0xFF, (w >> 8) & 0xFF, h & 0xFF, (h >> 8) & 0xFF]);
  out.add([32, 0x28]);
  for (var i = 0; i < w * h; i++) {
    final r = rgba[i * 4];
    final g = rgba[i * 4 + 1];
    final b = rgba[i * 4 + 2];
    final a = rgba[i * 4 + 3];
    out.add([b, g, r, a]);
  }
  return out.toBytes();
}

/// 构造最小标准 4 通道 QOI（覆盖 RGBA + RUN + INDEX）。
Uint8List _minimalQoi2x2() {
  final out = BytesBuilder();
  out.add('qoif'.codeUnits);
  out.add([0, 0, 0, 2, 0, 0, 0, 2, 4, 0]);
  // px0: RGBA(200, 100, 50, 128)
  out.add([0xFF, 200, 100, 50, 128]);
  // px1: RUN 1 (重复 px0)
  out.add([0xC0]);
  // px2: RGBA(10, 20, 30, 255)
  out.add([0xFF, 10, 20, 30, 255]);
  // px3: INDEX(px0)
  final idx0 = (200 * 3 + 100 * 5 + 50 * 7 + 128 * 11) % 64;
  out.add([idx0]);
  out.add([0, 0, 0, 0, 0, 0, 0, 1]);
  return out.toBytes();
}

/// 构造最小 Radiance HDR (2x2 未压缩 RGBE)。
Uint8List _minimalHdr2x2() {
  final out = BytesBuilder();
  out.add('#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 2 +X 2\n'.codeUnits);
  // 4 个像素 RGBE = (128, 200, 64, 129)
  for (var i = 0; i < 4; i++) {
    out.add([128, 200, 64, 129]);
  }
  return out.toBytes();
}

/// 构造最小未压缩 32-bit float OpenEXR (2x2 RGB)。
Uint8List _minimalExr2x2() {
  final hdr = BytesBuilder();
  void addStr(BytesBuilder b, String s) {
    b.add(s.codeUnits);
    b.addByte(0);
  }

  void addI32(BytesBuilder b, int v) {
    final bd = ByteData(4);
    bd.setInt32(0, v, Endian.little);
    b.add(bd.buffer.asUint8List());
  }

  void addF32(BytesBuilder b, double v) {
    final bd = ByteData(4);
    bd.setFloat32(0, v, Endian.little);
    b.add(bd.buffer.asUint8List());
  }

  void addAttr(String name, String type, Uint8List val) {
    addStr(hdr, name);
    addStr(hdr, type);
    addI32(hdr, val.length);
    hdr.add(val);
  }

  hdr.add([0x76, 0x2F, 0x31, 0x01, 2, 0, 0, 0]);
  final ch = BytesBuilder();
  for (final c in ['B', 'G', 'R']) {
    addStr(ch, c);
    addI32(ch, 2); // FLOAT
    ch.add([0, 0, 0, 0]);
    addI32(ch, 1);
    addI32(ch, 1);
  }
  ch.addByte(0);
  addAttr('channels', 'chlist', ch.toBytes());
  addAttr('compression', 'compression', Uint8List.fromList([0]));
  final box = BytesBuilder();
  addI32(box, 0);
  addI32(box, 0);
  addI32(box, 1);
  addI32(box, 1);
  final boxBytes = box.toBytes();
  addAttr('dataWindow', 'box2i', boxBytes);
  addAttr('displayWindow', 'box2i', boxBytes);
  addAttr('lineOrder', 'lineOrder', Uint8List.fromList([0]));
  final f1 = BytesBuilder();
  addF32(f1, 1.0);
  addAttr('pixelAspectRatio', 'float', f1.toBytes());
  final v2 = BytesBuilder();
  addF32(v2, 0.0);
  addF32(v2, 0.0);
  addAttr('screenWindowCenter', 'v2f', v2.toBytes());
  addAttr('screenWindowWidth', 'float', f1.toBytes());
  hdr.addByte(0);

  final hdrBytes = hdr.toBytes();
  const scanlineSize = 8 + 3 * 2 * 4;
  final off0 = hdrBytes.length + 16;
  final off1 = off0 + scanlineSize;
  final out = BytesBuilder();
  out.add(hdrBytes);
  final offs = ByteData(16);
  offs.setUint64(0, off0, Endian.little);
  offs.setUint64(8, off1, Endian.little);
  out.add(offs.buffer.asUint8List());

  for (var y = 0; y < 2; y++) {
    addI32(out, y);
    addI32(out, 3 * 2 * 4);
    for (final v in [0.5, 0.5, 1.5, 1.5, 1.0, 1.0]) {
      addF32(out, v);
    }
  }
  return out.toBytes();
}

/// 构造最小 2x2 8-bit RGB 未压缩合并图 PSD（无 8BIM 缩略图）。
Uint8List _minimalPsd2x2(int r, int g, int b) {
  final out = BytesBuilder();
  void u16(int v) => out.add([(v >> 8) & 0xFF, v & 0xFF]);
  void u32(int v) {
    out.add([(v >> 24) & 0xFF, (v >> 16) & 0xFF]);
    out.add([(v >> 8) & 0xFF, v & 0xFF]);
  }

  out.add('8BPS'.codeUnits);
  u16(1);
  out.add(List<int>.filled(6, 0));
  u16(3); // RGB
  u32(2); // h
  u32(2); // w
  u16(8); // depth
  u16(3); // mode = RGB
  u32(0); // ColorModeData
  u32(0); // ImageResources
  u32(0); // LayerAndMask
  u16(0); // Raw compression
  out.add([r, r, r, r, g, g, g, g, b, b, b, b]);
  return out.toBytes();
}

Uint8List _minimalPpmP6(int w, int h, int r, int g, int b) {
  final out = BytesBuilder();
  out.add('P6\n$w $h\n255\n'.codeUnits);
  for (var i = 0; i < w * h; i++) {
    out.add([r, g, b]);
  }
  return out.toBytes();
}

Uint8List _minimalPamP7(int w, int h, int r, int g, int b, int a) {
  final out = BytesBuilder();
  final lines = [
    'P7',
    'WIDTH $w',
    'HEIGHT $h',
    'DEPTH 4',
    'MAXVAL 255',
    'TUPLTYPE RGB_ALPHA',
    'ENDHDR',
    '',
  ];
  out.add(lines.join('\n').codeUnits);
  for (var i = 0; i < w * h; i++) {
    out.add([r, g, b, a]);
  }
  return out.toBytes();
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

  test('decodeImageFile decodes TGA/EXR/HDR/QOI/PNM/PSD and scales', () async {
    if (!WinNative.isAvailable) return;
    final dir = await Directory.systemTemp.createTemp('lime_native_dec_');
    try {
      final tga = File(p.join(dir.path, 'a.tga'));
      final tgaPx = [200, 100, 50, 128, 200, 100, 50, 128];
      tga.writeAsBytesSync(_minimalTga32(2, 1, tgaPx));
      final dtga = await WinNative.decodeImageFile(tga.path, formatHint: 1);
      expect(dtga, isNotNull);
      expect((dtga!.width, dtga.height), (2, 1));
      expect(dtga.bgra.sublist(0, 4), [25, 50, 100, 128]);

      final qoi = File(p.join(dir.path, 'b.qoi'));
      qoi.writeAsBytesSync(_minimalQoi2x2());
      final dqoi = await WinNative.decodeImageFile(qoi.path, formatHint: 6);
      expect(dqoi, isNotNull);
      expect((dqoi!.width, dqoi.height), (2, 2));
      expect(dqoi.bgra.sublist(0, 4), [25, 50, 100, 128]);
      expect(dqoi.bgra.sublist(4, 8), [25, 50, 100, 128]);
      expect(dqoi.bgra.sublist(8, 12), [30, 20, 10, 255]);
      expect(dqoi.bgra.sublist(12, 16), [25, 50, 100, 128]);

      final hdr = File(p.join(dir.path, 'c.hdr'));
      hdr.writeAsBytesSync(_minimalHdr2x2());
      final dhdr = await WinNative.decodeImageFile(hdr.path, formatHint: 3);
      expect(dhdr, isNotNull);
      expect((dhdr!.width, dhdr.height), (2, 2));
      expect(dhdr.bgra[3], 255);
      expect(dhdr.bgra[1], greaterThan(dhdr.bgra[0]));

      final exr = File(p.join(dir.path, 'd.exr'));
      exr.writeAsBytesSync(_minimalExr2x2());
      final dexr = await WinNative.decodeImageFile(exr.path, formatHint: 2);
      expect(dexr, isNotNull);
      expect((dexr!.width, dexr.height), (2, 2));
      expect(dexr.bgra[3], 255);
      expect(dexr.bgra[1], greaterThan(dexr.bgra[0]));

      final psd = File(p.join(dir.path, 'e.psd'));
      psd.writeAsBytesSync(_minimalPsd2x2(180, 90, 45));
      final dpsd = await WinNative.decodeImageFile(psd.path, formatHint: 4);
      expect(dpsd, isNotNull);
      expect((dpsd!.width, dpsd.height), (2, 2));
      expect(dpsd.bgra.sublist(0, 4), [45, 90, 180, 255]);

      final p3 = File(p.join(dir.path, 'f.ppm'));
      p3.writeAsStringSync('P3\n# comment\n2 1\n255\n10 20 30 40 50 60\n');
      final dp3 = await WinNative.decodeImageFile(p3.path, formatHint: 5);
      expect(dp3, isNotNull);
      expect((dp3!.width, dp3.height), (2, 1));
      expect(dp3.bgra, [30, 20, 10, 255, 60, 50, 40, 255]);

      final pam = File(p.join(dir.path, 'g.pam'));
      pam.writeAsBytesSync(_minimalPamP7(2, 1, 200, 100, 50, 128));
      final dpam = await WinNative.decodeImageFile(pam.path, formatHint: 5);
      expect(dpam, isNotNull);
      expect(dpam!.bgra.sublist(0, 4), [25, 50, 100, 128]);

      final p6 = File(p.join(dir.path, 'h.ppm'));
      p6.writeAsBytesSync(_minimalPpmP6(16, 8, 120, 80, 40));
      final scaled = await WinNative.decodeImageFile(
        p6.path,
        formatHint: 5,
        targetWidth: 8,
      );
      expect(scaled, isNotNull);
      expect((scaled!.width, scaled.height), (8, 4));
      expect((scaled.naturalWidth, scaled.naturalHeight), (16, 8));

      final engine = ConvertEngine(ffmpegPath: p.join(dir.path, 'no_ff.exe'));
      final src = await engine.load(qoi.path);
      expect((src.pix.width, src.pix.height), (2, 2));
      expect(src.pix.data.sublist(8, 12), [30, 20, 10, 255]);

      final missing = p.join(dir.path, 'missing.qoi');
      expect(await WinNative.decodeImageFile(missing), isNull);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('native pixel ops match Dart reference bit-for-bit', () {
    if (!WinNative.isAvailable) return;
    // 选素数尺寸 97x73 (= 7081 > 4096) 同时检验 32x32 分块余数与自动分派阈值
    const w = 97;
    const h = 73;
    const n = w * h;
    final raw = Uint8List(n * 4);
    for (var i = 0; i < n; i++) {
      final a = i % 256;
      final r = ((i * 37) % 256) * a ~/ 255;
      final g = ((i * 73 + 11) % 256) * a ~/ 255;
      final b = ((i * 131 + 29) % 256) * a ~/ 255;
      raw[i * 4] = b;
      raw[i * 4 + 1] = g;
      raw[i * 4 + 2] = r;
      raw[i * 4 + 3] = a;
    }
    final pix = Pix(w, h, raw);

    for (var code = 1; code <= 8; code++) {
      final expected = orientDart(pix, code);
      final actual = orient(pix, code);
      expect((actual.width, actual.height), (expected.width, expected.height));
      expect(actual.data, expected.data, reason: 'orient code=$code');
    }

    for (final bg in [0xFFFFFFFF, 0xFF123456, 0xFF000000]) {
      final expected = flattenDart(pix, bg);
      final actual = flatten(pix, bg);
      expect(actual.data, expected.data, reason: 'flatten bg=$bg');
    }

    expect(unpremultiplied(pix), unpremultipliedDart(pix));

    final swapA = Uint8List.fromList(raw);
    final swapB = Uint8List.fromList(raw);
    rgbaToBgraInPlace(swapA);
    rgbaToBgraInPlaceDart(swapB);
    expect(swapA, swapB);

    // 构造四周留白 + 容差微扰边框的 97x73 图像验证 trimBounds
    final bordered = Uint8List(n * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final off = (y * w + x) * 4;
        final inside = x >= 11 && x <= 82 && y >= 7 && y <= 61;
        if (inside) {
          bordered[off] = 20;
          bordered[off + 1] = 40;
          bordered[off + 2] = 220;
          bordered[off + 3] = 255;
        } else {
          final jitter = (x == 0 && y == 0) ? 0 : ((x + y) % 3);
          bordered[off] = 240 + jitter;
          bordered[off + 1] = 240 + jitter;
          bordered[off + 2] = 240 + jitter;
          bordered[off + 3] = 255;
        }
      }
    }
    final bPix = Pix(w, h, bordered);
    final r0 = trimBounds(bPix, 0, 0);
    final d0 = trimBoundsDart(bPix, 0, 0);
    expect((r0.x, r0.y, r0.w, r0.h), (d0.x, d0.y, d0.w, d0.h));

    final r5 = trimBounds(bPix, 5, 3);
    final d5 = trimBoundsDart(bPix, 5, 3);
    expect((r5.x, r5.y, r5.w, r5.h), (d5.x, d5.y, d5.w, d5.h));
    expect((r5.x, r5.y, r5.w, r5.h), (8, 4, 78, 61));

    final solid = Pix.blank(w, h);
    final rs = trimBounds(solid, 0, 0);
    final ds = trimBoundsDart(solid, 0, 0);
    expect((rs.x, rs.y, rs.w, rs.h), (ds.x, ds.y, ds.w, ds.h));
  });

  test('PlatformOps 动图剪贴板路由与 Windows CF_HDROP 读写往返', () async {
    expect(PlatformOps.shouldCopyAsFileDrop('a.gif'), isTrue);
    expect(PlatformOps.shouldCopyAsFileDrop('A.GIF'), isTrue);
    expect(PlatformOps.shouldCopyAsFileDrop('a.webp', animated: true), isTrue);
    expect(PlatformOps.shouldCopyAsFileDrop('a.png', animated: true), isTrue);
    expect(PlatformOps.shouldCopyAsFileDrop('a.png'), isFalse);
    expect(PlatformOps.shouldCopyAsFileDrop('a.jpg'), isFalse);

    if (!WinNative.isAvailable) return;
    final dir = await Directory.systemTemp.createTemp('lime_native_hdrop_');
    try {
      final gif = File(p.join(dir.path, 'anim.gif'));
      await gif.writeAsBytes(_animatedGif2x2());
      expect(
        await PlatformOps.copyImageToClipboard(gif.path, animated: true),
        isTrue,
      );
      final clipPath = await WinNative.getClipboardFilePath();
      expect(clipPath, isNotNull);
      expect(p.equals(clipPath!, p.absolute(gif.path)), isTrue);

      final missing = p.join(dir.path, 'missing.gif');
      expect(await WinNative.copyFileDropToClipboard(missing), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('WinNative 多帧 GIF 画布合成与末帧损坏容错', () async {
    if (!WinNative.isAvailable) return;
    final dir = await Directory.systemTemp.createTemp('lime_native_gif_');
    try {
      final okGif = File(p.join(dir.path, 'ok.gif'));
      await okGif.writeAsBytes(_animatedGif2x2());
      final decoded = WinNative.decodeGifFileInCurrentIsolate(
        okGif.path,
        maxFrames: 10,
      );
      expect(decoded, isNotNull);
      expect(decoded!.frames.length, 2);
      expect((decoded.width, decoded.height), (2, 2));
      expect(decoded.delaysMs, [60, 120]);
      // 帧 0：全红 (PBGRA = 0, 0, 255, 255)
      expect(decoded.frames[0].sublist(0, 4), [0, 0, 255, 255]);
      expect(decoded.frames[0].sublist(12, 16), [0, 0, 255, 255]);
      // 帧 1：(0,0) 保留帧 0 红色，(1,1) 局部叠加绿色
      expect(decoded.frames[1].sublist(0, 4), [0, 0, 255, 255]);
      expect(decoded.frames[1].sublist(12, 16), [0, 255, 0, 255]);

      final badGif = File(p.join(dir.path, 'corrupt_tail.gif'));
      await badGif.writeAsBytes(_animatedGif2x2(corruptThirdFrame: true));
      final recovered = WinNative.decodeGifFileInCurrentIsolate(
        badGif.path,
        maxFrames: 10,
      );
      expect(recovered, isNotNull);
      expect(recovered!.frames.length, greaterThanOrEqualTo(2));
      expect(recovered.frames[0].sublist(0, 4), [0, 0, 255, 255]);
      expect(recovered.frames[1].sublist(12, 16), [0, 255, 0, 255]);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
