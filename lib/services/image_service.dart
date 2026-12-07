import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:exif/exif.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../core/utils.dart';
import '../core/win_native.dart';
import '../models/settings.dart';
import 'decoders/decoder.dart';
import 'decoders/decoder_registry.dart';
import 'decoders/format_sniffer.dart';

class AnimFrame {
  AnimFrame(this.image, this.duration);
  final ui.Image image;
  final Duration duration;
}

/// 缩略图加载取消令牌（卡片滚出视口或复用时立即取消排队）。
class ThumbCancelToken {
  bool _cancelled = false;
  final List<VoidCallback> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final cbs = List<VoidCallback>.of(_listeners);
    _listeners.clear();
    for (final cb in cbs) {
      cb();
    }
  }

  void onCancel(VoidCallback callback) {
    if (_cancelled) {
      callback();
      return;
    }
    _listeners.add(callback);
  }
}

/// 独立缩略图缓存条目，与主图 [DecodedImage] 生命周期彻底隔离。
class ThumbImage {
  ThumbImage({
    required this.path,
    required this.image,
    required this.orientation,
    required this.bucket,
  });

  final String path;
  final ui.Image image;
  final int orientation;
  final int bucket;

  int get memoryBytes => image.width * image.height * 4;

  bool _disposed = false;
  bool get disposed => _disposed;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    image.dispose();
  }
}

/// 一张已解码的图片（静图 = 单帧）
class DecodedImage {
  DecodedImage({
    required this.path,
    required this.naturalWidth,
    required this.naturalHeight,
    required this.decodedWidth,
    required this.frames,
    required this.orientation,
    required this.fileBytes,
    required this.truncatedFrames,
    this.vector = false,
    ui.Codec? stream,
    ui.ImageDescriptor? streamDescriptor,
    ui.ImmutableBuffer? streamBuffer,
    int? totalFrames,
  }) : _codec = stream,
       _desc = streamDescriptor,
       _buffer = streamBuffer,
       _total = totalFrames ?? frames.length,
       _codecNext = stream == null ? 0 : 1 % (totalFrames ?? frames.length);

  final String path;
  final int naturalWidth;
  final int naturalHeight;
  final int decodedWidth;
  final List<AnimFrame> frames;
  final int orientation; // EXIF 1..8
  final int fileBytes;
  bool truncatedFrames;

  /// 矢量图（SVG）：帧是按当前 bucket 重新栅格化出来的，
  /// 所以 decodedWidth 可以超过 naturalWidth，放大时值得再栅格化一次。
  final bool vector;

  bool get animated => _total > 1;
  int get frameCount => _total;
  ui.Image get image => frames.first.image;

  // ---------------------------------------------------------------------------
  // 流式播放：帧数或内存超过缓存上限的长动图不再全部预解码，
  // 而是留住解码器，播放到哪一帧就解到哪一帧（只保留当前帧 + 上一帧）。
  // ---------------------------------------------------------------------------
  ui.Codec? _codec;
  final ui.ImageDescriptor? _desc;
  final ui.ImmutableBuffer? _buffer;
  int _total;

  /// 解码器下一次 getNextFrame() 会吐出的帧号（解码器到尾会自动绕回 0）
  int _codecNext;
  int _curIndex = 0; // 当前可显示帧的帧号；0 且 _cur 为空时用 frames.first
  AnimFrame? _cur;
  AnimFrame? _prev; // 延迟一拍再释放，防止还没重建的 widget 画到已释放的图
  Future<void> _queue = Future.value();

  bool get streaming => _codec != null;

  /// 取第 i 帧；流式模式下若该帧还没解出来，返回最近一帧
  AnimFrame frameAt(int i) {
    if (_codec == null) return frames[i % frames.length];
    final t = i % _total;
    if (_curIndex == t) return _cur ?? frames.first;
    if (t == 0) return frames.first;
    return _cur ?? frames.first;
  }

  /// 确保第 i 帧可用（非流式时立即完成）。调用会被串行化。
  Future<void> ensureFrame(int i) {
    if (_codec == null || _disposed) return Future.value();
    final t = i % _total;
    final f = _queue.then((_) => _advanceTo(t));
    _queue = f.catchError((_) {});
    return f;
  }

  Future<void> _advanceTo(int t) async {
    final codec = _codec;
    if (codec == null || _total <= 1) return;
    final target = t % _total;
    if (_curIndex == target) return;
    ui.Image? pending;
    var pendingDuration = Duration.zero;
    var pendingIndex = -1;
    try {
      // GIF 的帧之间有依赖，只能顺序往前解；跳着走就把中间帧解完扔掉
      while (!_disposed && pendingIndex != target) {
        final f = await codec.getNextFrame();
        if (_disposed) {
          f.image.dispose();
          break;
        }
        pending?.dispose();
        pending = f.image;
        pendingDuration = f.duration;
        pendingIndex = _codecNext;
        _codecNext = (_codecNext + 1) % _total;
      }
    } catch (e) {
      debugPrint('[lime image] 动图流式解码失败: $e');
      await _recoverStreamAfterError();
    }
    if (pending == null) return;
    if (_disposed) {
      pending.dispose();
      return;
    }
    _prev?.image.dispose();
    _prev = _cur;
    _cur = AnimFrame(
      pending,
      pendingDuration.inMilliseconds <= 10
          ? const Duration(milliseconds: 100)
          : pendingDuration,
    );
    _curIndex = pendingIndex;
  }

