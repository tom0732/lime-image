import 'dart:io';

import '../../core/win_native.dart';
import 'decoder.dart';
import 'format_sniffer.dart';

/// 基于 `lime_native.dll` 的 Windows 原生专业格式解码器。
///
/// 零子进程、零外部依赖解码 TGA / OpenEXR / Radiance HDR / PSD 合成图 / PNM / QOI，
/// 优先级排在 `EmbeddedPreviewDecoder(0)` 与 `WicDecoder(10)` 之后、`FfmpegDecoder(30)` 之前。
class WinNativeDecoder implements RawDecoder {
  WinNativeDecoder();

  @override
  String get id => 'win-native';

  @override
  int get priority => 15;

  static const Set<ImageFormat> supportedFormats = {
    ImageFormat.tga,
    ImageFormat.exr,
    ImageFormat.hdr,
    ImageFormat.psd,
    ImageFormat.pnm,
    ImageFormat.qoi,
  };

  static bool supportsFormat(ImageFormat fmt) => supportedFormats.contains(fmt);

  static int formatHintFor(ImageFormat fmt) {
    return switch (fmt) {
      ImageFormat.tga => 1,
      ImageFormat.exr => 2,
      ImageFormat.hdr => 3,
      ImageFormat.psd => 4,
      ImageFormat.pnm => 5,
      ImageFormat.qoi => 6,
      _ => 0,
    };
  }

  @override
  bool supports(ImageFormat fmt) => supportedFormats.contains(fmt);

  @override
  Future<bool> isAvailable() async =>
      Platform.isWindows && WinNative.isAvailable;

  @override
  void dispose() {}

  @override
  Future<RawImageData> decode(
    String path, {
    required int targetWidth,
    int maxFrames = 1,
  }) async {
    if (!Platform.isWindows || !WinNative.isAvailable) {
      throw DecoderException(id, '原生解码库不可用');
    }
    final sniff = await FormatSniffer.sniffFile(path);
    final hint = formatHintFor(sniff.format);
    final decoded = WinNative.decodeImageFileInCurrentIsolate(
      path,
      formatHint: hint,
      targetWidth: targetWidth,
    );
    if (decoded == null) {
      throw DecoderException(id, '原生解码失败或格式变体不受支持');
    }
    return RawImageData.pixels(
      frames: [decoded.bgra],
      width: decoded.width,
      height: decoded.height,
      format: RawPixelFormat.bgra8888,
      naturalWidth: decoded.naturalWidth,
      naturalHeight: decoded.naturalHeight,
      decoderId: id,
    );
  }
}
