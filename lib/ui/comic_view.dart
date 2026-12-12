import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../core/platform_ops.dart';
import '../core/smooth_scroll.dart';
import '../core/smooth_zoom.dart';
import '../models/enums.dart';
import '../services/image_service.dart';
import '../state/viewer_state.dart';
import 'context_menu.dart';

class ComicView extends StatelessWidget {
  const ComicView({super.key, required this.state});
  final ViewerState state;

  @override
  Widget build(BuildContext context) => _StripCanvas(state: state, comic: true);
}

class LongStripView extends StatelessWidget {
  const LongStripView({super.key, required this.state});
  final ViewerState state;

  @override
  Widget build(BuildContext context) =>
      _StripCanvas(state: state, comic: false);
}

class _PageLayout {
  const _PageLayout(this.path, this.top, this.height);
  final String path;
  final double top;
  final double height;
}

enum _StripDragMode { none, panStrip, moveWindow }

/// A virtual image: immutable page geometry + one unbounded scene transform.
/// Only visible/preloaded pages have widgets and decoded images.
class _StripCanvas extends StatefulWidget {
  const _StripCanvas({required this.state, required this.comic});
  final ViewerState state;
  final bool comic;

  @override
  State<_StripCanvas> createState() => _StripCanvasState();
}

class _StripCanvasState extends State<_StripCanvas> {
  ViewerState get s => widget.state;
  List<String> _paths = [];
  List<_PageLayout> _pages = [];
  double _baseWidth = 0;
  int _generation = 0;
  int _jumpTick = -1;
  int _fitTick = -1;
  int _reported = -1;
  bool _pressingHand = false;
  bool _nativeWindowDragging = false;
  bool _primaryDown = false;
  bool _primaryMoved = false;
  bool _primaryDownMenuWasOpen = false;
  bool _stageWindowDragging = false;
  _StripDragMode _dragMode = _StripDragMode.none;
  Offset _downLocal = Offset.zero;
  Offset _primaryDownPos = Offset.zero;
  Offset _stageDragStartGlobal = Offset.zero;
  Rect? _stageDragStartBounds;
  Size _lastSyncedStripSize = Size.zero;
  StreamSubscription<void>? _dragEndSub;
  Timer? _syncTimer;
  late final Ticker _ticker;
  Offset _remaining = Offset.zero;
  Duration _lastTick = Duration.zero;
  final SmoothZoomEngine _zoomEngine = SmoothZoomEngine();
  late final Ticker _zoomTicker;
  Duration _lastZoomTick = Duration.zero;
  Timer? _stripZoomSettleTimer;
  bool _stripZoomAnimating = false;

  @override
  void initState() {
    super.initState();
    _ticker = Ticker(_tick);
    _zoomTicker = Ticker(_tickZoom);
    s.stripWheelPan = _wheelPan;
    s.onStripSmoothZoom = _smoothZoom;
    s.onStripWindowOriginShifted = _zoomEngine.shiftFocal;
    s.onCancelStripSmoothZoom = _stopSmoothZoom;
    _jumpTick = s.comicJumpTick;
    _fitTick = s.stripFitTick;
    _dragEndSub = PlatformOps.windowDragEndedEvents.listen((_) {
      if (!mounted) return;
      _nativeWindowDragging = false;
      _dragMode = _StripDragMode.none;
      if (_pressingHand) setState(() => _pressingHand = false);
    });
  }

  void _stopMotion() {
    _ticker.stop();
    _remaining = Offset.zero;
    _lastTick = Duration.zero;
  }

  void _stopSmoothZoom() {
    _zoomTicker.stop();
    _lastZoomTick = Duration.zero;
    _zoomEngine.reset();
    _stripZoomSettleTimer?.cancel();
    _stripZoomSettleTimer = null;
    _stripZoomAnimating = false;
  }

  void _smoothZoom(double factor, Offset focal) {
    _stopMotion();
    _stripZoomSettleTimer?.cancel();
    final target = _zoomEngine.addFactor(
      currentScale: s.stripZoom,
      factor: factor,
      focal: focal,
      minScale: 0.05,
      maxScale: 32.0,
      durationMs: s.settings.zoomAnimMs,
    );
    if (!_zoomEngine.active) return;
    _stripZoomAnimating = true;
    if (_pages.isNotEmpty && _baseWidth > 0) {
      final totalW = _baseWidth * target;
      final totalH = (_pages.last.top + _pages.last.height) * target;
      s.prepareStripSmoothZoomWindow(Size(totalW, totalH));
    }
    if (!_zoomTicker.isActive) {
      _lastZoomTick = Duration.zero;
      _zoomTicker.start();
    }
  }

