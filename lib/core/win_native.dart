import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

typedef _PathCallNative = Int32 Function(Pointer<Utf16>);
typedef _PathCallDart = int Function(Pointer<Utf16>);

typedef _CopyRgbaNative = Int32 Function(Pointer<Uint8>, Int32, Int32);
typedef _CopyRgbaDart = int Function(Pointer<Uint8>, int, int);

typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);

typedef _ScanDirNative =
    Int32 Function(
      Pointer<Utf16>,
      Int32,
      Int32,
      Pointer<Utf16>,
      Pointer<Pointer<Uint8>>,
      Pointer<Uint32>,
    );
typedef _ScanDirDart =
    int Function(
      Pointer<Utf16>,
      int,
      int,
      Pointer<Utf16>,
      Pointer<Pointer<Uint8>>,
      Pointer<Uint32>,
    );

typedef _NaturalCompareNative =
    Int32 Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _NaturalCompareDart = int Function(Pointer<Utf16>, Pointer<Utf16>);

typedef _SortIndicesNative =
    Int32 Function(
      Pointer<Uint8>,
      Uint32,
      Int32,
      Int32,
      Pointer<Int32>,
    );
typedef _SortIndicesDart =
    int Function(Pointer<Uint8>, int, int, int, Pointer<Int32>);

typedef _ShellThumbNative =
    Int32 Function(
      Pointer<Utf16>,
      Int32,
      Int32,
      Pointer<Pointer<Uint8>>,
      Pointer<Int32>,
      Pointer<Int32>,
    );
typedef _ShellThumbDart =
    int Function(
      Pointer<Utf16>,
      int,
      int,
      Pointer<Pointer<Uint8>>,
      Pointer<Int32>,
      Pointer<Int32>,
    );

typedef _ProbeSizesNative =
    Int32 Function(Pointer<Uint8>, Uint32, Int32, Int32, Pointer<Int32>);
typedef _ProbeSizesDart =
    int Function(Pointer<Uint8>, int, int, int, Pointer<Int32>);

class NativeDirEntry {
  const NativeDirEntry({
    required this.path,
    required this.size,
    required this.modifiedMs,
  });

  final String path;
  final int size;
  final int modifiedMs;
}

class NativeThumbData {
  const NativeThumbData({
    required this.bgra,
    required this.width,
    required this.height,
  });

  final Uint8List bgra;
  final int width;
  final int height;
}

/// Windows 原生辅助库 `lime_native.dll` 的 FFI 绑定。
///
/// 全部耗时 COM / Shell / WIC 调用均通过后台 Isolate 执行，避免阻塞 UI 线程。
class WinNative {
  WinNative._();

  static bool _resolved = false;
  static String? _dllPath;
  static DynamicLibrary? _cachedLib;
  static _NaturalCompareDart? _naturalCompareFn;

  static String? resolveDllPath() {
    if (_resolved) return _dllPath;
    _resolved = true;
    if (!Platform.isWindows) return null;

    final envPath = Platform.environment['LIME_NATIVE_DLL'];
    final candidates = <String>[
      p.join(p.dirname(Platform.resolvedExecutable), 'lime_native.dll'),
      if (envPath != null && envPath.isNotEmpty) envPath,
      'lime_native.dll',
    ];
    for (final candidate in candidates) {
      if (candidate != 'lime_native.dll' && !File(candidate).existsSync()) {
        continue;
      }
      try {
        _cachedLib = DynamicLibrary.open(candidate);
        _dllPath = candidate;
        return _dllPath;
      } catch (_) {}
    }
    return null;
  }

  static bool get isAvailable => resolveDllPath() != null;

  static DynamicLibrary? _openMainLib() {
    final dll = resolveDllPath();
    if (dll == null) return null;
    return _cachedLib ??= DynamicLibrary.open(dll);
  }

  static Future<bool> moveToTrash(String path) async {
    final dll = resolveDllPath();
    if (dll == null) return false;
    return Isolate.run(() => _callPath(dll, 'lime_move_to_trash', path));
  }

