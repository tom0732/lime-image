import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/win_native.dart';
import 'package:limeimage/services/decoders/decoder.dart';
import 'package:limeimage/services/decoders/decoder_registry.dart';
import 'package:limeimage/services/decoders/embedded_preview.dart';
import 'package:limeimage/services/decoders/ffmpeg_decoder.dart';
import 'package:limeimage/services/decoders/format_sniffer.dart';
import 'package:limeimage/services/decoders/wic_ffi.dart';

class _StubDecoder implements RawDecoder {
  _StubDecoder({
    required this.id,
    required this.priority,
    required this.formats,
    required this.onDecode,
    this.available = true,
  });

  @override
  final String id;
  @override
  final int priority;
  final Set<ImageFormat> formats;
  final bool available;
  final Future<RawImageData> Function(String path, int targetWidth) onDecode;
  int calls = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  bool supports(ImageFormat fmt) => formats.contains(fmt);

  @override
  Future<RawImageData> decode(
    String path, {
    required int targetWidth,
    int maxFrames = 1,
  }) {
    calls++;
    return onDecode(path, targetWidth);
  }

  @override
  void dispose() {}
}

Uint8List _b(List<int> head, {int pad = 0}) =>
    Uint8List.fromList([...head, ...List.filled(pad, 0)]);