  void _tickZoom(Duration elapsed) {
    final dtMs = _lastZoomTick == Duration.zero
        ? 1000 / 60
        : (elapsed - _lastZoomTick).inMicroseconds / 1000.0;
    _lastZoomTick = elapsed;
    final res = _zoomEngine.step(s.stripZoom, dtMs);
    s.setStripZoom(res.scale, focal: _zoomEngine.focal, cancelWheelPan: false);
    if (res.done) {
      _zoomTicker.stop();
      _lastZoomTick = Duration.zero;
      _stripZoomSettleTimer?.cancel();
      if (s.isStageMode) {
        _stripZoomAnimating = false;
        if (_pages.isNotEmpty && _baseWidth > 0) {
          final totalW = _baseWidth * s.stripZoom;
          final totalH = (_pages.last.top + _pages.last.height) * s.stripZoom;
          final finalSize = Size(totalW, totalH);
          _lastSyncedStripSize = finalSize;
          s.settleStripSmoothZoomWindow(finalSize);
        }
        return;
      }
      _stripZoomSettleTimer = Timer(const Duration(milliseconds: 500), () {
        if (!mounted) return;
        _stripZoomAnimating = false;
        if (_pages.isNotEmpty && _baseWidth > 0) {
          final totalW = _baseWidth * s.stripZoom;
          final totalH = (_pages.last.top + _pages.last.height) * s.stripZoom;
          final finalSize = Size(totalW, totalH);
          _lastSyncedStripSize = finalSize;
          s.settleStripSmoothZoomWindow(finalSize);
        }
      });
    }
  }

  void _wheelPan(Offset delta) {
    if (delta == Offset.zero) {
      _stopMotion();
    } else if (!s.settings.smoothWheelScroll ||
        s.settings.smoothWheelScrollMs <= 0) {
      _stopMotion();
      s.panStripBy(delta);
    } else {
      _remaining += delta;
      if (!_ticker.isActive) _ticker.start();
    }
  }

  void _tick(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? 1000 / 60
        : (elapsed - _lastTick).inMicroseconds / 1000;
    _lastTick = elapsed;
    final tau = math.max(20.0, s.settings.smoothWheelScrollMs / 3);
    final step = _remaining * (1 - math.exp(-dt / tau));
    _remaining -= step;
    if (_remaining.distance < 0.1) {
      final rest = _remaining;
      _stopMotion();
      s.panStripBy(step + rest);
    } else {
      s.panStripBy(step);
    }
  }

  @override
  void dispose() {
    _generation++;
    _syncTimer?.cancel();
    _stripZoomSettleTimer?.cancel();
    _dragEndSub?.cancel();
    if (_stageWindowDragging) {
      _stageWindowDragging = false;
      s.endStageDrag();
    }
    s.setStagePointerCaptured(false);
    if (_pressingHand) {
      unawaited(PlatformOps.setGrabbingCursor(false));
    }
    if (s.stripWheelPan == _wheelPan) s.stripWheelPan = null;
    if (s.onStripSmoothZoom == _smoothZoom) s.onStripSmoothZoom = null;
    if (s.onStripWindowOriginShifted == _zoomEngine.shiftFocal) {
      s.onStripWindowOriginShifted = null;
    }
    if (s.onCancelStripSmoothZoom == _stopSmoothZoom) {
      s.onCancelStripSmoothZoom = null;
    }
    _ticker.dispose();
    _zoomTicker.dispose();
    super.dispose();
  }