  static Future<bool> revealInExplorer(String path) async {
    final dll = resolveDllPath();
    if (dll == null) return false;
    return Isolate.run(() => _callPath(dll, 'lime_reveal_in_explorer', path));
  }

  static Future<bool> openWithSystem(String path) async {
    final dll = resolveDllPath();
    if (dll == null) return false;
    return Isolate.run(() => _callPath(dll, 'lime_open_with_system', path));
  }

  static Future<bool> copyFileImageToClipboard(String path) async {
    final dll = resolveDllPath();
    if (dll == null) return false;
    return Isolate.run(
      () => _callPath(dll, 'lime_copy_file_image_to_clipboard', path),
    );
  }

  static Future<bool> copyRgbaToClipboard(
    Uint8List rgba,
    int width,
    int height,
  ) async {
    final dll = resolveDllPath();
    if (dll == null || width <= 0 || height <= 0) return false;
    if (rgba.lengthInBytes < width * height * 4) return false;
    final transferable = TransferableTypedData.fromList([rgba]);
    return Isolate.run(() {
      final bytes = transferable.materialize().asUint8List();
      final lib = DynamicLibrary.open(dll);
      final fn = lib.lookupFunction<_CopyRgbaNative, _CopyRgbaDart>(
        'lime_copy_rgba_to_clipboard',
      );
      final ptr = malloc<Uint8>(bytes.length);
      try {
        ptr.asTypedList(bytes.length).setAll(0, bytes);
        return fn(ptr, width, height) != 0;
      } finally {
        malloc.free(ptr);
      }
    });
  }

  static Future<List<NativeDirEntry>?> scanDirectory(
    String dir, {
    bool recursive = false,
    bool includeHidden = false,
    Set<String>? extensions,
  }) async {
    final dll = resolveDllPath();
    if (dll == null) return null;
    final extFilter = (extensions == null || extensions.isEmpty)
        ? ''
        : extensions.join(';');
    return Isolate.run(
      () => _scanDirectorySync(
        dll,
        dir,
        recursive: recursive,
        includeHidden: includeHidden,
        extFilter: extFilter,
      ),
    );
  }

  static int? naturalCompareSync(String a, String b) {
    final lib = _openMainLib();
    if (lib == null) return null;
    final fn = _naturalCompareFn ??= lib
        .lookupFunction<_NaturalCompareNative, _NaturalCompareDart>(
          'lime_natural_compare',
        );
    final wa = a.toNativeUtf16();
    final wb = b.toNativeUtf16();
    try {
      return fn(wa, wb);
    } finally {
      malloc.free(wa);
      malloc.free(wb);
    }
  }

  static List<int>? sortNaturalIndicesSync(
    List<String> names, {
    bool ascending = true,
  }) {
    final lib = _openMainLib();
    if (lib == null) return null;
    if (names.isEmpty) return const <int>[];
    final packed = _packUtf8Strings(names);
    return _sortIndicesWithLib(lib, packed, names.length, ascending: ascending);
  }

  static Future<List<int>?> sortNaturalIndices(
    List<String> names, {
    bool ascending = true,
  }) async {
    final dll = resolveDllPath();
    if (dll == null) return null;
    if (names.isEmpty) return const <int>[];
    final count = names.length;
    final packed = _packUtf8Strings(names);
    final transferable = TransferableTypedData.fromList([packed]);
    return Isolate.run(() {
      final bytes = transferable.materialize().asUint8List();
      final lib = DynamicLibrary.open(dll);
      return _sortIndicesWithLib(lib, bytes, count, ascending: ascending);
    });
  }

  static Future<NativeThumbData?> getShellThumbnail(
    String path,
    int maxSize, {
    bool cacheOnly = true,
  }) async {
    final dll = resolveDllPath();
    if (dll == null) return null;
    return Isolate.run(
      () => getShellThumbnailInCurrentIsolate(
        dll,
        path,
        maxSize,
        cacheOnly: cacheOnly,
      ),
    );
  }

