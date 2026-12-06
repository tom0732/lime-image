import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:exif/exif.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/decoders/format_sniffer.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:path/path.dart' as p;

Uint8List _buildTiffWithOrientation(
  int? orientation, {
  required Endian endian,
}) {
  final little = endian == Endian.little;
  final hasTag = orientation != null;
  final count = hasTag ? 1 : 0;
  final total = 8 + 2 + count * 12 + 4;
  final bd = ByteData(total);
  if (little) {
    bd.setUint8(0, 0x49);
    bd.setUint8(1, 0x49);
  } else {
    bd.setUint8(0, 0x4D);
    bd.setUint8(1, 0x4D);
  }
  bd.setUint16(2, 42, endian);
  bd.setUint32(4, 8, endian);
  bd.setUint16(8, count, endian);
  if (hasTag) {
    bd.setUint16(10, 0x0112, endian); // Orientation
    bd.setUint16(12, 3, endian); // SHORT
    bd.setUint32(14, 1, endian);
    bd.setUint16(18, orientation, endian);
  }
  return bd.buffer.asUint8List();
}

Uint8List _buildJpegWithApp1(
  Uint8List tiff, {
  bool withXmpBefore = false,
  bool extraFfPadding = false,
}) {
  final out = BytesBuilder();
  out.add([0xFF, 0xD8]); // SOI
  if (withXmpBefore) {
    final xmp = 'http://ns.adobe.com/xap/1.0/\x00<xmp/>'.codeUnits;
    final len = 2 + xmp.length;
    out.add([0xFF, 0xE1, (len >> 8) & 0xFF, len & 0xFF]);
    out.add(xmp);
  }
  if (extraFfPadding) {
    out.add([0xFF, 0xFF]);
  }
  final app1Payload = <int>[0x45, 0x78, 0x69, 0x66, 0x00, 0x00, ...tiff];
  final segLen = 2 + app1Payload.length;
  out.add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF]);
  out.add(app1Payload);
  out.add([0xFF, 0xDA, 0x00, 0x08, 1, 1, 0, 0, 63, 0]); // SOS
  out.add([0xFF, 0xD9]);
  return out.toBytes();
}