  // Resolve dimensions before publishing the layout. Decoding upgrades must
  // never move page origins or change the scene point under the pointer.
  Future<void> _prepare(List<String> paths, double width) async {
    final generation = ++_generation;
    // Even a fully cached directory must not setState during build.
    await Future<void>.delayed(Duration.zero);
    if (!mounted || generation != _generation) return;
    if (paths.isEmpty) {
      setState(() => _pages = const []);
      return;
    }

    final gap = widget.comic ? s.settings.comicGap : 0.0;
    final aspects = List<double?>.filled(paths.length, null);
    final missing = <int>[];
    for (var i = 0; i < paths.length; i++) {
      final cached = s.images.cached(paths[i]);
      if (cached != null && !cached.disposed) {
        final a = cached.displayWidth / math.max(1, cached.displayHeight);
        aspects[i] = (a.isFinite && a > 0) ? a : 0.7;
      } else {
        missing.add(i);
      }
    }

    // 所有页面已在缓存（含组件测试场景）：一次性发布完整布局。
    if (missing.isEmpty) {
      setState(
        () => _pages = _buildPages(
          paths,
          aspects,
          _baseWidth,
          gap,
          fallbackAspect: 0.7,
        ),
      );
      return;
    }

    Future<void> resolveRange(int start, int end) async {
      final batchIdx = <int>[];
      final batchPaths = <String>[];
      for (var i = start; i < end; i++) {
        if (aspects[i] == null) {
          batchIdx.add(i);
          batchPaths.add(paths[i]);
        }
      }
      if (batchPaths.isEmpty) return;
      final probed = await s.images.probeSizes(batchPaths);
      if (!mounted || generation != _generation) return;

      for (final idx in batchIdx) {
        final path = paths[idx];
        final sz = probed[path];
        if (sz != null && sz.width > 0 && sz.height > 0) {
          aspects[idx] = sz.aspect;
        } else {
          try {
            final decoded = await s.images.load(
              path,
              targetWidth: _baseWidth.round().clamp(1, 1024),
            );
            if (!mounted || generation != _generation) return;
            final a = decoded.displayWidth / math.max(1, decoded.displayHeight);
            aspects[idx] = (a.isFinite && a > 0) ? a : 0.7;
          } catch (_) {
            aspects[idx] = 0.7;
          }
        }
      }
    }

    if (paths.length <= 32) {
      await resolveRange(0, paths.length);
      if (!mounted || generation != _generation) return;
      setState(
        () => _pages = _buildPages(
          paths,
          aspects,
          _baseWidth,
          gap,
          fallbackAspect: 0.7,
        ),
      );
      return;
    }

    // 百页以上漫画模式：先并发探测当前页附近首批页面并立即发布渲染，
    // 剩余页面在后台按批补全并补偿视口顶部锚点，避免视口抖动。
    final anchor = widget.comic ? s.folder.index.clamp(0, paths.length - 1) : 0;
    final firstStart = anchor < 25 ? 0 : math.max(0, anchor - 5);
    final firstEnd = math.min(paths.length, firstStart + 30);

    await resolveRange(firstStart, firstEnd);
    if (!mounted || generation != _generation) return;

    final placeholder = _medianAspect(aspects);
    setState(
      () => _pages = _buildPages(
        paths,
        aspects,
        _baseWidth,
        gap,
        fallbackAspect: placeholder,
      ),
    );

    final pendingRanges = <(int, int)>[];
    const batchSize = 64;
    for (var sIdx = firstEnd; sIdx < paths.length; sIdx += batchSize) {
      pendingRanges.add((sIdx, math.min(paths.length, sIdx + batchSize)));
    }
    for (var eIdx = firstStart; eIdx > 0; eIdx -= batchSize) {
      pendingRanges.add((math.max(0, eIdx - batchSize), eIdx));
    }

    for (final (bStart, bEnd) in pendingRanges) {
      await resolveRange(bStart, bEnd);
      if (!mounted || generation != _generation) return;

      final prevPages = _pages;
      final newPages = _buildPages(
        paths,
        aspects,
        _baseWidth,
        gap,
        fallbackAspect: placeholder,
      );
      if (prevPages.length == newPages.length && prevPages.isNotEmpty) {
        final viewAnchor = _pageAt(
          math.max(0, s.stripTransform.toScene(Offset.zero).dy),
        ).clamp(0, prevPages.length - 1);
        final deltaTop = newPages[viewAnchor].top - prevPages[viewAnchor].top;
        if (deltaTop.abs() > 1e-6) {
          final off = s.stripTransform.offset;
          s.stripTransform.offset = Offset(
            off.dx,
            off.dy - deltaTop * s.stripTransform.scale,
          );
        }
      }
      setState(() => _pages = newPages);
    }
  }

  List<_PageLayout> _buildPages(
    List<String> paths,
    List<double?> aspects,
    double width,
    double gap, {
    required double fallbackAspect,
  }) {
    final pages = <_PageLayout>[];
    var top = 0.0;
    for (var i = 0; i < paths.length; i++) {
      var aspect = aspects[i] ?? fallbackAspect;
      if (!aspect.isFinite || aspect <= 0) aspect = 0.7;
      final height = width / aspect;
      pages.add(_PageLayout(paths[i], top, height));
      top += height + gap;
    }
    return pages;
  }