  /// 流式播放撞上坏帧时，截断到已确认可播帧数并重建 Codec，避免死锁在坏帧上。
  Future<void> _recoverStreamAfterError() async {
    if (_disposed) return;
    final validCount = math.max(1, _codecNext);
    if (validCount < _total) {
      _total = validCount;
      truncatedFrames = true;
    }
    final oldCodec = _codec;
    _codec = null;
    oldCodec?.dispose();
    if (_total <= 1 || _desc == null) {
      _codecNext = 0;
      return;
    }
    try {
      final fresh = await _desc.instantiateCodec();
      if (_disposed) {
        fresh.dispose();
        return;
      }
      _codec = fresh;
      _codecNext = 0;
    } catch (e) {
      debugPrint('[lime image] 重建流式解码器失败: $e');
      _total = 1;
      _codecNext = 0;
    }
  }

  /// EXIF 旋转是否交换宽高
  bool get swapsAxes => orientation >= 5;
  int get displayWidth => swapsAxes ? naturalHeight : naturalWidth;
  int get displayHeight => swapsAxes ? naturalWidth : naturalHeight;

  int get memoryBytes {
    var total = 0;
    for (final f in frames) {
      total += f.image.width * f.image.height * 4;
    }
    // 流式模式额外常驻当前帧 + 上一帧
    if (_codec != null) total += 2 * image.width * image.height * 4;
    return total;
  }

  bool _disposed = false;
  bool get disposed => _disposed;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final f in frames) {
      f.image.dispose();
    }
    _cur?.image.dispose();
    _prev?.image.dispose();
    _cur = null;
    _prev = null;
    _codec?.dispose();
    _desc?.dispose();
    _buffer?.dispose();
  }
}

class _CacheEntry {
  _CacheEntry(this.image);
  final DecodedImage image;
  int pins = 0;
}

class _ThumbJob {
  _ThumbJob(this.key, this.path, this.bucket);
  final String key;
  final String path;
  final int bucket;
  final List<Completer<ThumbImage?>> waiters = [];
  bool running = false;
}

/// 解码 + 缓存 + 预取 + 缩略图管线。核心性能点：
///  1. 按视口尺寸降采样解码，绝不整分辨率进内存
///  2. 分级缓存（bucket），放大时按需再解码更高清版本
///  3. LRU 按字节数限制，正在显示的条目 pin 住不回收
///  4. 独立缩略图 LRU + LIFO 限流队列，不冲刷主图缓存
class ImageService {
  ImageService(this.settings, {int? prefetchConcurrency})
    : prefetchConcurrency = prefetchConcurrency ?? _defaultPrefetch(),
      registry = DecoderRegistry(
        ffmpegPath: settings.ffmpegPath,
        useIsolates: settings.decodeInIsolate,
        isolateCount: settings.decodeIsolateCount,
      );

  static int _defaultPrefetch() =>
      math.min(3, math.max(2, Platform.numberOfProcessors ~/ 4));

  Settings settings;
  final int prefetchConcurrency;

  /// 外部解码器链（WIC / ffmpeg / 内嵌预览）。设置页也要读它做能力展示。
  final DecoderRegistry registry;

  /// 启动后异步跑一次后端探测，不阻塞首帧
  Future<void> warmUp() => registry.initialize();

  /// 设置页改了解码相关项后同步到解码链
  void applySettings() {
    registry.ffmpegPath = settings.ffmpegPath;
    registry.configureIsolates(
      enabled: settings.decodeInIsolate,
      count: settings.decodeIsolateCount,
    );
  }

  final LinkedHashMap<String, _CacheEntry> _cache = LinkedHashMap();
  final Map<String, Future<DecodedImage>> _inflight = {};
  final Map<String, ProbedSize?> _sizeCache = {};
  int _bytes = 0;

  int get cacheBytes => _bytes;
  int get cacheCount => _cache.length;

  // 预取调度控制
  int _prefetchGen = 0;
  int _activeForegroundLoads = 0;
  final List<Completer<void>> _foregroundIdleWaiters = [];

  // 独立缩略图 LRU 与限流队列（与主图完全隔离）
  static const int _thumbCacheLimitBytes = 96 * 1024 * 1024;
  static const int _maxThumbConcurrency = 4;
  static const List<int> _thumbBuckets = [128, 256, 384, 512];
  final LinkedHashMap<String, ThumbImage> _thumbCache = LinkedHashMap();
  int _thumbBytes = 0;
  final Map<String, _ThumbJob> _thumbJobs = {};
  final List<_ThumbJob> _thumbQueue = [];
  int _activeThumbJobs = 0;
  WinThumbPool? _winThumbPool;
  bool _disposed = false;

  static const List<int> _buckets = [
    256,
    512,
    1024,
    1536,
    2048,
    3072,
    4096,
    6144,
    8192,
  ];

  int bucketFor(int targetWidth) {
    for (final b in _buckets) {
      if (targetWidth <= b) return b;
    }
    return math.max(settings.maxDecodeDimension, 8192);
  }

  int _thumbBucketFor(int targetPx) {
    for (final b in _thumbBuckets) {
      if (targetPx <= b) return b;
    }
    return 512;
  }

  String _key(String path, int bucket) => '$path|$bucket';

  /// 已缓存的最佳版本（优先满足 minWidth 的最小版本，否则最大版本）
  DecodedImage? cached(String path, {int? minWidth}) {
    final versions = <DecodedImage>[];
    for (final e in _cache.entries) {
      if (e.key.startsWith('$path|')) versions.add(e.value.image);
    }
    if (versions.isEmpty) return null;
    versions.sort((a, b) => a.decodedWidth.compareTo(b.decodedWidth));
    if (minWidth != null) {
      for (final v in versions) {
        if (v.decodedWidth >= minWidth) return v;
      }
    }
    return versions.last;
  }

