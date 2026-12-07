import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/utils.dart';
import 'package:limeimage/models/enums.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:limeimage/services/settings_service.dart';
import 'package:limeimage/state/viewer_state.dart';
import 'package:limeimage/ui/image_canvas.dart';

import 'helpers/fs_retry.dart';

/// 2x2 RGBA 有效 PNG（用于零外部工具实测 ImageService 缓存与 LRU pin 行为）
const List<int> _kValid2x2Png = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 2, //
  0, 0, 0, 2, 8, 6, 0, 0, 0, 114, 182, 13, 36, 0, 0, 0, 17, 73, 68, 65, //
  84, 120, 156, 99, 248, 207, 192, 240, 31, 132, 65, 8, 12, 1, 69, 204, 7, //
  249, 202, 39, 25, 207, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
];

class _FakeSettingsService extends Fake implements SettingsService {
  @override
  final Settings settings = Settings()
    ..showHud = true
    ..rememberLastFolder = false
    ..progressiveQuality = false
    ..prefetchCount = 0;

  @override
  void update(void Function(Settings s) mutate, {bool notify = true}) {
    mutate(settings);
  }
}

class _FakeMarksService extends Fake implements MarksService {}

class _FakeImageService extends Fake implements ImageService {
  @override
  void cancelPrefetch() {}

  @override
  void pin(String path) {}

  @override
  Future<void> prefetch(Iterable<String> paths, int targetWidth) async {}
}

class _ControllableImageService extends _FakeImageService {
  final Map<String, Completer<DecodedImage>> pending = {};

  @override
  Future<DecodedImage> load(String path, {required int targetWidth}) {
    return (pending[path] ??= Completer<DecodedImage>()).future;
  }
}

class _CountingCanvas extends Fake implements Canvas {
  int drawImageRectCount = 0;

  @override
  void save() {}

  @override
  void translate(double dx, double dy) {}

  @override
  void scale(double sx, [double? sy]) {}

  @override
  void rotate(double radians) {}

  @override
  void drawImageRect(ui.Image image, Rect src, Rect dst, Paint paint) {
    drawImageRectCount++;
  }

  @override
  void restore() {}
}

DecodedImage _makeDecoded(String path, {int w = 4, int h = 4}) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
  final picture = recorder.endRecording();
  final bitmap = picture.toImageSync(w, h);
  picture.dispose();
  return DecodedImage(
    path: path,
    naturalWidth: w,
    naturalHeight: h,
    decodedWidth: w,
    frames: [AnimFrame(bitmap, Duration.zero)],
    orientation: 1,
    fileBytes: 64,
    truncatedFrames: false,
  );
}