  double _medianAspect(List<double?> aspects) {
    final valid = <double>[
      for (final a in aspects)
        if (a != null && a.isFinite && a > 0) a,
    ];
    if (valid.isEmpty) return 0.7;
    valid.sort();
    return valid[valid.length ~/ 2];
  }

  void _jumpTo(int index) {
    if (index < 0 || index >= _pages.length) return;
    _stopMotion();
    _stopSmoothZoom();
    _syncTimer?.cancel();
    s.stripTransform.offset = Offset(0, -_pages[index].top * s.stripZoom);
    _reported = index;
  }

  // Binary search works even far into a large comic, without sliver estimates.
  int _pageAt(double y) {
    var low = 0;
    var high = _pages.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_pages[mid].top + _pages[mid].height < y) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  void _reportCurrent(Size size) {
    if (!widget.comic || _pages.isEmpty) return;
    final transform = s.stripTransform;
    final top = transform.toScene(Offset.zero).dy;
    final bottom = transform.toScene(Offset(0, size.height)).dy;
    final index = _pageAt(math.max(0, top));
    if (index >= _pages.length || _pages[index].top > bottom) return;
    if (_reported == index) return;
    _reported = index;
    _syncTimer?.cancel();
    _syncTimer = Timer(const Duration(milliseconds: 180), () {
      if (!mounted || index >= s.folder.count) return;
      s.folder.goTo(index);
      s.syncStripCurrent();
    });
  }

  int get _panMask => switch (s.settings.mouseFor(s.mode).panButton) {
    DragButton.left => kPrimaryMouseButton,
    DragButton.middle => kMiddleMouseButton,
    DragButton.right => kSecondaryMouseButton,
  };

  void _setPressingHand(bool value) {
    if (_pressingHand != value) {
      setState(() => _pressingHand = value);
    }
    unawaited(PlatformOps.setGrabbingCursor(value));
  }

  bool _canPanStripInside(Size viewportSize) {
    if (_pages.isEmpty) return false;
    final totalH = (_pages.last.top + _pages.last.height) * s.stripZoom;
    final totalW = _baseWidth * s.stripZoom;
    const eps = 1.5;
    return totalW > viewportSize.width + eps ||
        totalH > viewportSize.height + eps;
  }