  Future<ProbedSize?> size(String path) async => _sizeCache.containsKey(path)
      ? _sizeCache[path]
      : _sizeCache[path] = await probeImageSize(path);

  ProbedSize? sizeSync(String path) => _sizeCache[path];

  /// 批量并发探测一组路径的图片宽高，供漫画模式百页首屏快速预算使用。
  Future<Map<String, ProbedSize?>> probeSizes(List<String> paths) async {
    final out = <String, ProbedSize?>{};
    final missing = <String>[];
    for (final path in paths) {
      if (_sizeCache.containsKey(path)) {
        out[path] = _sizeCache[path];
        continue;
      }
      final img = cached(path);
      if (img != null && !img.disposed) {
        final s = ProbedSize(img.displayWidth, img.displayHeight);
        _sizeCache[path] = s;
        out[path] = s;
        continue;
      }
      if (!out.containsKey(path)) {
        out[path] = null;
        missing.add(path);
      }
    }
    if (missing.isEmpty) return out;

    final fallback = <String>[];
    if (WinNative.isAvailable) {
      final nativeSizes = await WinNative.probeImageSizesBatch(missing);
      if (nativeSizes != null && nativeSizes.length == missing.length) {
        for (var i = 0; i < missing.length; i++) {
          final (w, h) = nativeSizes[i];
          final p = missing[i];
          if (w > 0 && h > 0) {
            final s = ProbedSize(w, h);
            _sizeCache[p] = s;
            out[p] = s;
          } else {
            _sizeCache[p] = null;
          }
        }
        return out;
      }
      fallback.addAll(missing);
    } else {
      fallback.addAll(missing);
    }

    if (fallback.isEmpty) return out;
    var cursor = 0;
    final workers = math.min(4, fallback.length);
    await Future.wait(
      List.generate(workers, (_) async {
        while (cursor < fallback.length && !_disposed) {
          final path = fallback[cursor++];
          final s = await probeImageSize(path);
          _sizeCache[path] = s;
          out[path] = s;
        }
      }),
    );
    return out;
  }

  /// 主入口
  Future<DecodedImage> load(String path, {required int targetWidth}) =>
      _loadInternal(
        path,
        targetWidth: targetWidth,
        pinOnInsert: true,
        foreground: true,
      );

  Future<DecodedImage> _loadInternal(
    String path, {
    required int targetWidth,
    required bool pinOnInsert,
    required bool foreground,
  }) {
    final bucket = bucketFor(targetWidth);
    final key = _key(path, bucket);
    final hit = _cache[key];
    if (hit != null) {
      _touch(key);
      return Future.value(hit.image);
    }
    final existing = _inflight[key];
    if (existing != null) return existing;

    if (foreground) _activeForegroundLoads++;
    final future = _decode(path, bucket).then(
      (img) {
        _insert(key, img, pinOnInsert: pinOnInsert);
        _inflight.remove(key);
        if (foreground) _releaseForegroundLoad();
        return img;
      },
      onError: (Object e, StackTrace st) {
        _inflight.remove(key);
        if (foreground) _releaseForegroundLoad();
        throw e;
      },
    );
    _inflight[key] = future;
    return future;
  }

  void _releaseForegroundLoad() {
    if (_activeForegroundLoads > 0) {
      _activeForegroundLoads--;
    }
    if (_activeForegroundLoads == 0 && _foregroundIdleWaiters.isNotEmpty) {
      final waiters = List<Completer<void>>.of(_foregroundIdleWaiters);
      _foregroundIdleWaiters.clear();
      for (final w in waiters) {
        if (!w.isCompleted) w.complete();
      }
    }
  }

  Future<void> _waitForForegroundIdle() {
    if (_activeForegroundLoads == 0) return Future.value();
    final c = Completer<void>();
    _foregroundIdleWaiters.add(c);
    return c.future;
  }

  /// 立即取消尚未开始的排队预取（翻页切换新图时调用）。
  void cancelPrefetch() {
    _prefetchGen++;
  }

  Future<void> prefetch(Iterable<String> paths, int targetWidth) async {
    final gen = ++_prefetchGen;
    if (_disposed) return;
    final bucket = bucketFor(targetWidth);
    final queue = <String>[];
    final seen = <String>{};
    for (final path in paths) {
      if (!seen.add(path)) continue;
      if (_cache.containsKey(_key(path, bucket))) continue;
      queue.add(path);
    }
    if (queue.isEmpty) return;

    var cursor = 0;
    final workers = math.min(math.max(1, prefetchConcurrency), queue.length);
    await Future.wait(
      List.generate(workers, (_) async {
        while (true) {
          if (_disposed || gen != _prefetchGen) return;
          if (_activeForegroundLoads > 0) {
            await _waitForForegroundIdle();
            if (_disposed || gen != _prefetchGen) return;
          }
          if (cursor >= queue.length) return;
          final path = queue[cursor++];
          if (_cache.containsKey(_key(path, bucket))) continue;
          try {
            await _loadInternal(
              path,
              targetWidth: targetWidth,
              pinOnInsert: false,
              foreground: false,
            );
          } catch (_) {}
          if (_disposed || gen != _prefetchGen) return;
          await Future<void>.delayed(Duration.zero);
        }
      }),
    );
  }

