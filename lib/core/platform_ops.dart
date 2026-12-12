import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'win_native.dart';

/// 原生冷启动接管状态（Windows wWinMain 在 Flutter Engine 启动前完成单实例与建窗）。
class NativeBootstrapInfo {
  const NativeBootstrapInfo({
    this.nativeSingleInstance = false,
    this.initialBoundsApplied = false,
    this.initialStageWindow = false,
  });

  final bool nativeSingleInstance;
  final bool initialBoundsApplied;
  final bool initialStageWindow;
}

/// 与系统交互的杂项操作（回收站 / 文件管理器 / 单实例 / 原生打开文件事件）
class PlatformOps {
  PlatformOps._();

  static const _channel = MethodChannel('limeimage/platform');

  /// macOS: Finder 双击、拖到 Dock 图标打开文件时由原生侧推送过来
  static final StreamController<List<String>> _openFiles =
      StreamController<List<String>>.broadcast();
  static Stream<List<String>> get openFileEvents => _openFiles.stream;

  /// Windows 原生桌面拖窗结束回调（左键松开、失焦或捕获取消时触发）。
  static final StreamController<void> _windowDragEnded =
      StreamController<void>.broadcast();
  static Stream<void> get windowDragEndedEvents => _windowDragEnded.stream;

  static bool _grabbingCursor = false;
  static bool? _lastStageEnabled;
  static bool? _lastStageCaptureAll;
  static ui.Rect? _lastStageRect;

  @visibleForTesting
  static bool forceNativeWindowOpsForTest = false;

  @visibleForTesting
  static bool forceNativeStageForTest = false;

  @visibleForTesting
  static bool disableNativeStageForTest = false;

  static bool get _supportsNativeWindowOps =>
      Platform.isWindows || forceNativeWindowOpsForTest;

  /// 当前平台是否支持原生无闪烁桌面拖窗通道（Windows 原生捕获拖窗）。
  static bool get supportsNativeWindowDrag => _supportsNativeWindowOps;

  /// 当前平台是否支持常驻工作区透明舞台与图片外动态点击穿透。
  static bool get supportsNativeStageWindow =>
      (Platform.isWindows && !disableNativeStageForTest) ||
      forceNativeStageForTest;

  static void emitOpenFiles(List<String> paths) {
    if (paths.isNotEmpty) _openFiles.add(paths);
  }