  void _syncStripBoundsIfNeeded() {
    if (_stripZoomAnimating || _pages.isEmpty || _baseWidth <= 0) return;
    final totalW = _baseWidth * s.stripZoom;
    final totalH = (_pages.last.top + _pages.last.height) * s.stripZoom;
    final target = Size(totalW, totalH);
    if ((target.width - _lastSyncedStripSize.width).abs() < 1 &&
        (target.height - _lastSyncedStripSize.height).abs() < 1) {
      return;
    }
    _lastSyncedStripSize = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) s.syncStripContentSize(target);
    });
  }

  Future<void> _startDesktopWindowDrag() async {
    if (PlatformOps.supportsNativeWindowDrag) {
      final started = await PlatformOps.beginWindowDrag();
      if (!started && mounted) {
        _nativeWindowDragging = false;
        _dragMode = _StripDragMode.none;
        _setPressingHand(false);
      }
      return;
    }
    try {
      await windowManager.startDragging();
    } catch (_) {}
    if (mounted) {
      _nativeWindowDragging = false;
      _dragMode = _StripDragMode.none;
      _setPressingHand(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final paths = widget.comic
            ? s.folder.entries.map((e) => e.path).toList()
            : [if (s.folder.currentPath != null) s.folder.currentPath!];
        if (_baseWidth == 0 || !listEquals(paths, _paths)) {
          _paths = paths;
          _baseWidth = size.width;
          _pages = [];
          _reported = -1;
          _syncTimer?.cancel();
          _stopMotion();
          _stopSmoothZoom();
          s.stripTransform.reset();
          unawaited(_prepare(paths, _baseWidth));
        }
        return ListenableBuilder(
          listenable: s.transformTick,
          builder: (context, _) {
            if (_fitTick != s.stripFitTick) {
              _fitTick = s.stripFitTick;
              final ratio = size.width / _baseWidth;
              _baseWidth = size.width;
              if (_pages.isEmpty) {
                unawaited(_prepare(_paths, _baseWidth));
              } else {
                _pages = [
                  for (final page in _pages)
                    _PageLayout(
                      page.path,
                      page.top * ratio,
                      page.height * ratio,
                    ),
                ];
              }
            }
            if (_pages.isNotEmpty && _jumpTick != s.comicJumpTick) {
              _jumpTick = s.comicJumpTick;
              _jumpTo(s.folder.index);
            }
            _reportCurrent(size);
            _syncStripBoundsIfNeeded();
            final transform = s.stripTransform;
            final margin = size.height * (1 + s.settings.comicPreload);
            final first = _pageAt(transform.toScene(Offset(0, -margin)).dy);
            final bottom = transform
                .toScene(Offset(0, size.height + margin))
                .dy;
            final children = <Widget>[];
            for (var i = first; i < _pages.length; i++) {
              final page = _pages[i];
              if (page.top > bottom) break;
              final width = _baseWidth * transform.scale;
              // Position visible pages directly in screen coordinates. This is
              // the same affine transform for every page, without a huge widget.
              children.add(
                Positioned(
                  key: ValueKey(page.path),
                  left: transform.offset.dx,
                  top: transform.offset.dy + page.top * transform.scale,
                  width: width,
                  height: page.height * transform.scale,
                  child: _PageImage(
                    state: s,
                    path: page.path,
                    width: width,
                    animated: !widget.comic,
                  ),
                ),
              );
            }
            final handCursor = Platform.isWindows
                ? SystemMouseCursors.click
                : SystemMouseCursors.grabbing;
            final cursor = _pressingHand ? handCursor : MouseCursor.defer;
            return MouseRegion(
              cursor: cursor,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) {
                  _stopMotion();
                  _stopSmoothZoom();
                  final panBtn = s.settings.mouseFor(s.mode).panButton;
                  final isPrimary = (e.buttons & kPrimaryMouseButton) != 0;
                  final isPanBtn = (e.buttons & _panMask) != 0;
                  final altPressed = HardwareKeyboard.instance.isAltPressed;
                  if (isPrimary && !altPressed) {
                    _primaryDown = true;
                    _primaryMoved = false;
                    _primaryDownMenuWasOpen = ContextMenuRegion.menuOpen;
                    _primaryDownPos = e.localPosition;
                  } else {
                    _primaryDown = false;
                  }
                  if (!isPrimary && !isPanBtn) return;
                  final canPan = _canPanStripInside(size);
                  final canMoveWindow = !s.isFullscreen && !s.isMaximized;
                  final wantMoveWindow =
                      isPrimary &&
                      canMoveWindow &&
                      (altPressed || !canPan || panBtn != DragButton.left);
                  _downLocal = e.localPosition;
                  _stageDragStartGlobal = e.position;
                  _stageDragStartBounds = s.windowBounds;
                  _nativeWindowDragging = false;
                  _stageWindowDragging = false;
                  if (s.isStageMode) {
                    s.setStagePointerCaptured(true);
                  }
                  if (wantMoveWindow) {
                    _dragMode = _StripDragMode.moveWindow;
                    _setPressingHand(true);
                  } else if (isPanBtn) {
                    _dragMode = _StripDragMode.panStrip;
                    _setPressingHand(true);
                  } else if (isPrimary) {
                    _dragMode = _StripDragMode.none;
                    _setPressingHand(true);
                  }
                },
                onPointerMove: (e) {
                  if (_primaryDown &&
                      (e.localPosition - _primaryDownPos).distance >= 4.0) {
                    _primaryMoved = true;
                  }
                  if (_dragMode == _StripDragMode.moveWindow) {
                    if (_nativeWindowDragging) return;
                    if (!_stageWindowDragging &&
                        (e.localPosition - _downLocal).distance < 2.0) {
                      return;
                    }
                    _primaryMoved = true;
                    if (s.isStageMode) {
                      if (!_stageWindowDragging) {
                        _stageWindowDragging = true;
                        _stageDragStartBounds = s.windowBounds;
                        s.beginStageDrag();
                      }
                      final startBounds = _stageDragStartBounds;
                      if (startBounds != null) {
                        s.dragStageTo(
                          startBounds,
                          e.position - _stageDragStartGlobal,
                          cursorInHost: e.position,
                        );
                      }
                      return;
                    }
                    if (s.zoomSessionActive &&
                        _pages.isNotEmpty &&
                        _baseWidth > 0) {
                      final totalW = _baseWidth * s.stripZoom;
                      final totalH =
                          (_pages.last.top + _pages.last.height) * s.stripZoom;
                      s.settleStripSmoothZoomWindow(Size(totalW, totalH));
                    }
                    _nativeWindowDragging = true;
                    unawaited(_startDesktopWindowDrag());
                    return;
                  }
                  if (_dragMode == _StripDragMode.panStrip) {
                    s.panStripBy(e.localDelta);
                  }
                },
                onPointerUp: (e) {
                  final wasStageDrag = _stageWindowDragging;
                  final isPrimaryClick =
                      _primaryDown &&
                      !_primaryMoved &&
                      !_nativeWindowDragging &&
                      !wasStageDrag &&
                      !_primaryDownMenuWasOpen &&
                      (e.localPosition - _primaryDownPos).distance < 4.0;
                  _primaryDown = false;
                  _primaryMoved = false;
                  _primaryDownMenuWasOpen = false;
                  _dragMode = _StripDragMode.none;
                  _nativeWindowDragging = false;
                  _stageWindowDragging = false;
                  _stageDragStartBounds = null;
                  if (wasStageDrag) s.endStageDrag();
                  s.setStagePointerCaptured(false);
                  if (_pressingHand) _setPressingHand(false);
                  if (isPrimaryClick &&
                      s.settings.mouseFor(s.mode).leftClick !=
                          ClickAction.none) {
                    s.handleLeftClick(e.localPosition, size);
                  }
                },
                onPointerCancel: (_) {
                  _primaryDown = false;
                  _primaryMoved = false;
                  _primaryDownMenuWasOpen = false;
                  if (_stageWindowDragging) {
                    _stageWindowDragging = false;
                    _stageDragStartBounds = null;
                    s.endStageDrag();
                  }
                  s.setStagePointerCaptured(false);
                  if (_nativeWindowDragging) return;
                  _dragMode = _StripDragMode.none;
                  if (_pressingHand) _setPressingHand(false);
                },
                onPointerPanZoomStart: (_) {
                  _stopMotion();
                  _stopSmoothZoom();
                  _gestureScale = 1;
                },
                onPointerPanZoomUpdate: _panZoom,
                child: WheelInterceptor(
                  onWheel: (e) => s.handleStripWheel(e, focal: e.localPosition),
                  child: ClipRect(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (_pages.isEmpty && paths.isNotEmpty)
                          const Center(child: CircularProgressIndicator()),
                        ...children,
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  double _gestureScale = 1;
  void _panZoom(PointerPanZoomUpdateEvent e) {
    s.setStripZoom(
      s.stripZoom * e.scale / _gestureScale,
      focal: e.localPosition + e.pan - e.panDelta,
    );
    _gestureScale = e.scale;
    s.panStripBy(e.panDelta);
  }
}

class _PageImage extends StatefulWidget {
  const _PageImage({
    required this.state,
    required this.path,
    required this.width,
    required this.animated,
  });
  final ViewerState state;
  final String path;
  final double width;
  final bool animated;

  @override
  State<_PageImage> createState() => _PageImageState();
}

class _PageImageState extends State<_PageImage> {
  DecodedImage? _image;
  Timer? _upgrade;
  Object? _error;
  int _request = 0;
  ViewerState get s => widget.state;

  @override
  void initState() {
    super.initState();
    s.images.keepAlive.add(widget.path);
    _image = s.images.cached(widget.path);
    unawaited(_load());
  }

  int get _targetWidth => (widget.width * s.devicePixelRatio)
      .clamp(1, s.settings.maxDecodeDimension)
      .round();

  Future<void> _load() async {
    final request = ++_request;
    try {
      final image = await s.images.load(widget.path, targetWidth: _targetWidth);
      if (mounted && request == _request) {
        setState(() {
          _image = image;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted && request == _request) setState(() => _error = e);
    }
  }

  @override
  void didUpdateWidget(covariant _PageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (s.settings.progressiveQuality &&
        _targetWidth > (_image?.decodedWidth ?? 0) * 1.25) {
      _upgrade?.cancel();
      _upgrade = Timer(const Duration(milliseconds: 350), _load);
    }
  }

  @override
  void dispose() {
    _upgrade?.cancel();
    s.images.keepAlive.remove(widget.path);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null || image.disposed) {
      return Center(
        child: _error == null
            ? const CircularProgressIndicator()
            : const Icon(Icons.broken_image_outlined),
      );
    }
    final frame = widget.animated ? s.frameIndex : 0;
    return RawImage(
      image: image.frameAt(frame).image,
      fit: BoxFit.fill,
      filterQuality: _quality(),
    );
  }

  FilterQuality _quality() => switch (s.settings.interpolation) {
    Interpolation.none => FilterQuality.none,
    Interpolation.low => FilterQuality.low,
    Interpolation.medium || Interpolation.auto => FilterQuality.medium,
    Interpolation.high => FilterQuality.high,
  };
}