Uint8List _buildWebp({
  bool withVp8x = true,
  bool exifFlag = true,
  Uint8List? exifPayload,
  int paddingBytesBeforeExif = 0,
}) {
  final chunks = BytesBuilder();
  if (withVp8x) {
    chunks.add('VP8X'.codeUnits);
    chunks.add([10, 0, 0, 0]);
    chunks.add([exifFlag ? 0x08 : 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  }
  if (paddingBytesBeforeExif > 0) {
    chunks.add('VP8 '.codeUnits);
    final sz = paddingBytesBeforeExif;
    chunks.add([
      sz & 0xFF,
      (sz >> 8) & 0xFF,
      (sz >> 16) & 0xFF,
      (sz >> 24) & 0xFF,
    ]);
    chunks.add(List<int>.filled(sz, 0));
    if (sz.isOdd) chunks.add([0]);
  } else if (!withVp8x) {
    chunks.add('VP8 '.codeUnits);
    chunks.add([4, 0, 0, 0, 0, 0, 0, 0]);
  }
  if (exifPayload != null) {
    chunks.add('EXIF'.codeUnits);
    final sz = exifPayload.length;
    chunks.add([
      sz & 0xFF,
      (sz >> 8) & 0xFF,
      (sz >> 16) & 0xFF,
      (sz >> 24) & 0xFF,
    ]);
    chunks.add(exifPayload);
    if (sz.isOdd) chunks.add([0]);
  }

  final body = chunks.toBytes();
  final riffSize = 4 + body.length;
  final out = BytesBuilder();
  out.add('RIFF'.codeUnits);
  out.add([
    riffSize & 0xFF,
    (riffSize >> 8) & 0xFF,
    (riffSize >> 16) & 0xFF,
    (riffSize >> 24) & 0xFF,
  ]);
  out.add('WEBP'.codeUnits);
  out.add(body);
  return out.toBytes();
}

Future<int> _exifPkgOrientation(Uint8List bytes) async {
  final tags = await readExifFromBytes(bytes);
  final raw = tags['Image Orientation']?.values.toList();
  if (raw != null && raw.isNotEmpty && raw.first is int) {
    return raw.first as int;
  }
  return 1;
}

Future<Uint8List> _realPngBytes(int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.green, BlendMode.src);
  final pic = recorder.endRecording();
  final img = pic.toImageSync(w, h);
  pic.dispose();
  final bd = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  return bd!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FormatSniffer.parseExifOrientationFast', () {
    test('matches package:exif across 1..8 orientations', () async {
      for (final endian in [Endian.little, Endian.big]) {
        for (var ori = 1; ori <= 8; ori++) {
          final tiff = _buildTiffWithOrientation(ori, endian: endian);
          final tiffFast = FormatSniffer.parseExifOrientationFast(
            tiff,
            ImageFormat.tiff,
          );
          expect(tiffFast, await _exifPkgOrientation(tiff));

          final jpeg = _buildJpegWithApp1(
            tiff,
            withXmpBefore: ori.isEven,
            extraFfPadding: false,
          );
          final jpegFast = FormatSniffer.parseExifOrientationFast(
            jpeg,
            ImageFormat.jpeg,
          );
          expect(jpegFast, await _exifPkgOrientation(jpeg));
        }
      }
      final padded = _buildJpegWithApp1(
        _buildTiffWithOrientation(6, endian: Endian.little),
        extraFfPadding: true,
      );
      final paddedOri = FormatSniffer.parseExifOrientationFast(
        padded,
        ImageFormat.jpeg,
      );
      expect(paddedOri, 6);
    });

    test('returns 1 on SOS without EXIF, null when truncated', () {
      final noExif = Uint8List.fromList([
        0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x08, 1, 1, 0, 0, 63, 0, 0xFF, 0xD9,
      ]);
      final o = FormatSniffer.parseExifOrientationFast(
        noExif,
        ImageFormat.jpeg,
      );
      expect(o, 1);

      final bigJpeg = _buildJpegWithApp1(
        _buildTiffWithOrientation(6, endian: Endian.little),
      );
      final truncated = Uint8List.sublistView(bigJpeg, 0, 14);
      final truncOri = FormatSniffer.parseExifOrientationFast(
        truncated,
        ImageFormat.jpeg,
      );
      expect(truncOri, isNull);
    });

    test('parses WebP EXIF in head and seeks tail on large WebP', () async {
      final noExifWebp = _buildWebp(withVp8x: false);
      final o1 = FormatSniffer.parseExifOrientationFast(
        noExifWebp,
        ImageFormat.webp,
      );
      expect(o1, 1);

      final tiff6 = _buildTiffWithOrientation(6, endian: Endian.little);
      final webpHead = _buildWebp(exifPayload: tiff6);
      final o6 = FormatSniffer.parseExifOrientationFast(
        webpHead,
        ImageFormat.webp,
      );
      expect(o6, 6);

      final tiff8 = _buildTiffWithOrientation(8, endian: Endian.big);
      final hdr = 'Exif\x00\x00'.codeUnits;
      final payload = Uint8List.fromList([...hdr, ...tiff8]);
      final bigWebp = _buildWebp(
        exifPayload: payload,
        paddingBytesBeforeExif: 70 * 1024,
      );
      final headSlice = Uint8List.sublistView(bigWebp, 0, 65536);
      final headOri = FormatSniffer.parseExifOrientationFast(
        headSlice,
        ImageFormat.webp,
      );
      expect(headOri, isNull);

      final dir = await Directory.systemTemp.createTemp('lime_webp_exif_');
      try {
        final f = File(p.join(dir.path, 'tail_exif.webp'));
        await f.writeAsBytes(bigWebp);
        final o = await FormatSniffer.readWebpExifOrientationFromFile(f.path);
        expect(o, 8);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('FolderService neighbors & ImageService cancellation', () {
    test('neighbors prioritizes current browsing direction', () {
      final settings = Settings()..wrapAround = false;
      final folder = FolderService(settings)
        ..entries = List.generate(6, (i) => FileEntry('p$i.png'))
        ..index = 2;

      final fwd = folder.neighbors(2, direction: 1);
      expect(fwd, ['p3.png', 'p4.png', 'p1.png', 'p0.png']);

      final bwd = folder.neighbors(2, direction: -1);
      expect(bwd, ['p1.png', 'p0.png', 'p3.png', 'p4.png']);

      settings.wrapAround = true;
      folder.index = 0;
      final wrapped = folder.neighbors(2, direction: -1);
      expect(wrapped, ['p5.png', 'p4.png', 'p1.png', 'p2.png']);
      folder.dispose();
    });

    test('prefetch cancellation & ThumbCancelToken abort cleanly', () async {
      final dir = await Directory.systemTemp.createTemp('lime_prefetch_');
      final settings = Settings()
        ..decodeInIsolate = false
        ..applyExifOrientation = true;
      final service = ImageService(settings, prefetchConcurrency: 1);
      try {
        final pngBytes = await _realPngBytes(8, 8);
        final paths = <String>[];
        for (var i = 0; i < 12; i++) {
          final f = File(p.join(dir.path, 'img_$i.png'));
          await f.writeAsBytes(pngBytes);
          paths.add(f.path);
        }

        final first = service.prefetch(paths.sublist(0, 6), 256);
        final second = service.prefetch(paths.sublist(6, 12), 256);
        await Future.wait([first, second]);

        service.clear();

        final tokens = List<ThumbCancelToken>.generate(
          8,
          (_) => ThumbCancelToken(),
        );
        final futures = <Future<ThumbImage?>>[];
        for (var i = 0; i < 8; i++) {
          futures.add(
            service.loadThumbnail(paths[i], 128, cancelToken: tokens[i]),
          );
        }
        for (var i = 5; i < 8; i++) {
          tokens[i].cancel();
        }
        final results = await Future.wait(futures);
        for (var i = 5; i < 8; i++) {
          expect(results[i], isNull);
          expect(service.cachedThumbnail(paths[i]), isNull);
        }
      } finally {
        service.dispose();
        await dir.delete(recursive: true);
      }
    });
  });
}