  /// 查询缩略图缓存中已有版本（优先满足 [minSize]）。
  ThumbImage? cachedThumbnail(String path, {int? minSize}) {
    final versions = <ThumbImage>[];
    for (final e in _thumbCache.entries) {
      if (e.key.startsWith('$path|') && !e.value.disposed) {
        versions.add(e.value);
      }
    }
    if (versions.isEmpty) return null;
    versions.sort((a, b) => a.bucket.compareTo(b.bucket));
    if (minSize != null) {
      for (final v in versions) {
        if (v.bucket >= minSize) {
          _touchThumb(_key(path, v.bucket));
          return v;
        }
      }
    }
    final best = versions.last;
    _touchThumb(_key(path, best.bucket));
    return best;
  }

  /// 独立限流缩略图加载管线：
  /// 命中独立 LRU / 主图缓存直出 -> Windows Shell 缩略图缓存 -> 轻量降采样单帧解码。
  Future<ThumbImage?> loadThumbnail(
    String path,
    int targetPx, {
    ThumbCancelToken? cancelToken,
  }) {
    if (_disposed || (cancelToken?.isCancelled ?? false)) {
      return Future.value(null);
    }
    final bucket = _thumbBucketFor(targetPx);
    final key = _key(path, bucket);

    final hit = _thumbCache[key];
    if (hit != null && !hit.disposed) {
      _touchThumb(key);
      return Future.value(hit);
    }

    final mainCached = cached(path, minWidth: 1);
    if (mainCached != null && !mainCached.disposed) {
      try {
        final thumb = ThumbImage(
          path: path,
          image: mainCached.image.clone(),
          orientation: mainCached.orientation,
          bucket: bucket,
        );
        _insertThumb(key, thumb);
        return Future.value(thumb);
      } catch (_) {}
    }

    final completer = Completer<ThumbImage?>();
    final existing = _thumbJobs[key];
    if (existing != null) {
      existing.waiters.add(completer);
      if (!existing.running) {
        _thumbQueue.remove(existing);
        _thumbQueue.add(existing);
      }
      _bindThumbCancel(existing, completer, cancelToken);
      return completer.future;
    }

    final job = _ThumbJob(key, path, bucket)..waiters.add(completer);
    _thumbJobs[key] = job;
    _thumbQueue.add(job);
    _bindThumbCancel(job, completer, cancelToken);
    _pumpThumbQueue();
    return completer.future;
  }

  void _bindThumbCancel(
    _ThumbJob job,
    Completer<ThumbImage?> completer,
    ThumbCancelToken? token,
  ) {
    token?.onCancel(() {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
      job.waiters.remove(completer);
      if (!job.running && job.waiters.isEmpty) {
        _thumbQueue.remove(job);
        _thumbJobs.remove(job.key);
      }
    });
  }

  void _pumpThumbQueue() {
    while (!_disposed &&
        _activeThumbJobs < _maxThumbConcurrency &&
        _thumbQueue.isNotEmpty) {
      final job = _thumbQueue.removeLast(); // LIFO：最新进入视口的网格卡片优先
      if (job.waiters.isEmpty) {
        _thumbJobs.remove(job.key);
        continue;
      }
      job.running = true;
      _activeThumbJobs++;
      unawaited(_executeThumbJob(job));
    }
  }