  static NativeThumbData? getShellThumbnailInCurrentIsolate(
    String dll,
    String path,
    int maxSize, {
    bool cacheOnly = true,
  }) {
    final lib = DynamicLibrary.open(dll);
    final fn = lib.lookupFunction<_ShellThumbNative, _ShellThumbDart>(
      'lime_get_shell_thumbnail',
    );
    final freeFn = lib.lookupFunction<_FreeNative, _FreeDart>('lime_free');
    final wide = path.toNativeUtf16();
    final outBgra = malloc<Pointer<Uint8>>();
    final outW = malloc<Int32>();
    final outH = malloc<Int32>();
    outBgra.value = nullptr;
    outW.value = 0;
    outH.value = 0;
    try {
      final rc = fn(wide, maxSize, cacheOnly ? 1 : 0, outBgra, outW, outH);
      final ptr = outBgra.value;
      final w = outW.value;
      final h = outH.value;
      if (rc != 1 || ptr == nullptr || w <= 0 || h <= 0) {
        if (ptr != nullptr) freeFn(ptr.cast<Void>());
        return null;
      }
      final byteCount = w * h * 4;
      final copy = Uint8List.fromList(ptr.asTypedList(byteCount));
      freeFn(ptr.cast<Void>());
      return NativeThumbData(bgra: copy, width: w, height: h);
    } finally {
      malloc.free(wide);
      malloc.free(outBgra);
      malloc.free(outW);
      malloc.free(outH);
    }
  }

  static Future<List<(int, int)>?> probeImageSizesBatch(
    List<String> paths, {
    int maxThreads = 0,
  }) async {
    final dll = resolveDllPath();
    if (dll == null) return null;
    if (paths.isEmpty) return const <(int, int)>[];
    final count = paths.length;
    final packed = _packUtf8Strings(paths);
    final transferable = TransferableTypedData.fromList([packed]);
    return Isolate.run(() {
      final bytes = transferable.materialize().asUint8List();
      final lib = DynamicLibrary.open(dll);
      final fn = lib.lookupFunction<_ProbeSizesNative, _ProbeSizesDart>(
        'lime_probe_image_sizes_batch',
      );
      final inPtr = malloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
      final outSizes = malloc<Int32>(count * 2);
      try {
        if (bytes.isNotEmpty) {
          inPtr.asTypedList(bytes.length).setAll(0, bytes);
        }
        final rc = fn(inPtr, bytes.length, count, maxThreads, outSizes);
        if (rc < 0) return null;
        final list = outSizes.asTypedList(count * 2);
        return <(int, int)>[
          for (var i = 0; i < count; i++) (list[i * 2], list[i * 2 + 1]),
        ];
      } finally {
        malloc.free(inPtr);
        malloc.free(outSizes);
      }
    });
  }

  static List<NativeDirEntry>? _scanDirectorySync(
    String dll,
    String dir, {
    required bool recursive,
    required bool includeHidden,
    required String extFilter,
  }) {
    final lib = DynamicLibrary.open(dll);
    final fn = lib.lookupFunction<_ScanDirNative, _ScanDirDart>(
      'lime_scan_directory',
    );
    final freeFn = lib.lookupFunction<_FreeNative, _FreeDart>('lime_free');
    final wideDir = dir.toNativeUtf16();
    final wideExt = extFilter.isEmpty ? nullptr : extFilter.toNativeUtf16();
    final outBuf = malloc<Pointer<Uint8>>();
    final outLen = malloc<Uint32>();
    outBuf.value = nullptr;
    outLen.value = 0;
    try {
      final ok = fn(
        wideDir,
        recursive ? 1 : 0,
        includeHidden ? 1 : 0,
        wideExt,
        outBuf,
        outLen,
      );
      final ptr = outBuf.value;
      final len = outLen.value;
      if (ok == 0) {
        if (ptr != nullptr) freeFn(ptr.cast<Void>());
        return null;
      }
      if (ptr == nullptr || len < 4) {
        if (ptr != nullptr) freeFn(ptr.cast<Void>());
        return <NativeDirEntry>[];
      }
      final raw = ptr.asTypedList(len);
      final bd = ByteData.sublistView(raw);
      final count = bd.getUint32(0, Endian.little);
      final result = <NativeDirEntry>[];
      var offset = 4;
      for (var i = 0; i < count && offset + 20 <= len; i++) {
        final size = bd.getUint64(offset, Endian.little);
        final modifiedMs = bd.getInt64(offset + 8, Endian.little);
        final pathLen = bd.getUint32(offset + 16, Endian.little);
        offset += 20;
        if (offset + pathLen > len) break;
        final path = utf8.decode(
          Uint8List.sublistView(raw, offset, offset + pathLen),
          allowMalformed: true,
        );
        offset += pathLen;
        result.add(
          NativeDirEntry(path: path, size: size, modifiedMs: modifiedMs),
        );
      }
      freeFn(ptr.cast<Void>());
      return result;
    } finally {
      malloc.free(wideDir);
      if (wideExt != nullptr) malloc.free(wideExt);
      malloc.free(outBuf);
      malloc.free(outLen);
    }
  }

