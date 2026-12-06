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

/// Windows 原生辅助库 `lime_native.dll` 的 FFI 绑定。
///
/// 全部耗时 COM / Shell / WIC 调用均通过后台 Isolate 执行，避免阻塞 UI 线程。
class WinNative {
  WinNative._();

  static bool _resolved = false;
  static String? _dllPath;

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
        DynamicLibrary.open(candidate);
        _dllPath = candidate;
        return _dllPath;
      } catch (_) {}
    }
    return null;
  }

  static bool get isAvailable => resolveDllPath() != null;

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