void main() {
  group('FormatSniffer 魔术字节', () {
    test('常见格式', () {
      expect(
        FormatSniffer.sniff(_b([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A], pad: 32))
            .format,
        ImageFormat.png,
      );
      expect(
        FormatSniffer.sniff(_b([0xFF, 0xD8, 0xFF, 0xE0], pad: 32)).format,
        ImageFormat.jpeg,
      );
      expect(
        FormatSniffer.sniff(_b([0x38, 0x42, 0x50, 0x53], pad: 32)).format,
        ImageFormat.psd,
      );
      expect(
        FormatSniffer.sniff(_b([0x76, 0x2F, 0x31, 0x01], pad: 32)).format,
        ImageFormat.exr,
      );
    });

    test('JXL 两种签名都要认（曾经只认了一种）', () {
      // 裸码流
      final naked = FormatSniffer.sniff(
        _b([0xFF, 0x0A, 0x3A, 0x1F, 0x1C, 0x00], pad: 32),
      );
      expect(naked.format, ImageFormat.jxl);
      expect(naked.detail, 'codestream');

      // ISOBMFF 封装
      final boxed = FormatSniffer.sniff(
        _b([
          0x00,
          0x00,
          0x00,
          0x0C,
          0x4A,
          0x58,
          0x4C,
          0x20,
          0x0D,
          0x0A,
          0x87,
          0x0A,
        ], pad: 32),
      );
      expect(boxed.format, ImageFormat.jxl);
      expect(boxed.detail, 'ISOBMFF');
    });

    test('ISOBMFF brand 区分 HEIC / AVIF / CR3', () {
      Uint8List ftyp(String brand) => _b([
        0, 0, 0, 0x20, // box size
        0x66, 0x74, 0x79, 0x70, // 'ftyp'
        ...brand.codeUnits,
      ], pad: 32);

      expect(FormatSniffer.sniff(ftyp('avif')).format, ImageFormat.avif);
      expect(FormatSniffer.sniff(ftyp('heic')).format, ImageFormat.heif);
      expect(FormatSniffer.sniff(ftyp('mif1')).format, ImageFormat.heif);
      final cr3 = FormatSniffer.sniff(ftyp('crx '));
      expect(cr3.format, ImageFormat.raw);
      expect(cr3.detail, 'CR3');
    });

    test('TIFF vs RAW 靠扩展名区分（魔术字节相同）', () {
      final tiffHead = _b([0x49, 0x49, 0x2A, 0x00], pad: 32);
      expect(
        FormatSniffer.sniff(tiffHead, ext: '.tif').format,
        ImageFormat.tiff,
      );
      expect(
        FormatSniffer.sniff(tiffHead, ext: '.cr2').format,
        ImageFormat.raw,
      );
      expect(
        FormatSniffer.sniff(tiffHead, ext: '.nef').format,
        ImageFormat.raw,
      );
    });

    test('改错后缀时以内容为准', () {
      // 实际是 PNG 但后缀写成 .jpg
      expect(
        FormatSniffer.sniff(
          _b([0x89, 0x50, 0x4E, 0x47], pad: 32),
          ext: '.jpg',
        ).format,
        ImageFormat.png,
      );
    });

    test('RAW 各家私有签名', () {
      expect(
        FormatSniffer.sniff(_b('FUJIFILM'.codeUnits, pad: 32)).format,
        ImageFormat.raw,
      );
      expect(
        FormatSniffer.sniff(_b('FOVb'.codeUnits, pad: 32)).format,
        ImageFormat.raw,
      );
    });
  });

  group('PSD 内嵌缩略图', () {
    /// 造一个最小 PSD：头 + 空 ColorModeData + 含 1036 资源的 ImageResources
    Uint8List buildPsd(Uint8List jpeg, {int docW = 1080, int docH = 2404}) {
      final out = BytesBuilder();
      void u32(int v) => out.add([
        (v >> 24) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 8) & 0xFF,
        v & 0xFF,
      ]);
      void u16(int v) => out.add([(v >> 8) & 0xFF, v & 0xFF]);

      // File Header (26)
      out.add('8BPS'.codeUnits);
      u16(1); // version
      out.add(List.filled(6, 0)); // reserved
      u16(4); // channels
      u32(docH);
      u32(docW);
      u16(8); // depth
      u16(3); // RGB
      u32(0); // Color Mode Data 长度

      // Image Resources
      final res = BytesBuilder();
      void ru32(int v) => res.add([
        (v >> 24) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 8) & 0xFF,
        v & 0xFF,
      ]);
      void ru16(int v) => res.add([(v >> 8) & 0xFF, v & 0xFF]);

      res.add('8BIM'.codeUnits);
      ru16(1036);
      res.add([0, 0]); // 空 Pascal 字符串 + 补齐
      final thumbData = BytesBuilder();
      void tu32(int v) => thumbData.add([
        (v >> 24) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 8) & 0xFF,
        v & 0xFF,
      ]);
      tu32(1); // format = kJpegRGB
      tu32(71);
      tu32(160);
      tu32(71 * 3);
      tu32(71 * 160 * 3);
      tu32(jpeg.length);
      thumbData.add([0, 24]); // bitsPerPixel
      thumbData.add([0, 1]); // planes
      thumbData.add(jpeg);
      final td = thumbData.toBytes();
      ru32(td.length);
      res.add(td);
      if (td.length % 2 != 0) res.add([0]);

      final rb = res.toBytes();
      u32(rb.length);
      out.add(rb);
      return out.toBytes();
    }

    /// 一段最小但结构合法的 JPEG：SOI + SOF0 + EOI
    Uint8List minimalJpeg(int w, int h) {
      final b = BytesBuilder();
      b.add([0xFF, 0xD8]); // SOI
      b.add([0xFF, 0xC0, 0x00, 0x11, 0x08]); // SOF0, len=17, precision=8
      b.add([(h >> 8) & 0xFF, h & 0xFF]);
      b.add([(w >> 8) & 0xFF, w & 0xFF]);
      b.add([0x03]); // 3 components
      b.add([1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1]);
      // 塞点填充让它超过 _minPreviewBytes 门槛不是必需的（PSD 路径不看大小）
      b.add([0xFF, 0xD9]); // EOI
      return b.toBytes();
    }

    test('能抠出 1036 资源里的 JPEG 并读出尺寸', () async {
      final jpeg = minimalJpeg(71, 160);
      final psd = buildPsd(jpeg);
      final f = File(
        '${Directory.systemTemp.path}/limeimage_test_${DateTime.now().microsecondsSinceEpoch}.psd',
      );
      await f.writeAsBytes(psd);
      addTearDown(() => f.existsSync() ? f.deleteSync() : null);

      final d = EmbeddedPreviewDecoder();
      final r = await d.decode(f.path, targetWidth: 256);

      expect(r.isEncoded, isTrue);
      expect(r.previewOnly, isTrue);
      expect(r.encoded!.sublist(0, 2), [0xFF, 0xD8]);
      expect(r.width, 71);
      expect(r.height, 160);
      // 文档尺寸来自 PSD 头，不是缩略图尺寸
      expect(r.naturalWidth, 1080);
      expect(r.naturalHeight, 2404);
    });

    test('没有缩略图资源时应抛异常而不是返回垃圾', () async {
      final out = BytesBuilder();
      out.add('8BPS'.codeUnits);
      out.add([0, 1]);
      out.add(List.filled(6, 0));
      out.add([0, 4]);
      out.add([0, 0, 0x09, 0x64]);
      out.add([0, 0, 0x04, 0x38]);
      out.add([0, 8]);
      out.add([0, 3]);
      out.add([0, 0, 0, 0]); // ColorModeData 长度
      out.add([0, 0, 0, 0]); // ImageResources 长度 = 0
      final f = File(
        '${Directory.systemTemp.path}/limeimage_test_nothumb_${DateTime.now().microsecondsSinceEpoch}.psd',
      );
      await f.writeAsBytes(out.toBytes());
      addTearDown(() => f.existsSync() ? f.deleteSync() : null);

      final d = EmbeddedPreviewDecoder();
      await expectLater(
        d.decode(f.path, targetWidth: 256),
        throwsA(isA<Exception>()),
      );
    });

    test('worker isolate 池里解码，主 isolate 不参与', () async {
      final psd = buildPsd(minimalJpeg(71, 160));
      final f = File(
        '${Directory.systemTemp.path}/limeimage_test_pool_${DateTime.now().microsecondsSinceEpoch}.psd',
      );
      await f.writeAsBytes(psd);
      addTearDown(() => f.existsSync() ? f.deleteSync() : null);

      final reg = DecoderRegistry(useIsolates: true, isolateCount: 2);
      addTearDown(reg.dispose);
      // probed = 初始化 + 后台探测（池启动）都做完
      await reg.probed;
      expect(reg.isolateCount, 2);

      final r = await reg.decode(
        f.path,
        const SniffResult(ImageFormat.psd),
        targetWidth: 64,
      );
      expect(r.decoderId, 'embedded-preview');
      expect(r.isEncoded, isTrue);
      expect(r.encoded!.sublist(0, 2), [0xFF, 0xD8]);
      expect(r.naturalWidth, 1080);
      // 重点：没有回退到主 isolate
      expect(reg.mainIsolateDecodes, 0);
      expect(reg.stats['embedded-preview']?.success, 1);
    });
  });

  group('DecoderRegistry', () {
    test('内置格式不该进外部解码链', () async {
      final reg = DecoderRegistry();
      await reg.initialize();
      addTearDown(reg.dispose);

      for (final f in ImageFormat.values.where((f) => f.skiaNative)) {
        final status = reg.report().firstWhere((s) => s.format == f);
        expect(
          status.support,
          FormatSupport.native,
          reason: '${f.label} 应该走 Skia 内置路径',
        );
      }
    });

    test('SVG 不在位图解码链里（应走 flutter_svg 旁路）', () async {
      final reg = DecoderRegistry();
      await reg.initialize();
      addTearDown(reg.dispose);
      expect(reg.chainFor(ImageFormat.svg), isEmpty);
    });

    test('Windows 上 WIC 应可用并枚举出解码器', () async {
      final reg = DecoderRegistry();
      addTearDown(reg.dispose);
      // WIC 的 COM 枚举现在在后台 isolate 里做（不卡主 isolate）
      await reg.probed;
      expect(reg.wicAvailable, isTrue);
      expect(reg.wicCodecs, isNotEmpty);
      // 内置 codec 至少应有 PNG / JPEG / TIFF
      final allExt = reg.wicCodecs.expand((c) => c.extensions).toSet();
      expect(allExt, containsAll(<String>['.png', '.tiff']));
    }, skip: !Platform.isWindows);

    test('Windows 上 win-native 无需 ffmpeg 即可在池内解码 PNM/QOI', () async {
      if (!WinNative.isAvailable) return;
      final dir = await Directory.systemTemp.createTemp('lime_dec_native_');
      addTearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : 0);

      final ppm = File('${dir.path}/sample.ppm');
      ppm.writeAsBytesSync([
        ...'P6\n4 2\n255\n'.codeUnits,
        for (var i = 0; i < 8; i++) ...[200, 100, 50],
      ]);

      final reg = DecoderRegistry(
        ffmpegPath: '${dir.path}/nonexistent_ffmpeg.exe',
        useIsolates: true,
        isolateCount: 1,
      );
      addTearDown(reg.dispose);
      await reg.probed;
      expect(reg.nativeAvailable, isTrue);

      final psdChain = reg.chainFor(ImageFormat.psd).map((d) => d.id).toList();
      expect(psdChain.indexOf('embedded-preview'), 0);
      expect(psdChain.contains('win-native'), isTrue);

      final r = await reg.decode(
        ppm.path,
        const SniffResult(ImageFormat.pnm),
        targetWidth: 0,
      );
      expect(r.decoderId, 'win-native');
      expect((r.width, r.height), (4, 2));
      expect(r.frames.first.sublist(0, 4), [50, 100, 200, 255]);
      expect(reg.mainIsolateDecodes, 0);
    }, skip: !Platform.isWindows);

    test('内嵌预览按 0.8x 阈值择优，真解码器失败时用弱预览兜底', () async {
      final preview = _StubDecoder(
        id: 'stub-preview',
        priority: 0,
        formats: const {ImageFormat.psd},
        onDecode: (_, _) async => RawImageData.encoded(
          encoded: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
          width: 71,
          height: 160,
          naturalWidth: 1080,
          naturalHeight: 2404,
          decoderId: 'stub-preview',
          previewOnly: true,
        ),
      );
      var shouldFailFull = false;
      final full = _StubDecoder(
        id: 'stub-full',
        priority: 30,
        formats: const {ImageFormat.psd},
        onDecode: (_, _) async {
          if (shouldFailFull) {
            throw DecoderException('stub-full', '模拟失败');
          }
          return RawImageData.pixels(
            frames: [Uint8List(4 * 4 * 4)],
            width: 4,
            height: 4,
            format: RawPixelFormat.rgba8888,
            naturalWidth: 1080,
            naturalHeight: 2404,
            decoderId: 'stub-full',
          );
        },
      );
      final reg = DecoderRegistry(
        useIsolates: false,
        decoders: [full, preview],
      );
      await reg.initialize(probeInBackground: false);
      addTearDown(reg.dispose);

      // 初始仅声明支持，未经实测不得标为 verified
      final initial = reg.report().firstWhere(
        (s) => s.format == ImageFormat.psd,
      );
      expect(initial.support, FormatSupport.claimed);

      // 小缩略图档：71 >= 64 * 0.8，命中快路径，不调慢解码器
      final fast = await reg.decode(
        'a.psd',
        const SniffResult(ImageFormat.psd),
        targetWidth: 64,
      );
      expect(fast.decoderId, 'stub-preview');
      expect(full.calls, 0);

      // 主视图档：71 < 1024 * 0.8，跳过弱预览并走真解码器
      final sharp = await reg.decode(
        'a.psd',
        const SniffResult(ImageFormat.psd),
        targetWidth: 1024,
      );
      expect(sharp.decoderId, 'stub-full');
      expect(full.calls, 1);
      final afterOk = reg.report().firstWhere(
        (s) => s.format == ImageFormat.psd,
      );
      expect(afterOk.support, FormatSupport.verified);

      // 真解码器失败：保留弱预览兜底，并把失败解码器记进该路径黑名单
      shouldFailFull = true;
      final fallback = await reg.decode(
        'b.psd',
        const SniffResult(ImageFormat.psd),
        targetWidth: 1024,
      );
      expect(fallback.decoderId, 'stub-preview');
      expect(full.calls, 2);

      // 同一文件再次请求：黑名单阻止再次调用失败的 stub-full
      await reg.decode(
        'b.psd',
        const SniffResult(ImageFormat.psd),
        targetWidth: 1024,
      );
      expect(full.calls, 2);
    });
  });

  group('WIC FFI 契约回归（防 IID 与 vtable 偏移事故）', () {
    test('关键 GUID 常量准确且不与 IWICBitmapFrameDecode 混淆', () {
      expect(clsidWICImagingFactory, 'CACAF262-9370-4615-A13B-9F5539DA4C0A');
      expect(iidWICImagingFactory, 'EC5EC8A9-C395-4314-9C77-54D7A935FF70');
      expect(
        iidWICBitmapSourceTransform,
        '3B16811B-6A43-4EC9-B713-3D5A0C13B940',
      );
      // 曾因写成 IWICBitmapFrameDecode IID 导致 QueryInterface 误成功并引发堆损坏
      expect(
        iidWICBitmapSourceTransform,
        isNot('3B16811B-6A43-4EC9-A813-3D930C13B940'),
      );
      expect(iidWICBitmapDecoderInfo, 'D8CD007F-D08F-4191-9BFC-236EA7F0E4B5');
      expect(
        guidWICPixelFormat32bppPBGRA,
        '6FDDC324-4E03-4BFE-B185-3D77768DC910',
      );
    });

    test('allocGuid 与 guidEquals 正确解析 GUID 字节布局', () {
      using((arena) {
        final g1 = allocGuid(iidWICBitmapSourceTransform, arena);
        final g2 = allocGuid('{$iidWICBitmapSourceTransform}', arena);
        final other = allocGuid(iidWICImagingFactory, arena);
        expect(g1.ref.data1, 0x3B16811B);
        expect(g1.ref.data2, 0x6A43);
        expect(g1.ref.data3, 0x4EC9);
        expect(g1.ref.data4[0], 0xB7);
        expect(g1.ref.data4[1], 0x13);
        expect(g1.ref.data4[2], 0x3D);
        expect(g1.ref.data4[3], 0x5A);
        expect(guidEquals(g1, g2), isTrue);
        expect(guidEquals(g1, other), isFalse);
      });
    });

    test('COM vtable 索引契约（含 IWICBitmapSource 5 方法偏移）', () {
      expect(wicVtableIUnknownQueryInterface, 0);
      expect(wicVtableIUnknownRelease, 2);
      expect(wicVtableIUnknownMethodCount, 3);
      expect(wicVtableFactoryCreateDecoderFromFilename, 3);
      expect(wicVtableFactoryCreateFormatConverter, 10);
      expect(wicVtableFactoryCreateBitmapScaler, 11);
      expect(wicVtableFactoryCreateComponentEnumerator, 23);
      expect(wicVtableDecoderGetFrameCount, 12);
      expect(wicVtableDecoderGetFrame, 13);
      // 曾因漏掉 GetResolution 导致派生接口整体偏移 1 位
      expect(wicVtableBitmapSourceMethodCount, 5);
      expect(wicVtableBitmapSourceGetSize, 3);
      expect(wicVtableBitmapSourceCopyPixels, 7);
      expect(wicVtableBitmapSourceDerivedStart, 8);
      expect(wicVtableFrameGetMetadataReader, 8);
      expect(wicVtableScalerInitialize, 8);
      expect(wicVtableConverterInitialize, 8);
      expect(wicVtableTransformCopyPixels, 3);
      expect(wicVtableTransformGetClosestSize, 4);
      expect(wicVtableTransformGetClosestPixelFormat, 5);
      expect(wicVtableMetadataGetByName, 5);
      expect(wicVtableEnumUnknownNext, 3);
      expect(wicVtableComponentInfoGetFriendlyName, 10);
      expect(wicVtableCodecInfoGetFileExtensions, 17);
    });
  });

  group('FfmpegDecoder 踩坑回归与 RawImageData 契约', () {
    test('buildArgs 直出 rawvideo RGBA、禁用 hwaccel、缩放只缩不放无转义逗号', () {
      final args = FfmpegDecoder.buildArgs('sample.psd', 1024);
      expect(args, containsAllInOrder(['-pix_fmt', 'rgba']));
      expect(args, containsAllInOrder(['-f', 'rawvideo', 'pipe:1']));
      expect(args, isNot(contains('-hwaccel')));
      expect(args, isNot(contains('png')));
      final vfIndex = args.indexOf('-vf');
      expect(vfIndex, greaterThanOrEqualTo(0));
      final vf = args[vfIndex + 1];
      expect(vf, "scale=w='min(iw,1024)':h=-1:flags=lanczos");
      expect(vf, isNot(contains(r'\,')));

      final noScale = FfmpegDecoder.buildArgs('sample.psd', 0);
      expect(noScale, isNot(contains('-vf')));
    });

    test('parseDims 不把 rawvideo fourcc (0x41424752) 误判为尺寸', () {
      const log = '''
Input #0, psd_pipe, from 'a.psd':
  Stream #0:0: Video: psd, gbrap, 1080x2404, 25 fps
Output #0, rawvideo, to 'pipe:1':
  Stream #0:0: Video: rawvideo (RGBA / 0x41424752), rgba, 512x1140, q=2-31
''';
      expect(FfmpegDecoder.parseDims(log), (1080, 2404, 512, 1140));
    });

    test('premultiplyRgba 对全不透明跳过，半透明与全透明正确预乘', () {
      final opaque = Uint8List.fromList([200, 100, 50, 255, 10, 20, 30, 255]);
      FfmpegDecoder.premultiplyRgba(opaque);
      expect(opaque, [200, 100, 50, 255, 10, 20, 30, 255]);

      final mixed = Uint8List.fromList([
        200, 100, 50, 128, // 半透明
        200, 100, 50, 0, // 全透明应清零
        200, 100, 50, 255, // 不透明保持原样
      ]);
      FfmpegDecoder.premultiplyRgba(mixed);
      expect(mixed.sublist(0, 4), [100, 50, 25, 128]);
      expect(mixed.sublist(4, 8), [0, 0, 0, 0]);
      expect(mixed.sublist(8, 12), [200, 100, 50, 255]);
    });

    test('RawImageData 构造断言拒绝空数据与非法尺寸', () {
      expect(
        () => RawImageData.encoded(
          encoded: Uint8List(0),
          naturalWidth: 10,
          naturalHeight: 10,
          decoderId: 'x',
        ),
        throwsAssertionError,
      );
      expect(
        () => RawImageData.pixels(
          frames: const [],
          width: 10,
          height: 10,
          format: RawPixelFormat.rgba8888,
          naturalWidth: 10,
          naturalHeight: 10,
          decoderId: 'x',
        ),
        throwsAssertionError,
      );
      expect(
        () => RawImageData.pixels(
          frames: [Uint8List(4)],
          width: 0,
          height: 1,
          format: RawPixelFormat.rgba8888,
          naturalWidth: 1,
          naturalHeight: 1,
          decoderId: 'x',
        ),
        throwsAssertionError,
      );
      expect(
        () => RawImageData.pixels(
          frames: [Uint8List(4)],
          width: 1,
          height: 1,
          format: RawPixelFormat.rgba8888,
          naturalWidth: 1,
          naturalHeight: 1,
          decoderId: 'x',
          delays: const [Duration.zero, Duration.zero],
        ),
        throwsAssertionError,
      );
    });
  });
}