  static void initChannel() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'openFiles') {
        final list = (call.arguments as List?)?.cast<String>() ?? const [];
        emitOpenFiles(list);
      } else if (call.method == 'windowDragEnded') {
        _grabbingCursor = false;
        _windowDragEnded.add(null);
      }
      return null;
    });
    // 启动早期原生侧缓存的待打开文件（Windows WM_COPYDATA / macOS Apple Event）
    if (Platform.isWindows || Platform.isMacOS) {
      _channel
          .invokeMethod<List<Object?>>('consumePendingFiles')
          .then((v) {
            if (v != null) emitOpenFiles(v.cast<String>());
          })
          .catchError((_) => null);
    }
  }

  /// 幂等施加主看图窗口的无边框全透明样式（Windows DWM 透明合成）。
  static Future<void> applyTransparentViewerStyle() async {
    if (!_supportsNativeWindowOps) return;
    try {
      await _channel.invokeMethod<void>('applyTransparentViewerStyle');
    } catch (_) {}
  }

  /// 开启或关闭 Windows 原生手状光标锁定（按下不放与拖动全过程保持手状）。
  static Future<void> setGrabbingCursor(bool enabled) async {
    if (!_supportsNativeWindowOps) return;
    if (_grabbingCursor == enabled) return;
    _grabbingCursor = enabled;
    try {
      await _channel.invokeMethod<void>('setGrabbingCursor', enabled);
    } catch (_) {}
  }

  /// 触发 Windows 原生桌面拖窗；成功接管捕获返回 true，否则返回 false。
  static Future<bool> beginWindowDrag() async {
    if (!_supportsNativeWindowOps) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('beginWindowDrag');
      if (ok == true) {
        _grabbingCursor = true;
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 将系统光标移动到当前看图窗口客户区内的指定逻辑坐标（方案 C 光标吸附）。
  ///
  /// 仅当窗口位于前台、未拖动且自上次点击后用户未主动把鼠标移出 [maxUserDrift]
  /// 逻辑像素时才移动，返回 true 表示已实际移动。
  static Future<bool> moveCursorToWindowLocal(
    ui.Offset localPos, {
    double maxUserDrift = 18.0,
  }) async {
    if (!_supportsNativeWindowOps) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('moveCursorToWindowLocal', {
        'x': localPos.dx,
        'y': localPos.dy,
        'maxDrift': maxUserDrift,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// 同步常驻工作区舞台的可交互区域（Windows 原生动态点击穿透）。
  static Future<void> setStageInputRegion({
    required bool enabled,
    bool captureAll = false,
    ui.Rect? rect,
  }) async {
    if (!supportsNativeStageWindow) return;
    final sameRect =
        (rect == null && _lastStageRect == null) ||
        (rect != null &&
            _lastStageRect != null &&
            (rect.left - _lastStageRect!.left).abs() < 0.5 &&
            (rect.top - _lastStageRect!.top).abs() < 0.5 &&
            (rect.width - _lastStageRect!.width).abs() < 0.5 &&
            (rect.height - _lastStageRect!.height).abs() < 0.5);
    if (_lastStageEnabled == enabled &&
        _lastStageCaptureAll == captureAll &&
        sameRect) {
      return;
    }
    _lastStageEnabled = enabled;
    _lastStageCaptureAll = captureAll;
    _lastStageRect = rect;
    try {
      await _channel.invokeMethod<void>('setStageInputRegion', <String, Object>{
        'enabled': enabled,
        'captureAll': captureAll,
        if (rect != null) 'x': rect.left,
        if (rect != null) 'y': rect.top,
        if (rect != null) 'width': rect.width,
        if (rect != null) 'height': rect.height,
      });
    } catch (_) {}
  }

  @visibleForTesting
  static void resetNativeWindowOpsForTest() {
    _grabbingCursor = false;
    _lastStageEnabled = null;
    _lastStageCaptureAll = null;
    _lastStageRect = null;
    forceNativeWindowOpsForTest = false;
    forceNativeStageForTest = false;
    disableNativeStageForTest = false;
  }

  /// 查询 C++ Runner 是否已完成原生单实例接管与初始建窗定位。
  static Future<NativeBootstrapInfo> getBootstrapInfo() async {
    if (!Platform.isWindows) return const NativeBootstrapInfo();
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'getBootstrapInfo',
      );
      if (map == null) return const NativeBootstrapInfo();
      return NativeBootstrapInfo(
        nativeSingleInstance: map['nativeSingleInstance'] == true,
        initialBoundsApplied: map['initialBoundsApplied'] == true,
        initialStageWindow: map['initialStageWindow'] == true,
      );
    } catch (_) {
      return const NativeBootstrapInfo();
    }
  }

  // —— 输入法 ——
  static bool _imeEnabled = false;
  static int _imeRequests = 0;

  /// 打开/关闭窗口的输入法。关闭后中文输入法不会再吞掉单键快捷键。
  static Future<void> setImeEnabled(bool enabled) async {
    if (_imeEnabled == enabled) return;
    _imeEnabled = enabled;
    try {
      await _channel.invokeMethod<void>('setImeEnabled', enabled);
    } catch (_) {
      // 其他平台没有实现，忽略
    }
  }

  /// 文本框获得焦点时调用（可嵌套）
  static void acquireIme() {
    _imeRequests++;
    if (_imeRequests == 1) setImeEnabled(true);
  }

  /// 文本框销毁时调用
  static void releaseIme() {
    if (_imeRequests > 0) _imeRequests--;
    if (_imeRequests == 0) setImeEnabled(false);
  }

  /// 删除到回收站（失败时返回 false，调用方可退回硬删除）
  static Future<bool> moveToTrash(String path) async {
    try {
      if (Platform.isWindows) {
        if (WinNative.isAvailable) {
          return await WinNative.moveToTrash(path);
        }
        final script =
            '''
Add-Type -AssemblyName Microsoft.VisualBasic
[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile('${path.replaceAll("'", "''")}','OnlyErrorDialogs','SendToRecycleBin')
''';
        final r = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          script,
        ]);
        return r.exitCode == 0;
      } else if (Platform.isMacOS) {
        final r = await Process.run('osascript', [
          '-e',
          'tell application "Finder" to delete POSIX file "${path.replaceAll('"', '\\"')}"',
        ]);
        return r.exitCode == 0;
      } else {
        final r = await Process.run('gio', ['trash', path]);
        if (r.exitCode == 0) return true;
        final r2 = await Process.run('trash-put', [path]);
        return r2.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
  }

  /// 在文件管理器中定位文件
  static Future<void> revealInFileManager(String path) async {
    try {
      if (Platform.isWindows) {
        if (WinNative.isAvailable && await WinNative.revealInExplorer(path)) {
          return;
        }
        await Process.run('explorer.exe', ['/select,', path]);
      } else if (Platform.isMacOS) {
        await Process.run('open', ['-R', path]);
      } else {
        final ok = await Process.run('dbus-send', [
          '--session',
          '--dest=org.freedesktop.FileManager1',
          '--type=method_call',
          '/org/freedesktop/FileManager1',
          'org.freedesktop.FileManager1.ShowItems',
          'array:string:file://$path',
          'string:',
        ]);
        if (ok.exitCode != 0) {
          await Process.run('xdg-open', [p.dirname(path)]);
        }
      }
    } catch (_) {}
  }

  /// 用系统默认程序打开
  static Future<void> openWithSystem(String path) async {
    try {
      if (Platform.isWindows) {
        if (WinNative.isAvailable && await WinNative.openWithSystem(path)) {
          return;
        }
        await Process.run('cmd', ['/c', 'start', '', path]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [path]);
      } else {
        await Process.run('xdg-open', [path]);
      }
    } catch (_) {}
  }

  /// 起一个独立的批量转换窗口（本程序 --batch 模式）。
  /// 文件多时按命令行长度分批启动，后启动的进程会通过单实例端口
  /// 把路径交给第一个窗口。
  static Future<bool> launchBatch(List<String> paths) async {
    try {
      final exe = Platform.resolvedExecutable;
      const limit = 24000; // Windows 命令行上限约 32K，留余量
      var chunk = <String>[];
      var len = 0;
      var first = true;
      Future<void> flush() async {
        if (chunk.isEmpty) return;
        await Process.start(exe, [
          '--batch',
          ...chunk,
        ], mode: ProcessStartMode.detached);
        // 等第一个进程占好单实例端口，后面的才能转交路径
        if (first) await Future.delayed(const Duration(milliseconds: 800));
        first = false;
        chunk = <String>[];
        len = 0;
      }

      for (final path in paths) {
        if (len + path.length + 3 > limit) await flush();
        chunk.add(path);
        len += path.length + 3;
      }
      await flush();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 复制文本到剪贴板
  static Future<void> copyText(String text) =>
      Clipboard.setData(ClipboardData(text: text));

  /// 动图或 GIF 文件复制时优先以文件引用（Windows CF_HDROP）写入剪贴板，
  /// 避免被降级成首帧静态位图，确保粘贴到微信/QQ 等聊天窗口仍为动态图。
  static bool shouldCopyAsFileDrop(String path, {bool animated = false}) =>
      animated || p.extension(path).toLowerCase() == '.gif';

  /// 把图片放进系统剪贴板。
  /// 动图/GIF 在 Windows 上直写 CF_HDROP 文件引用以保留完整动画；
  /// 静图优先原生 WIC 读原图直写 CF_DIBV5/CF_DIB，不支持时回退已解码帧像素。
  static Future<bool> copyImageToClipboard(
    String path, {
    ui.Image? decoded,
    bool animated = false,
  }) async {
    try {
      final preferFileDrop = shouldCopyAsFileDrop(path, animated: animated);
      if (Platform.isWindows) {
        if (WinNative.isAvailable) {
          if (preferFileDrop && await WinNative.copyFileDropToClipboard(path)) {
            return true;
          }
          if (!preferFileDrop &&
              await WinNative.copyFileImageToClipboard(path)) {
            return true;
          }
          if (decoded != null) {
            final data = await decoded.toByteData(
              format: ui.ImageByteFormat.rawStraightRgba,
            );
            if (data != null) {
              final bytes = data.buffer.asUint8List(
                data.offsetInBytes,
                data.lengthInBytes,
              );
              final ok = await WinNative.copyRgbaToClipboard(
                bytes,
                decoded.width,
                decoded.height,
              );
              if (ok) return true;
            }
          }
          return false;
        }
        final escaped = path.replaceAll("'", "''");
        final script = preferFileDrop
            ? "Add-Type -AssemblyName System.Windows.Forms; "
                  "\$c=New-Object System.Collections.Specialized.StringCollection; "
                  "[void]\$c.Add('$escaped'); "
                  "[System.Windows.Forms.Clipboard]::SetFileDropList(\$c)"
            : "Add-Type -AssemblyName System.Windows.Forms,System.Drawing; "
                  "\$img=[System.Drawing.Image]::FromFile('$escaped'); "
                  "[System.Windows.Forms.Clipboard]::SetImage(\$img); \$img.Dispose()";
        final r = await Process.run('powershell', [
          '-NoProfile',
          '-STA',
          '-Command',
          script,
        ]);
        return r.exitCode == 0;
      } else if (Platform.isMacOS) {
        final escaped = path.replaceAll('"', '\\"');
        final expr = preferFileDrop
            ? 'set the clipboard to (POSIX file "$escaped")'
            : 'set the clipboard to (read (POSIX file "$escaped") as JPEG picture)';
        final r = await Process.run('osascript', ['-e', expr]);
        return r.exitCode == 0;
      } else {
        final mime = _mimeOf(path);
        final r = await Process.run('sh', [
          '-c',
          'xclip -selection clipboard -t $mime -i "$path"',
        ]);
        return r.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
  }

  /// 从剪贴板读取文件路径（Windows 优先读取 CF_HDROP，再回退文本 / uri-list）
  static Future<String?> clipboardImagePath() async {
    if (Platform.isWindows && WinNative.isAvailable) {
      final dropped = await WinNative.getClipboardFilePath();
      if (dropped != null &&
          dropped.isNotEmpty &&
          await File(dropped).exists()) {
        return dropped;
      }
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    var text = data?.text?.trim();
    if (text == null || text.isEmpty) return null;
    text = text.split('\n').first.trim();
    if (text.startsWith('file://')) {
      text = Uri.parse(text).toFilePath();
    }
    text = text.replaceAll('"', '');
    if (await File(text).exists()) return text;
    return null;
  }

  static String _mimeOf(String path) {
    switch (p.extension(path).toLowerCase()) {
      case '.png':
        return 'image/png';
      case '.gif':
        return 'image/gif';
      case '.webp':
        return 'image/webp';
      case '.bmp':
        return 'image/bmp';
      default:
        return 'image/jpeg';
    }
  }
}

/// ---------------------------------------------------------------------------
/// 单实例支持：本地端口做互斥锁 + 传递待打开文件
/// ---------------------------------------------------------------------------
class SingleInstance {
  SingleInstance._();

  static const int kViewerPort = 47823;
  static ServerSocket? _server;

  /// 尝试成为主实例。成功返回 true；已有实例则把参数发过去并返回 false。
  static Future<bool> acquire(
    List<String> args, {
    required void Function(List<String>) onSecondInstance,
    int port = kViewerPort,
  }) async {
    try {
      _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      try {
        final s = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(seconds: 2),
        );
        s.write(jsonEncode({'args': args}));
        await s.flush();
        await s.close();
      } catch (_) {
        // 端口被别的程序占用，就当自己是主实例
        return true;
      }
      return false;
    }
    _server!.listen((client) {
      final buf = <int>[];
      client.listen(
        buf.addAll,
        onDone: () {
          try {
            final msg = jsonDecode(utf8.decode(buf)) as Map<String, dynamic>;
            onSecondInstance(
              (msg['args'] as List?)?.cast<String>() ?? const [],
            );
          } catch (_) {}
          client.destroy();
        },
      );
    });
    return true;
  }

  static Future<void> release() async {
    await _server?.close();
    _server = null;
  }
}