  Future<void> _executeThumbJob(_ThumbJob job) async {
    ThumbImage? result;
    try {
      if (!_disposed && job.waiters.isNotEmpty) {
        if (WinNative.isAvailable) {
          final pool = _winThumbPool ??= WinThumbPool();
          final nativeThumb = await pool.getThumbnail(
            job.path,
            job.bucket,
            cacheOnly: true,
          );
          if (nativeThumb != null && !_disposed && job.waiters.isNotEmpty) {
            final img = await _uploadRawBgra(
              nativeThumb.bgra,
              nativeThumb.width,
              nativeThumb.height,
            );
            result = ThumbImage(
              path: job.path,
              image: img,
              orientation: 1,
              bucket: job.bucket,
            );
          }
        }
        if (result == null && !_disposed && job.waiters.isNotEmpty) {
          result = await _decodeThumbFallback(job.path, job.bucket);
        }
      }
    } catch (_) {
      result = null;
    } finally {
      _activeThumbJobs = math.max(0, _activeThumbJobs - 1);
      _thumbJobs.remove(job.key);
    }

    if (_disposed) {
      result?.dispose();
      result = null;
    } else if (result != null) {
      if (job.waiters.isEmpty) {
        result.dispose();
        result = null;
      } else {
        _insertThumb(job.key, result);
      }
    }

    final waiters = List<Completer<ThumbImage?>>.of(job.waiters);
    job.waiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.complete(result);
    }
    _pumpThumbQueue();
  }

  Future<ui.Image> _uploadRawBgra(Uint8List bgra, int width, int height) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bgra);
    final desc = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      pixelFormat: ui.PixelFormat.bgra8888,
    );
    ui.Codec? codec;
    try {
      codec = await desc.instantiateCodec();
      final frame = await codec.getNextFrame();
      return frame.image;
    } finally {
      codec?.dispose();
      desc.dispose();
      buffer.dispose();
    }
  }

  Future<ThumbImage?> _decodeThumbFallback(String path, int bucket) async {
    final info = await FormatSniffer.readHeadAndSniff(path);
    if (info.sniff.format.skiaNative) {
      try {
        final orientation = settings.applyExifOrientation
            ? await _resolveOrientation(path, info)
            : 1;
        final buffer = await ui.ImmutableBuffer.fromFilePath(path);
        ui.ImageDescriptor? desc;
        ui.Codec? codec;
        try {
          desc = await ui.ImageDescriptor.encoded(buffer);
          final natW = desc.width;
          final natH = desc.height;
          if (natW <= 0 || natH <= 0) return null;
          final targetW = math.max(1, math.min(natW, bucket));
          final targetH = math.max(1, (natH * targetW / natW).round());
          codec = await desc.instantiateCodec(
            targetWidth: targetW == natW ? null : targetW,
            targetHeight: targetW == natW ? null : targetH,
          );
          final f = await codec.getNextFrame();
          return ThumbImage(
            path: path,
            image: f.image,
            orientation: orientation,
            bucket: bucket,
          );
        } finally {
          codec?.dispose();
          desc?.dispose();
          buffer.dispose();
        }
      } catch (_) {
        // Skia 对部分畸形图解码失败时，继续尝试外部解码器兜底
      }
    }

    if (info.sniff.format == ImageFormat.svg) {
      final svgImg = await _decodeSvg(path, bucket, info.fileBytes);
      try {
        return ThumbImage(
          path: path,
          image: svgImg.image.clone(),
          orientation: 1,
          bucket: bucket,
        );
      } finally {
        svgImg.dispose();
      }
    }

    final raw = await registry.decode(
      path,
      info.sniff,
      targetWidth: bucket,
      maxFrames: 1,
    );
    final orientation = settings.applyExifOrientation ? raw.orientation : 1;
    if (raw.isEncoded) {
      final buffer = await ui.ImmutableBuffer.fromUint8List(raw.encoded!);
      ui.ImageDescriptor? desc;
      ui.Codec? codec;
      try {
        desc = await ui.ImageDescriptor.encoded(buffer);
        final natW = desc.width;
        final natH = desc.height;
        final targetW = math.max(1, math.min(natW, bucket));
        final targetH = math.max(1, (natH * targetW / natW).round());
        codec = await desc.instantiateCodec(
          targetWidth: targetW == natW ? null : targetW,
          targetHeight: targetW == natW ? null : targetH,
        );
        final f = await codec.getNextFrame();
        return ThumbImage(
          path: path,
          image: f.image,
          orientation: orientation,
          bucket: bucket,
        );
      } finally {
        codec?.dispose();
        desc?.dispose();
        buffer.dispose();
      }
    }

    if (raw.frames.isEmpty) return null;
    final pixelFormat = raw.format == RawPixelFormat.bgra8888
        ? ui.PixelFormat.bgra8888
        : ui.PixelFormat.rgba8888;
    final buffer = await ui.ImmutableBuffer.fromUint8List(raw.frames.first);
    final desc = ui.ImageDescriptor.raw(
      buffer,
      width: raw.width,
      height: raw.height,
      pixelFormat: pixelFormat,
    );
    ui.Codec? codec;
    try {
      codec = await desc.instantiateCodec();
      final f = await codec.getNextFrame();
      return ThumbImage(
        path: path,
        image: f.image,
        orientation: orientation,
        bucket: bucket,
      );
    } finally {
      codec?.dispose();
      desc.dispose();
      buffer.dispose();
    }
  }

  /// 漫画模式等“同屏多张”的场景里，当前可见的所有图都不能被 pin/LRU 捣掉，
  /// 否则一边滚一边被 dispose，画面就一闪一闪。
  final Set<String> keepAlive = <String>{};

  void pin(String path) {
    for (final e in _cache.entries) {
      final owner = e.key.substring(0, e.key.lastIndexOf('|'));
      // 只保护当前图 + 可见的漫画页，其他的交给 LRU，
      // 否则 pin 会愈积愈多导致缓存无法回收
      e.value.pins = (owner == path || keepAlive.contains(owner)) ? 1 : 0;
    }
  }

  void unpinAll() {
    for (final e in _cache.values) {
      e.pins = 0;
    }
  }

  void evict(String path) {
    final keys = _cache.keys.where((k) => k.startsWith('$path|')).toList();
    for (final k in keys) {
      final e = _cache.remove(k);
      if (e != null) {
        _bytes -= e.image.memoryBytes;
        e.image.dispose();
      }
    }
    final thumbKeys = _thumbCache.keys
        .where((k) => k.startsWith('$path|'))
        .toList();
    for (final k in thumbKeys) {
      final t = _thumbCache.remove(k);
      if (t != null) {
        _thumbBytes -= t.memoryBytes;
        t.dispose();
      }
    }
    _sizeCache.remove(path);
  }

  void clear() {
    cancelPrefetch();
    for (final e in _cache.values) {
      e.image.dispose();
    }
    _cache.clear();
    _bytes = 0;

    for (final t in _thumbCache.values) {
      t.dispose();
    }
    _thumbCache.clear();
    _thumbBytes = 0;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancelPrefetch();
    for (final job in _thumbQueue) {
      for (final w in job.waiters) {
        if (!w.isCompleted) w.complete(null);
      }
      job.waiters.clear();
    }
    _thumbQueue.clear();
    _thumbJobs.clear();
    for (final w in _foregroundIdleWaiters) {
      if (!w.isCompleted) w.complete();
    }
    _foregroundIdleWaiters.clear();
    _winThumbPool?.dispose();
    _winThumbPool = null;
    clear();
    registry.dispose();
  }

  void _touch(String key) {
    final e = _cache.remove(key);
    if (e != null) _cache[key] = e;
  }

  void _insert(String key, DecodedImage img, {required bool pinOnInsert}) {
    final entry = _CacheEntry(img);
    // 刚解码出来的图按需保护，防止主图在 _trim() 里被立即 dispose
    entry.pins = pinOnInsert ? 1 : 0;
    _cache[key] = entry;
    _bytes += img.memoryBytes;
    _trim();
  }

  void _trim() {
    final limit = settings.maxCacheMB * 1024 * 1024;
    if (_bytes <= limit) return;
    final keys = _cache.keys.toList();
    for (final k in keys) {
      if (_bytes <= limit) break;
      final e = _cache[k]!;
      final owner = k.substring(0, k.lastIndexOf('|'));
      if (e.pins > 0 || keepAlive.contains(owner)) continue;
      _cache.remove(k);
      _bytes -= e.image.memoryBytes;
      e.image.dispose();
    }
  }

  void _touchThumb(String key) {
    final t = _thumbCache.remove(key);
    if (t != null) _thumbCache[key] = t;
  }

  void _insertThumb(String key, ThumbImage thumb) {
    final old = _thumbCache.remove(key);
    if (old != null) {
      _thumbBytes -= old.memoryBytes;
      old.dispose();
    }
    _thumbCache[key] = thumb;
    _thumbBytes += thumb.memoryBytes;
    _trimThumbs(keepKey: key);
  }

  void _trimThumbs({String? keepKey}) {
    if (_thumbBytes <= _thumbCacheLimitBytes) return;
    final keys = _thumbCache.keys.toList();
    for (final k in keys) {
      if (_thumbBytes <= _thumbCacheLimitBytes) break;
      if (k == keepKey) continue;
      final t = _thumbCache.remove(k);
      if (t != null) {
        _thumbBytes -= t.memoryBytes;
        t.dispose();
      }
    }
  }

  Future<DecodedImage> _decode(String path, int bucket) async {
    final info = await FormatSniffer.readHeadAndSniff(path);

    // Skia 能直接吃的格式优先走内置路径，失败时降级外部解码器（WIC / ffmpeg）兜底
    if (info.sniff.format.skiaNative) {
      try {
        return await _decodeNative(path, bucket, info);
      } catch (e, st) {
        try {
          return await _decodeExternal(
            path,
            bucket,
            info.fileBytes,
            info.sniff,
          );
        } catch (_) {
          Error.throwWithStackTrace(e, st);
        }
      }
    }
    // SVG 是矢量：按 bucket 重新栅格化，别塞进位图管线
    if (info.sniff.format == ImageFormat.svg) {
      return _decodeSvg(path, bucket, info.fileBytes);
    }
    return _decodeExternal(path, bucket, info.fileBytes, info.sniff);
  }

  // ---------------------------------------------------------------------------
  // SVG：每个 bucket 单独栅格化一次，缩放永远清晰
  // ---------------------------------------------------------------------------
  Future<DecodedImage> _decodeSvg(
    String path,
    int bucket,
    int fileBytes,
  ) async {
    final raw = await File(path).readAsBytes();
    // .svgz / 被 gzip 过的 .svg
    final bytes = (raw.length > 2 && raw[0] == 0x1F && raw[1] == 0x8B)
        ? Uint8List.fromList(gzip.decode(raw))
        : raw;
    final text = utf8.decode(bytes, allowMalformed: true);

    final info = await vg.loadPicture(SvgStringLoader(text), null);
    try {
      var logicalW = info.size.width;
      var logicalH = info.size.height;
      if (!logicalW.isFinite || logicalW <= 0) logicalW = 512;
      if (!logicalH.isFinite || logicalH <= 0) logicalH = 512;

      final maxDim = settings.maxDecodeDimension;
      var rasterW = math.min(bucket, maxDim).toDouble();
      var rasterH = logicalH * rasterW / logicalW;
      if (rasterH > maxDim) {
        rasterH = maxDim.toDouble();
        rasterW = logicalW * rasterH / logicalH;
      }
      final rw = math.max(1, rasterW.round());
      final rh = math.max(1, rasterH.round());

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.scale(rw / logicalW, rh / logicalH);
      canvas.drawPicture(info.picture);
      final pic = recorder.endRecording();
      final image = await pic.toImage(rw, rh);
      pic.dispose();

      return DecodedImage(
        path: path,
        naturalWidth: logicalW.round(),
        naturalHeight: logicalH.round(),
        decodedWidth: rw,
        frames: [AnimFrame(image, Duration.zero)],
        orientation: 1,
        fileBytes: fileBytes,
        truncatedFrames: false,
        vector: true,
      );
    } finally {
      info.picture.dispose();
    }
  }

  /// 外部解码器路径：WIC / ffmpeg / 内嵌预览
  Future<DecodedImage> _decodeExternal(
    String path,
    int bucket,
    int fileBytes,
    SniffResult sniff,
  ) async {
    final maxFrames = sniff.format.animated
        ? math.max(1, settings.animMaxCachedFrames)
        : 1;

    final RawImageData raw;
    try {
      raw = await registry.decode(
        path,
        sniff,
        targetWidth: bucket,
        maxFrames: maxFrames,
      );
    } catch (e) {
      debugPrint('[lime image] $path 解码失败: $e');
      rethrow;
    }

    final orientation = settings.applyExifOrientation ? raw.orientation : 1;

    // 形态一：解码器给的是编码字节（内嵌 JPEG 预览），
    // 直接复用 Skia 的 encoded 路径，白拿降采样。
    if (raw.isEncoded) {
      final buffer = await ui.ImmutableBuffer.fromUint8List(raw.encoded!);
      return _decodeFromBuffer(
        path: path,
        buffer: buffer,
        bucket: bucket,
        fileBytes: fileBytes,
        orientation: orientation,
      );
    }

    // 形态二：已经是目标尺寸的原始像素，不需要再缩
    final pixelFormat = raw.format == RawPixelFormat.bgra8888
        ? ui.PixelFormat.bgra8888
        : ui.PixelFormat.rgba8888;

    final frames = <AnimFrame>[];
    var truncated = false;
    const budget = 256 * 1024 * 1024;
    var used = 0;

    try {
      for (var i = 0; i < raw.frames.length; i++) {
        final cost = raw.width * raw.height * 4;
        if (frames.isNotEmpty && used + cost > budget) {
          truncated = true;
          break;
        }
        used += cost;
        final buffer = await ui.ImmutableBuffer.fromUint8List(raw.frames[i]);
        final desc = ui.ImageDescriptor.raw(
          buffer,
          width: raw.width,
          height: raw.height,
          pixelFormat: pixelFormat,
        );
        ui.Codec? codec;
        try {
          codec = await desc.instantiateCodec();
          final f = await codec.getNextFrame();
          final d = raw.delays.length > i ? raw.delays[i] : Duration.zero;
          frames.add(
            AnimFrame(
              f.image,
              d.inMilliseconds <= 10 && raw.frames.length > 1
                  ? const Duration(milliseconds: 100)
                  : d,
            ),
          );
        } finally {
          codec?.dispose();
          desc.dispose();
          buffer.dispose();
        }
      }
    } catch (_) {
      for (final f in frames) {
        f.image.dispose();
      }
      rethrow;
    }

    if (frames.isEmpty) {
      throw DecoderException(raw.decoderId, '解码后没有任何帧');
    }

    return DecodedImage(
      path: path,
      naturalWidth: raw.naturalWidth > 0 ? raw.naturalWidth : raw.width,
      naturalHeight: raw.naturalHeight > 0 ? raw.naturalHeight : raw.height,
      decodedWidth: raw.width,
      frames: frames,
      orientation: orientation,
      fileBytes: fileBytes,
      truncatedFrames: truncated,
    );
  }

  Future<DecodedImage> _decodeNative(
    String path,
    int bucket,
    FileHeadInfo info,
  ) async {
    final orientation = settings.applyExifOrientation
        ? await _resolveOrientation(path, info)
        : 1;
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    var frameErrorTruncated = false;
    final nativeImg = await _decodeFromBuffer(
      path: path,
      buffer: buffer,
      bucket: bucket,
      fileBytes: info.fileBytes,
      orientation: orientation,
      onFrameError: () => frameErrorTruncated = true,
    );
    // Skia 动图解到中途某帧报错（如 Wuffs 报 Could not getPixels for frame N）时，
    // 尝试交给外部宽容解码器（如 Windows WIC GIF 合成）看能否救回更多帧。
    if (frameErrorTruncated) {
      try {
        final ext = await _decodeExternal(
          path,
          bucket,
          info.fileBytes,
          info.sniff,
        );
        if (ext.frameCount > nativeImg.frameCount) {
          nativeImg.dispose();
          return ext;
        }
        ext.dispose();
      } catch (_) {}
    }
    return nativeImg;
  }

  /// 编码字节 -> DecodedImage。原来 _decode 的主体，抽出来给两条路径共用。
  Future<DecodedImage> _decodeFromBuffer({
    required String path,
    required ui.ImmutableBuffer buffer,
    required int bucket,
    required int fileBytes,
    required int orientation,
    VoidCallback? onFrameError,
  }) async {
    ui.ImageDescriptor? desc;
    var keepAlive = false; // 流式播放时解码器与缓冲区交给 DecodedImage 管理
    try {
      desc = await ui.ImageDescriptor.encoded(buffer);
      final natW = desc.width;
      final natH = desc.height;
      final maxDim = settings.maxDecodeDimension;

      var targetW = math.min(natW, bucket);
      // 保证长边不超过纹理上限
      final longSide = natW >= natH ? targetW : (targetW * natH / natW).round();
      if (longSide > maxDim) {
        targetW = natW >= natH
            ? maxDim
            : math.max(1, (maxDim * natW / natH).round());
      }
      if (targetW < 1) targetW = 1;
      final targetH = math.max(1, (natH * targetW / natW).round());
      final scaled = targetW != natW;
      final canRetryUnscaled = scaled && math.max(natW, natH) <= maxDim;

      ({DecodedImage image, bool keepAlive, bool frameError})? primary;
      Object? primaryError;
      StackTrace? primaryStack;
      try {
        primary = await _decodeFromDescriptor(
          path: path,
          buffer: buffer,
          desc: desc,
          natW: natW,
          natH: natH,
          targetW: targetW,
          targetH: targetH,
          scaled: scaled,
          fileBytes: fileBytes,
          orientation: orientation,
        );
      } catch (e, st) {
        primaryError = e;
        primaryStack = st;
      }

      // 缩放多帧解码触发 Skia 报错（第 0 帧失败或中途帧失败）时，
      // 在不超纹理上限的前提下用原尺寸重解一次，往往可直接恢复全部帧。
      if (canRetryUnscaled && (primary == null || primary.frameError)) {
        try {
          final unscaled = await _decodeFromDescriptor(
            path: path,
            buffer: buffer,
            desc: desc,
            natW: natW,
            natH: natH,
            targetW: natW,
            targetH: natH,
            scaled: false,
            fileBytes: fileBytes,
            orientation: orientation,
          );
          if (primary == null ||
              !unscaled.frameError ||
              unscaled.image.frameCount > primary.image.frameCount) {
            primary?.image.dispose();
            primary = unscaled;
          } else {
            unscaled.image.dispose();
          }
        } catch (_) {}
      }

      if (primary == null) {
        Error.throwWithStackTrace(primaryError!, primaryStack!);
      }
      keepAlive = primary.keepAlive;
      if (primary.frameError) onFrameError?.call();
      return primary.image;
    } finally {
      if (!keepAlive) {
        desc?.dispose();
        buffer.dispose();
      }
    }
  }

  Future<({DecodedImage image, bool keepAlive, bool frameError})>
  _decodeFromDescriptor({
    required String path,
    required ui.ImmutableBuffer buffer,
    required ui.ImageDescriptor desc,
    required int natW,
    required int natH,
    required int targetW,
    required int targetH,
    required bool scaled,
    required int fileBytes,
    required int orientation,
  }) async {
    ui.Codec? codec;
    final frames = <AnimFrame>[];
    var keepAlive = false;
    var committed = false;
    try {
      codec = await desc.instantiateCodec(
        targetWidth: scaled ? targetW : null,
        targetHeight: scaled ? targetH : null,
      );

      final maxFrames = math.max(1, settings.animMaxCachedFrames);
      final total = codec.frameCount;
      var truncated = false;
      var frameError = false;
      if (total <= 1) {
        final f = await codec.getNextFrame();
        frames.add(AnimFrame(f.image, f.duration));
      } else if (total > maxFrames ||
          targetW * targetH * 4 * total > _animBudget) {
        // 长动图：全部预解码会爆内存，改成边播边解
        final f = await codec.getNextFrame();
        frames.add(
          AnimFrame(
            f.image,
            f.duration.inMilliseconds <= 10
                ? const Duration(milliseconds: 100)
                : f.duration,
          ),
        );
        keepAlive = true;
        committed = true;
        return (
          image: DecodedImage(
            path: path,
            naturalWidth: natW,
            naturalHeight: natH,
            decodedWidth: frames.first.image.width,
            frames: frames,
            orientation: orientation,
            fileBytes: fileBytes,
            truncatedFrames: false,
            stream: codec,
            streamDescriptor: desc,
            streamBuffer: buffer,
            totalFrames: total,
          ),
          keepAlive: true,
          frameError: false,
        );
      } else {
        // 动图：放得下就全部缓存，播放零开销；中途某帧损坏时保留已成功解码的前序帧
        const budget = _animBudget;
        var used = 0;
        final limit = math.min(total, maxFrames);
        for (var i = 0; i < limit; i++) {
          final ui.FrameInfo f;
          try {
            f = await codec.getNextFrame();
          } catch (e) {
            if (frames.isEmpty) rethrow;
            debugPrint(
              '[lime image] 动图第 $i 帧解码失败，保留前 ${frames.length} 帧: $e',
            );
            truncated = true;
            frameError = true;
            break;
          }
          final cost = f.image.width * f.image.height * 4;
          if (used + cost > budget && frames.isNotEmpty) {
            f.image.dispose();
            truncated = true;
            break;
          }
          used += cost;
          frames.add(
            AnimFrame(
              f.image,
              f.duration.inMilliseconds <= 10
                  ? const Duration(milliseconds: 100)
                  : f.duration,
            ),
          );
        }
        if (frames.length < total) truncated = true;
      }

      committed = true;
      return (
        image: DecodedImage(
          path: path,
          naturalWidth: natW,
          naturalHeight: natH,
          decodedWidth: frames.first.image.width,
          frames: frames,
          orientation: orientation,
          fileBytes: fileBytes,
          truncatedFrames: truncated,
        ),
        keepAlive: false,
        frameError: frameError,
      );
    } finally {
      if (!keepAlive) {
        codec?.dispose();
      }
      if (!committed) {
        for (final f in frames) {
          f.image.dispose();
        }
      }
    }
  }

  static const int _animBudget = 256 * 1024 * 1024;

  Future<int> _resolveOrientation(String path, FileHeadInfo info) async {
    final fast = FormatSniffer.parseExifOrientationFast(
      info.head,
      info.sniff.format,
    );
    if (fast != null) return fast;
    if (info.fileBytes <= info.head.length) return 1;
    if (info.sniff.format == ImageFormat.webp) {
      return FormatSniffer.readWebpExifOrientationFromFile(path);
    }
    return _readOrientationFallback(File(path));
  }

  Future<int> _readOrientationFallback(File file) async {
    try {
      final raf = await file.open();
      final head = await raf.read(math.min(await raf.length(), 512 * 1024));
      await raf.close();
      final tags = await readExifFromBytes(head);
      final o = tags['Image Orientation']?.values.toList().first;
      if (o is int) return o;
      final printable = tags['Image Orientation']?.printable ?? '';
      if (printable.contains('Rotated 90 CW')) return 6;
      if (printable.contains('Rotated 180')) return 3;
      if (printable.contains('Rotated 90 CCW')) return 8;
      if (printable.contains('Mirrored horizontal')) return 2;
      return 1;
    } catch (_) {
      return 1;
    }
  }

  /// 完整 EXIF（状态悬浮窗用）
  Future<Map<String, String>> readExif(String path) async {
    try {
      final file = File(path);
      final raf = await file.open();
      final head = await raf.read(math.min(await raf.length(), 1024 * 1024));
      await raf.close();
      final tags = await readExifFromBytes(head);
      return {
        for (final e in tags.entries)
          if (!e.key.contains('Thumbnail') && e.value.printable.length < 120)
            e.key: e.value.printable,
      };
    } catch (e) {
      debugPrint('[lime image] EXIF 读取失败: $e');
      return {};
    }
  }
}