void main() {
  test('showToast and setStripZoom skip full ViewerState rebuild', () {
    final settingsService = _FakeSettingsService();
    final folder = FolderService(settingsService.settings);
    final state = ViewerState(
      settingsService: settingsService,
      folder: folder,
      images: _FakeImageService(),
      marks: _FakeMarksService(),
    )..viewport = const Size(800, 600);

    var rebuilds = 0;
    var hudChanges = 0;
    var transformChanges = 0;
    state.addListener(() => rebuilds++);
    state.hudNotifier.addListener(() => hudChanges++);
    state.transformTick.addListener(() => transformChanges++);

    state.showToast('120%');
    expect(state.hudMessage, '120%');
    expect(hudChanges, 1);
    expect(rebuilds, 0);

    state.setStripZoom(1.5, focal: const Offset(400, 300));
    expect(transformChanges, 1);
    expect(hudChanges, 2);
    expect(rebuilds, 0);

    state.clearToast();
    expect(state.hudMessage, isNull);
    expect(rebuilds, 0);

    state.dispose();
    folder.dispose();
  });

  test('ImagePainter repaints on opacity change without Opacity layer', () {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final bitmap = picture.toImageSync(4, 4);
    picture.dispose();

    final decoded = DecodedImage(
      path: 'a.png',
      naturalWidth: 4,
      naturalHeight: 4,
      decodedWidth: 4,
      frames: [AnimFrame(bitmap, Duration.zero)],
      orientation: 1,
      fileBytes: 64,
      truncatedFrames: false,
    );

    final a = ImagePainter(
      image: decoded,
      second: null,
      scale: 1,
      offset: Offset.zero,
      quarter: 0,
      flipH: false,
      flipV: false,
      quality: FilterQuality.low,
      frameIndex: 0,
      gap: 0,
      rtl: false,
      opacity: 0.5,
    );
    final b = ImagePainter(
      image: decoded,
      second: null,
      scale: 1,
      offset: Offset.zero,
      quarter: 0,
      flipH: false,
      flipV: false,
      quality: FilterQuality.low,
      frameIndex: 0,
      gap: 0,
      rtl: false,
      opacity: 1.0,
    );

    expect(a.shouldRepaint(b), isTrue);
    expect(b.shouldRepaint(b), isFalse);

    final canvas = _CountingCanvas();
    b.paint(canvas, const Size(400, 300));
    expect(canvas.drawImageRectCount, 1);

    final second = _makeDecoded('b.png');
    final dual = ImagePainter(
      image: decoded,
      second: second,
      scale: 1,
      offset: Offset.zero,
      quarter: 0,
      flipH: false,
      flipV: false,
      quality: FilterQuality.low,
      frameIndex: 0,
      gap: 8,
      rtl: false,
    );
    final dualCanvas = _CountingCanvas();
    dual.paint(dualCanvas, const Size(400, 300));
    expect(dualCanvas.drawImageRectCount, 2);

    second.dispose();
    decoded.dispose();
  });

  test('panBy 与 zoomAt 仅递增 transformTick，不触发整树 notifyListeners', () {
    final settingsService = _FakeSettingsService();
    final folder = FolderService(settingsService.settings);
    final img = _makeDecoded('big.png', w: 1600, h: 1200);
    final state =
        ViewerState(
            settingsService: settingsService,
            folder: folder,
            images: _FakeImageService(),
            marks: _FakeMarksService(),
          )
          ..image = img
          ..viewport = const Size(800, 600);
    state.tr
      ..scale = 1.0
      ..offset = Offset.zero;

    var rebuilds = 0;
    var ticks = 0;
    state.addListener(() => rebuilds++);
    state.transformTick.addListener(() => ticks++);

    state.panBy(const Offset(-40, -30));
    expect(ticks, 1);
    expect(rebuilds, 0);

    state.zoomAt(const Offset(400, 300), 1.25);
    expect(ticks, 2);
    expect(rebuilds, 0);

    state.dispose();
    folder.dispose();
    img.dispose();
  });

  test('reload 按 generation 丢弃过期解码结果，连切不闪回旧图', () async {
    final settingsService = _FakeSettingsService();
    final folder = FolderService(settingsService.settings)
      ..entries = [FileEntry('a.png'), FileEntry('b.png')]
      ..index = 0;
    final images = _ControllableImageService();
    final state = ViewerState(
      settingsService: settingsService,
      folder: folder,
      images: images,
      marks: _FakeMarksService(),
    )..viewport = const Size(800, 600);

    final imgA = _makeDecoded('a.png', w: 200, h: 100);
    final imgB = _makeDecoded('b.png', w: 400, h: 300);
    addTearDown(() {
      state.dispose();
      folder.dispose();
      imgA.dispose();
      imgB.dispose();
    });

    final firstLoad = state.reload();
    folder.index = 1;
    final secondLoad = state.reload();

    images.pending['b.png']!.complete(imgB);
    await secondLoad;
    expect(state.image?.path, 'b.png');

    // 旧图晚到，必须被 generation 丢弃
    images.pending['a.png']!.complete(imgA);
    await firstLoad;
    expect(state.image?.path, 'b.png');
  });

  test('bucketFor 与 targetDecodeWidth 遵循分级档位与纹理上限', () {
    final settings = Settings()..maxDecodeDimension = 4096;
    final svc = ImageService(settings);
    addTearDown(svc.dispose);

    expect(svc.bucketFor(100), 256);
    expect(svc.bucketFor(256), 256);
    expect(svc.bucketFor(257), 512);
    expect(svc.bucketFor(1500), 1536);
    expect(svc.bucketFor(8192), 8192);
    expect(svc.bucketFor(12000), 8192);

    final settingsService = _FakeSettingsService()
      ..settings.maxDecodeDimension = 4096;
    final folder = FolderService(settingsService.settings);
    final state = ViewerState(
      settingsService: settingsService,
      folder: folder,
      images: _FakeImageService(),
      marks: _FakeMarksService(),
    );
    addTearDown(() {
      state.dispose();
      folder.dispose();
    });

    // 视口未就绪时按 640 * 1.25 = 800 兜底
    state
      ..viewport = Size.zero
      ..devicePixelRatio = 1.0;
    expect(state.targetDecodeWidth, 800);

    // 高 DPI 放大时被 maxDecodeDimension 夹住
    state
      ..viewport = const Size(3840, 2160)
      ..devicePixelRatio = 2.0;
    expect(state.targetDecodeWidth, 4096);

    // 原始尺寸模式直接请求上限
    state
      ..mode = ViewMode.originalSize
      ..viewport = const Size(400, 300)
      ..devicePixelRatio = 1.0;
    expect(state.targetDecodeWidth, 4096);
  });

  test('新解码结果先 pin 保护防同轮 _trim 销毁，切图 pin 后旧图可回收', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('lime_pin_lru_');
    addTearDown(() => deleteTempDir(dir));

    final fA = File('${dir.path}/a.png')..writeAsBytesSync(_kValid2x2Png);
    final fB = File('${dir.path}/b.png')..writeAsBytesSync(_kValid2x2Png);
    final fC = File('${dir.path}/c.png')..writeAsBytesSync(_kValid2x2Png);

    // 极限缓存预算 0MB：任何未 pin 条目在 _trim 时都会被立刻回收
    final settings = Settings()
      ..maxCacheMB = 0
      ..decodeInIsolate = false;
    final svc = ImageService(settings);
    addTearDown(svc.dispose);

    final imgA = await svc.load(fA.path, targetWidth: 256);
    expect(imgA.disposed, isFalse, reason: '刚解码的图必须被 pinOnInsert 保护');

    final imgB = await svc.load(fB.path, targetWidth: 256);
    expect(imgB.disposed, isFalse);

    // 切换到 B 并只 pin B；随后加载 C 触发 _trim，应回收旧图 A 而保留 B 与 C
    svc.pin(fB.path);
    final imgC = await svc.load(fC.path, targetWidth: 256);
    expect(imgA.disposed, isTrue);
    expect(imgB.disposed, isFalse);
    expect(imgC.disposed, isFalse);
  });

  test('markInteracting 在 highQualityDelayMs 后自动结束降质态并通知提质', () async {
    final settingsService = _FakeSettingsService()
      ..settings.highQualityDelayMs = 25;
    final folder = FolderService(settingsService.settings);
    final state = ViewerState(
      settingsService: settingsService,
      folder: folder,
      images: _FakeImageService(),
      marks: _FakeMarksService(),
    );
    addTearDown(() {
      state.dispose();
      folder.dispose();
    });

    var notifications = 0;
    state.addListener(() => notifications++);

    state.markInteracting();
    expect(state.interacting, isTrue);
    expect(notifications, 0);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(state.interacting, isFalse);
    expect(notifications, 1);
  });

  test('parseImageSize 只读文件头即可探测主流格式宽高', () {
    // PNG
    expect(parseImageSize(Uint8List.fromList(_kValid2x2Png))?.width, 2);
    expect(parseImageSize(Uint8List.fromList(_kValid2x2Png))?.height, 2);

    // GIF 320x240
    final gif = Uint8List(16)
      ..setRange(0, 6, 'GIF89a'.codeUnits)
      ..[6] = 0x40
      ..[7] = 0x01
      ..[8] = 0xF0
      ..[9] = 0x00;
    final gifSize = parseImageSize(gif);
    expect((gifSize?.width, gifSize?.height), (320, 240));

    // BMP 640x480（负高度顶向下也应取绝对值）
    final bmp = ByteData(26);
    bmp.setUint8(0, 0x42);
    bmp.setUint8(1, 0x4D);
    bmp.setInt32(18, 640, Endian.little);
    bmp.setInt32(22, -480, Endian.little);
    final bmpSize = parseImageSize(bmp.buffer.asUint8List());
    expect((bmpSize?.width, bmpSize?.height), (640, 480));

    // JPEG SOF0 1920x1080
    final jpg = Uint8List.fromList([
      0xFF, 0xD8, // SOI
      0xFF, 0xC0, 0x00, 0x11, 0x08, // SOF0
      0x04, 0x38, // h = 1080
      0x07, 0x80, // w = 1920
      0x03, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1,
    ]);
    final jpgSize = parseImageSize(jpg);
    expect((jpgSize?.width, jpgSize?.height), (1920, 1080));

    // WebP VP8X 800x600 (w-1=799=0x00031F, h-1=599=0x000257)
    final webp = Uint8List(32)
      ..setRange(0, 4, 'RIFF'.codeUnits)
      ..setRange(8, 16, 'WEBPVP8X'.codeUnits)
      ..[24] = 0x1F
      ..[25] = 0x03
      ..[26] = 0x00
      ..[27] = 0x57
      ..[28] = 0x02
      ..[29] = 0x00;
    final webpSize = parseImageSize(webp);
    expect((webpSize?.width, webpSize?.height), (800, 600));

    // TIFF Little Endian 1024x768
    final tiff = ByteData(40);
    tiff.setUint8(0, 0x49);
    tiff.setUint8(1, 0x49);
    tiff.setUint16(2, 42, Endian.little);
    tiff.setUint32(4, 8, Endian.little);
    tiff.setUint16(8, 2, Endian.little);
    tiff.setUint16(10, 0x0100, Endian.little);
    tiff.setUint16(12, 4, Endian.little);
    tiff.setUint32(14, 1, Endian.little);
    tiff.setUint32(18, 1024, Endian.little);
    tiff.setUint16(22, 0x0101, Endian.little);
    tiff.setUint16(24, 4, Endian.little);
    tiff.setUint32(26, 1, Endian.little);
    tiff.setUint32(30, 768, Endian.little);
    final tiffSize = parseImageSize(tiff.buffer.asUint8List());
    expect((tiffSize?.width, tiffSize?.height), (1024, 768));
  });

  test('ImageService 遇到末帧损坏截断的 GIF 时自动容错打开而不黑屏报错', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('lime_bad_gif_');
    addTearDown(() => deleteTempDir(dir));

    // 3 帧 GIF：前 2 帧完整，第 3 帧含非法 LZW 码并截断（复现 Could not getPixels）
    final badGifBytes = Uint8List.fromList([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // GIF89a
      0x02, 0x00, 0x02, 0x00, 0x91, 0x00, 0x00, // 2x2, 4-color GCT
      255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, // R, G, B, Black
      0x21, 0xF9, 0x04, 0x04, 0x06, 0x00, 0x00, 0x00, // Frame 0 GCE
      0x2C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00, //
      0x02, 0x03, 0x04, 0x00, 0x05, 0x00, //
      0x21, 0xF9, 0x04, 0x04, 0x0C, 0x00, 0x00, 0x00, // Frame 1 GCE
      0x2C, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, //
      0x02, 0x02, 0x4C, 0x01, 0x00, //
      0x21, 0xF9, 0x04, 0x04, 0x0A, 0x00, 0x00, 0x00, // Frame 2 GCE (corrupt)
      0x2C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00, //
      0x02, 0x03, 0x3C, 0x00, 0x00,
    ]);
    final gifFile = File('${dir.path}/corrupt_frame2.gif')
      ..writeAsBytesSync(badGifBytes);

    final settings = Settings()..decodeInIsolate = false;
    final svc = ImageService(settings);
    addTearDown(svc.dispose);

    final img = await svc.load(gifFile.path, targetWidth: 256);
    expect(img.disposed, isFalse);
    expect((img.naturalWidth, img.naturalHeight), (2, 2));
    expect(img.frameCount, greaterThanOrEqualTo(2));
    expect(img.animated, isTrue);
  });
}