  static List<int>? _sortIndicesWithLib(
    DynamicLibrary lib,
    Uint8List packed,
    int count, {
    required bool ascending,
  }) {
    final fn = lib.lookupFunction<_SortIndicesNative, _SortIndicesDart>(
      'lime_sort_natural_indices',
    );
    final inPtr = malloc<Uint8>(packed.isEmpty ? 1 : packed.length);
    final outIdx = malloc<Int32>(count);
    try {
      if (packed.isNotEmpty) {
        inPtr.asTypedList(packed.length).setAll(0, packed);
      }
      final ok = fn(
        inPtr,
        packed.length,
        count,
        ascending ? 1 : 0,
        outIdx,
      );
      if (ok == 0) return null;
      return List<int>.from(outIdx.asTypedList(count));
    } finally {
      malloc.free(inPtr);
      malloc.free(outIdx);
    }
  }

  static Uint8List _packUtf8Strings(List<String> items) {
    final encoded = <Uint8List>[];
    var total = 0;
    for (final s in items) {
      final bytes = utf8.encode(s);
      encoded.add(bytes);
      total += 4 + bytes.length;
    }
    final buf = Uint8List(total);
    final bd = ByteData.sublistView(buf);
    var off = 0;
    for (final bytes in encoded) {
      bd.setUint32(off, bytes.length, Endian.little);
      off += 4;
      buf.setRange(off, off + bytes.length, bytes);
      off += bytes.length;
    }
    return buf;
  }

  static bool _callPath(String dll, String symbol, String path) {
    final lib = DynamicLibrary.open(dll);
    final fn = lib.lookupFunction<_PathCallNative, _PathCallDart>(symbol);
    final wide = path.toNativeUtf16();
    try {
      return fn(wide) != 0;
    } finally {
      malloc.free(wide);
    }
  }
}

/// 轻量常驻 Windows Shell 缩略图 Worker 池（最多 2 个 Isolate，懒启动，可显式销毁）。
///
/// 避免每次获取缩略图都经历 `Isolate.run` 启动与 `CoInitializeEx` 开销。
class WinThumbPool {
  WinThumbPool({this.size = 2});

  final int size;
  final List<_ThumbWorker> _workers = [];
  final Map<int, Completer<NativeThumbData?>> _pending = {};
  int _nextId = 1;
  bool _disposed = false;
  Future<void>? _starting;

  Future<NativeThumbData?> getThumbnail(
    String path,
    int maxSize, {
    bool cacheOnly = true,
  }) async {
    if (_disposed) return null;
    final dll = WinNative.resolveDllPath();
    if (dll == null) return null;
    await (_starting ??= _startAll(dll));
    if (_disposed || _workers.isEmpty) return null;

    _workers.sort((a, b) => a.inflight.compareTo(b.inflight));
    final worker = _workers.first;
    final id = _nextId++;
    final completer = Completer<NativeThumbData?>();
    _pending[id] = completer;
    worker.inflight++;
    worker.jobs.add(id);
    worker.port.send(_ThumbReq(id, path, maxSize, cacheOnly));
    return completer.future.whenComplete(() => worker.jobs.remove(id));
  }

  Future<void> _startAll(String dll) async {
    final spawned = await Future.wait(
      List.generate(size, (i) async {
        try {
          return await _ThumbWorker.spawn(i, dll, _onMessage);
        } catch (_) {
          return null;
        }
      }),
    );
    if (_disposed) {
      for (final w in spawned) {
        w?.kill();
      }
      return;
    }
    _workers.addAll(spawned.whereType<_ThumbWorker>());
  }

  void _onMessage(_ThumbWorker w, Object? msg) {
    if (msg is _ThumbResp) {
      w.inflight = w.inflight > 0 ? w.inflight - 1 : 0;
      final c = _pending.remove(msg.id);
      if (c != null && !c.isCompleted) {
        if (msg.payload == null || msg.width <= 0 || msg.height <= 0) {
          c.complete(null);
        } else {
          c.complete(
            NativeThumbData(
              bgra: msg.payload!.materialize().asUint8List(),
              width: msg.width,
              height: msg.height,
            ),
          );
        }
      }
      return;
    }
    if (msg is List) {
      final ids = w.jobs.toList();
      w.jobs.clear();
      w.inflight = 0;
      for (final id in ids) {
        final c = _pending.remove(id);
        if (c != null && !c.isCompleted) c.complete(null);
      }
      _workers.remove(w);
      w.kill();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final w in _workers) {
      w.kill();
    }
    _workers.clear();
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
    _starting = null;
  }
}

class _ThumbWorker {
  _ThumbWorker(this.isolate, this.port, this._rp);

  static Future<_ThumbWorker> spawn(
    int index,
    String dll,
    void Function(_ThumbWorker, Object?) onMessage,
  ) async {
    final rp = ReceivePort();
    final ready = Completer<SendPort>();
    late final _ThumbWorker worker;
    rp.listen((msg) {
      if (msg is SendPort) {
        ready.complete(msg);
        return;
      }
      onMessage(worker, msg);
    });
    final iso = await Isolate.spawn(
      _thumbWorkerMain,
      _ThumbInit(rp.sendPort, dll),
      debugName: 'limeimage-thumb-$index',
      onError: rp.sendPort,
      errorsAreFatal: false,
    );
    final port = await ready.future.timeout(const Duration(seconds: 10));
    return worker = _ThumbWorker(iso, port, rp);
  }

  final Isolate isolate;
  final SendPort port;
  final ReceivePort _rp;
  int inflight = 0;
  final Set<int> jobs = {};

  void kill() {
    try {
      port.send(null);
    } catch (_) {}
    isolate.kill(priority: Isolate.beforeNextEvent);
    _rp.close();
  }
}

class _ThumbInit {
  const _ThumbInit(this.reply, this.dll);
  final SendPort reply;
  final String dll;
}

class _ThumbReq {
  const _ThumbReq(this.id, this.path, this.maxSize, this.cacheOnly);
  final int id;
  final String path;
  final int maxSize;
  final bool cacheOnly;
}

class _ThumbResp {
  const _ThumbResp(this.id, this.width, this.height, this.payload);
  final int id;
  final int width;
  final int height;
  final TransferableTypedData? payload;
}

Future<void> _thumbWorkerMain(_ThumbInit init) async {
  final rp = ReceivePort();
  init.reply.send(rp.sendPort);
  await for (final msg in rp) {
    if (msg == null) break;
    if (msg is! _ThumbReq) continue;
    final data = WinNative.getShellThumbnailInCurrentIsolate(
      init.dll,
      msg.path,
      msg.maxSize,
      cacheOnly: msg.cacheOnly,
    );
    if (data == null) {
      init.reply.send(_ThumbResp(msg.id, 0, 0, null));
    } else {
      init.reply.send(
        _ThumbResp(
          msg.id,
          data.width,
          data.height,
          TransferableTypedData.fromList([data.bgra]),
        ),
      );
    }
  }
  rp.close();
}
