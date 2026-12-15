import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../core/platform_ops.dart';
import '../core/smooth_zoom.dart';
import '../core/utils.dart';
import '../models/enums.dart';
import '../services/image_service.dart';
import '../state/viewer_state.dart';
import 'context_menu.dart';

/// 图片绘制：一次 drawImageRect，变换全靠 canvas，缩放平移不触发重新光栅化
class ImagePainter extends CustomPainter {
  ImagePainter({
    required this.image,
    required this.second,
    required this.scale,
    required this.offset,
    required this.quarter,
    required this.flipH,
    required this.flipV,
    required this.quality,
    required this.frameIndex,
    required this.gap,
    required this.rtl,
    this.opacity = 1.0,
  });

  final DecodedImage image;
  final DecodedImage? second;
  final double scale;
  final Offset offset;
  final int quarter;
  final bool flipH;
  final bool flipV;
  final FilterQuality quality;
  final int frameIndex;
  final double gap;
  final bool rtl;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (image.disposed) return;
    final w1 = image.naturalWidth.toDouble();
    final h1 = image.naturalHeight.toDouble();
    final s = second;
    final hasSecond = s != null && !s.disposed;
    final w2 = hasSecond ? s.naturalWidth.toDouble() : 0.0;
    final h2 = hasSecond ? s.naturalHeight.toDouble() : 0.0;

    // 双页：先把两张缩到同一高度，避免一大一小时高度不齐
    final layout = hasSecond ? doublePageLayout(w1, h1, w2, h2, gap) : null;
    final cw = layout?.width ?? w1;
    final ch = layout?.height ?? h1;
    final rotated = quarter.isOdd ? Size(ch, cw) : Size(cw, ch);

    final paint = Paint()
      ..filterQuality = quality
      ..isAntiAlias = quality != FilterQuality.none;
    if (opacity < 1.0) {
      paint.color = Color.fromARGB(
        (opacity.clamp(0.0, 1.0) * 255).round(),
        255,
        255,
        255,
      );
    }

    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(scale);
    canvas.translate(rotated.width / 2, rotated.height / 2);
    if (quarter != 0) canvas.rotate(quarter * math.pi / 2);
    if (flipH || flipV) canvas.scale(flipH ? -1 : 1, flipV ? -1 : 1);
    canvas.translate(-cw / 2, -ch / 2);

    void draw(DecodedImage img, double x, double w, double h) {
      final frame = img.frameAt(frameIndex).image;
      final src = Rect.fromLTWH(
        0,
        0,
        frame.width.toDouble(),
        frame.height.toDouble(),
      );
      final dst = Rect.fromLTWH(x, (ch - h) / 2, w, h);
      canvas.drawImageRect(frame, src, dst, paint);
    }

    if (!hasSecond) {
      draw(image, 0, w1, h1);
    } else if (rtl) {
      draw(s, 0, layout!.w2, layout.height);
      draw(image, layout.w2 + gap, layout.w1, layout.height);
    } else {
      draw(image, 0, layout!.w1, layout.height);
      draw(s, layout.w1 + gap, layout.w2, layout.height);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(ImagePainter old) =>
      old.image != image ||
      old.second != second ||
      old.scale != scale ||
      old.offset != offset ||
      old.quarter != quarter ||
      old.flipH != flipH ||
      old.flipV != flipV ||
      old.quality != quality ||
      old.frameIndex != frameIndex ||
      old.gap != gap ||
      old.rtl != rtl ||
      old.opacity != opacity;
}

class _CanvasSnapshot {
  const _CanvasSnapshot({
    required this.image,
    required this.second,
    required this.scale,
    required this.offset,
    required this.quarter,
    required this.flipH,
    required this.flipV,
    required this.quality,
    required this.frameIndex,
    required this.gap,
    required this.rtl,
  });

  factory _CanvasSnapshot.fromState(ViewerState s, FilterQuality quality) =>
      _CanvasSnapshot(
        image: s.image!,
        second: s.mode == ViewMode.doublePage ? s.secondImage : null,
        scale: s.tr.scale,
        offset: s.tr.offset,
        quarter: s.totalQuarter,
        flipH: s.totalFlipH,
        flipV: s.totalFlipV,
        quality: quality,
        frameIndex: s.frameIndex,
        gap: s.settings.pageGap,
        rtl: s.settings.readingDirection == ReadingDirection.rtl,
      );

  final DecodedImage image;
  final DecodedImage? second;
  final double scale;
  final Offset offset;
  final int quarter;
  final bool flipH;
  final bool flipV;
  final FilterQuality quality;
  final int frameIndex;
  final double gap;
  final bool rtl;
}

enum _DragMode { none, panImage, moveWindow, stageFreeDrag }

/// 模式 1~6 / 9 的画布：滚轮 / 拖动 / 惯性 / 触控板 / 双击
class ImageCanvas extends StatefulWidget {
  const ImageCanvas({super.key, required this.state});
  final ViewerState state;

  @override
  State<ImageCanvas> createState() => _ImageCanvasState();
}

class _ImageCanvasState extends State<ImageCanvas>
    with TickerProviderStateMixin {
  ViewerState get s => widget.state;

  Ticker? _inertia;
  Offset _velocity = Offset.zero;
  Duration _lastTick = Duration.zero;

  // 滚轮平移的平滑动画：剩余位移按指数逼近 0，多次滚动自然累加
  Ticker? _wheelPan;
  Offset _wheelRemain = Offset.zero;
  Duration _lastWheelTick = Duration.zero;

  // 滚轮 / 键盘缩放的平滑动画：对数空间指数逼近目标倍率
  final SmoothZoomEngine _smoothZoom = SmoothZoomEngine();
  Ticker? _zoomTicker;
  Duration _lastZoomTick = Duration.zero;

  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: s.settings.transitionMs),
  );
  int _lastTransitionKey = -1;
  _CanvasSnapshot? _previous;
  _CanvasSnapshot? _lastRendered;

  bool _pressingHand = false;
  bool _nativeWindowDragging = false;
  bool _stageWindowDragging = false;
  bool _stageMovedWindow = false;
  bool _primaryDown = false;
  bool _primaryMoved = false;
  bool _primaryDownMenuWasOpen = false;
  _DragMode _dragMode = _DragMode.none;
  int _stageTransferEpoch = 0;
  Offset _primaryDownGlobal = Offset.zero;
  Offset _stageDragStartGlobal = Offset.zero;
  Offset _lastGlobalPointer = Offset.zero;
  Rect? _stageDragStartBounds;
  Offset _lastPointer = Offset.zero;
  StreamSubscription<void>? _dragEndSub;

  @override
  void initState() {
    super.initState();
    _enter.value = 1;
    _bindSmoothZoom(s);
    _dragEndSub = PlatformOps.windowDragEndedEvents.listen((_) {
      if (!mounted) return;
      _nativeWindowDragging = false;
      _dragMode = _DragMode.none;
      if (_pressingHand) setState(() => _pressingHand = false);
    });
  }

  @override
  void didUpdateWidget(covariant ImageCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      _unbindSmoothZoom(oldWidget.state);
      _stopSmoothZoom();
      _bindSmoothZoom(widget.state);
    }
  }

  void _bindSmoothZoom(ViewerState target) {
    target.onSmoothZoom = _smoothZoomBy;
    target.onWindowOriginShifted = _smoothZoom.shiftFocal;
    target.onCancelSmoothZoom = _stopSmoothZoom;
  }

  void _unbindSmoothZoom(ViewerState target) {
    if (target.onSmoothZoom == _smoothZoomBy) target.onSmoothZoom = null;
    if (target.onWindowOriginShifted == _smoothZoom.shiftFocal) {
      target.onWindowOriginShifted = null;
    }
    if (target.onCancelSmoothZoom == _stopSmoothZoom) {
      target.onCancelSmoothZoom = null;
    }
  }

  @override
  void dispose() {
    _unbindSmoothZoom(s);
    _dragEndSub?.cancel();
    if (_stageWindowDragging) {
      _stageWindowDragging = false;
      s.endStageDrag();
    }
    s.setStagePointerCaptured(false);
    if (_pressingHand) {
      unawaited(PlatformOps.setGrabbingCursor(false));
    }
    _inertia?.dispose();
    _wheelPan?.dispose();
    _zoomTicker?.dispose();
    _enter.dispose();
    super.dispose();
  }

  void _syncTransition() {
    if (s.transitionKey == _lastTransitionKey) return;
    final first = _lastTransitionKey < 0;
    _lastTransitionKey = s.transitionKey;
    final t = s.settings.transition;
    if (t == TransitionType.none || s.settings.transitionMs <= 0 || first) {
      _previous = null;
      _enter.value = 1;
      return;
    }
    _previous = _lastRendered;
    _enter.duration = Duration(milliseconds: s.settings.transitionMs);
    _enter.forward(from: 0).whenComplete(() => _previous = null);
  }

  // —— 惯性 ——
  void _startInertia(Offset velocity) {
    _stopInertia();
    if (!s.settings.panInertia || velocity.distance < 60) return;
    _velocity = velocity;
    _lastTick = Duration.zero;
    _inertia = createTicker((elapsed) {
      final dt = _lastTick == Duration.zero
          ? 1 / 60
          : (elapsed - _lastTick).inMicroseconds / 1e6;
      _lastTick = elapsed;
      final decay = math.pow(0.0025, dt).toDouble(); // 每秒衰减到 0.25%
      _velocity *= decay;
      s.panBy(_velocity * dt);
      if (_velocity.distance < 40) _stopInertia();
    })..start();
  }

  void _stopInertia() {
    _inertia?.dispose();
    _inertia = null;
    _velocity = Offset.zero;
  }

  // —— 滚轮平移（平滑可关） ——
  void _wheelPanBy(Offset delta) {
    _stopSmoothZoom(settle: true);
    if (!s.settings.smoothWheelScroll || s.settings.smoothWheelScrollMs <= 0) {
      _stopWheelPan();
      s.panBy(delta);
      return;
    }
    _wheelRemain += delta;
    if (_wheelPan == null) {
      _lastWheelTick = Duration.zero;
      _wheelPan = createTicker(_tickWheelPan)..start();
    }
  }

  void _tickWheelPan(Duration elapsed) {
    final dt = _lastWheelTick == Duration.zero
        ? 1 / 60
        : (elapsed - _lastWheelTick).inMicroseconds / 1e6;
    _lastWheelTick = elapsed;
    // 时长越短逼近越快：一个动画时长内走完约 95%
    final ms = math.max(30, s.settings.smoothWheelScrollMs);
    final k = math.pow(0.05, dt * 1000 / ms).toDouble();
    final step = _wheelRemain * (1 - k);
    _wheelRemain -= step;
    s.markInteracting();
    s.panBy(step);
    if (_wheelRemain.distance < 0.5) {
      final rest = _wheelRemain;
      _stopWheelPan();
      if (rest != Offset.zero) s.panBy(rest);
    }
  }

  void _stopWheelPan() {
    _wheelPan?.dispose();
    _wheelPan = null;
    _wheelRemain = Offset.zero;
  }

  // —— 滚轮 / 键盘平滑缩放 ——
  void _smoothZoomBy(double factor, Offset focal) {
    _stopInertia();
    _stopWheelPan();
    final limits = s.zoomScaleLimits;
    final target = _smoothZoom.addFactor(
      currentScale: s.tr.scale,
      factor: factor,
      focal: focal,
      minScale: limits.min,
      maxScale: limits.max,
      durationMs: s.settings.zoomAnimMs,
    );
    if (!_smoothZoom.active) {
      s.showToast('${s.displayZoomPercent}%');
      return;
    }
    s.prepareSmoothZoomWindow(_smoothZoom.focal, target);
    if (_zoomTicker == null) {
      _lastZoomTick = Duration.zero;
      _zoomTicker = createTicker(_tickZoom)..start();
    }
    s.showToast('${s.displayZoomPercent}%');
  }

  void _tickZoom(Duration elapsed) {
    final dtMs = _lastZoomTick == Duration.zero
        ? 1000 / 60
        : (elapsed - _lastZoomTick).inMicroseconds / 1000.0;
    _lastZoomTick = elapsed;
    final res = _smoothZoom.step(s.tr.scale, dtMs);
    s.stepSmoothZoom(_smoothZoom.focal, res.scale);
    s.showToast('${s.displayZoomPercent}%');
    if (res.done) {
      _zoomTicker?.dispose();
      _zoomTicker = null;
      _lastZoomTick = Duration.zero;
      s.scheduleSmoothZoomSettle();
    }
  }

  void _stopSmoothZoom({bool settle = false}) {
    _zoomTicker?.dispose();
    _zoomTicker = null;
    _lastZoomTick = Duration.zero;
    _smoothZoom.reset();
    if (settle) s.settleSmoothZoomNow();
  }

  // —— 滚轮 ——
  void _onSignal(PointerSignalEvent e) {
    if (e is! PointerScrollEvent) return;
    final keys = HardwareKeyboard.instance;
    final b = s.settings.mouseFor(s.mode);
    var action = b.wheel;
    if (keys.isControlPressed) {
      action = b.ctrlWheel;
    } else if (keys.isShiftPressed) {
      action = b.shiftWheel;
    } else if (keys.isAltPressed) {
      action = b.altWheel;
    }
    var dy = e.scrollDelta.dy;
    if (dy == 0) dy = e.scrollDelta.dx;
    if (b.invertWheel) dy = -dy;
    if (dy == 0) return;
    _handleWheel(action, dy, e.localPosition);
  }

  void _handleWheel(WheelAction action, double dy, Offset local) {
    switch (action) {
      case WheelAction.none:
        return;
      case WheelAction.switchImage:
        s.navigate(dy > 0 ? 1 : -1);
      case WheelAction.switchSingle:
        s.navigateSingle(dy > 0 ? 1 : -1);
      case WheelAction.zoom:
        _stopInertia();
        _stopWheelPan();
        final factor = wheelZoomFactor(dy, s.settings.zoomStep);
        if (factor == 1.0) return;
        if (s.settings.smoothZoom && s.settings.zoomAnimMs > 0) {
          _smoothZoomBy(factor, local);
        } else {
          _stopSmoothZoom();
          s.zoomAt(local, factor);
          s.showToast('${s.displayZoomPercent}%');
        }
      case WheelAction.scrollVertical:
        _stopInertia();
        _wheelPanBy(Offset(0, -dy.sign * s.settings.scrollStep));
      case WheelAction.scrollHorizontal:
        _stopInertia();
        _wheelPanBy(Offset(-dy.sign * s.settings.scrollStep, 0));
    }
  }

  int _buttonMask(DragButton b) => switch (b) {
    DragButton.left => kPrimaryMouseButton,
    DragButton.middle => kMiddleMouseButton,
    DragButton.right => kSecondaryMouseButton,
  };

  VelocityTracker? _tracker;

  void _setPressingHand(bool value) {
    if (_pressingHand != value) {
      setState(() => _pressingHand = value);
    }
    unawaited(PlatformOps.setGrabbingCursor(value));
  }

  void _onDown(PointerDownEvent e) {
    _stopInertia();
    _stopWheelPan();
    _stopSmoothZoom(settle: false);
    final panBtn = s.settings.mouseFor(s.mode).panButton;
    final panMask = _buttonMask(panBtn);
    final isPrimary = (e.buttons & kPrimaryMouseButton) != 0;
    final isPanBtn = (e.buttons & panMask) != 0;
    final altPressed = HardwareKeyboard.instance.isAltPressed;
    if (isPrimary && !altPressed) {
      _primaryDown = true;
      _primaryMoved = false;
      _primaryDownMenuWasOpen = ContextMenuRegion.menuOpen;
      _primaryDownGlobal = e.position;
    } else {
      _primaryDown = false;
    }
    if (!isPrimary && !isPanBtn) return;

    final canMoveWindow = !s.isFullscreen && !s.isMaximized;
    final useStageFreeDrag =
        s.isStageMode && canMoveWindow && isPrimary && isPanBtn && !altPressed;
    final wantMoveWindow =
        !useStageFreeDrag &&
        isPrimary &&
        canMoveWindow &&
        (altPressed || !s.canPanImageInside || panBtn != DragButton.left);

    _lastPointer = e.localPosition;
    _stageDragStartGlobal = e.position;
    _lastGlobalPointer = e.position;
    _stageDragStartBounds = s.windowBounds;
    _stageTransferEpoch = s.stageDisplayTransferEpoch;
    _nativeWindowDragging = false;
    _stageWindowDragging = false;
    _stageMovedWindow = false;
    if (s.isStageMode) {
      s.setStagePointerCaptured(true);
    }

    if (useStageFreeDrag) {
      _dragMode = _DragMode.stageFreeDrag;
      _setPressingHand(true);
      _tracker = VelocityTracker.withKind(e.kind)
        ..addPosition(e.timeStamp, e.position);
    } else if (wantMoveWindow) {
      _dragMode = _DragMode.moveWindow;
      _setPressingHand(true);
    } else if (isPanBtn && s.canPanImageInside) {
      _dragMode = _DragMode.panImage;
      _setPressingHand(true);
      _tracker = VelocityTracker.withKind(e.kind)
        ..addPosition(e.timeStamp, e.position);
    } else if (isPrimary) {
      _dragMode = _DragMode.none;
      _setPressingHand(true);
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (_primaryDown && (e.position - _primaryDownGlobal).distance >= 4.0) {
      _primaryMoved = true;
    }
    if (_dragMode == _DragMode.stageFreeDrag) {
      if (!_stageWindowDragging &&
          (e.position - _stageDragStartGlobal).distance < 2.0) {
        return;
      }
      _primaryMoved = true;
      if (!_stageWindowDragging) {
        _stageWindowDragging = true;
        _lastGlobalPointer = _stageDragStartGlobal;
        _stageTransferEpoch = s.stageDisplayTransferEpoch;
        s.beginStageDrag();
      }
      if (_stageTransferEpoch != s.stageDisplayTransferEpoch) {
        _stageTransferEpoch = s.stageDisplayTransferEpoch;
        _lastGlobalPointer = e.position;
        return;
      }
      final delta = e.position - _lastGlobalPointer;
      _lastGlobalPointer = e.position;
      _tracker?.addPosition(e.timeStamp, e.position);
      final step = s.dragImageInStage(delta, cursorInHost: e.position);
      if (step.windowMoved) _stageMovedWindow = true;
      return;
    }
    if (_dragMode == _DragMode.moveWindow) {
      if (_nativeWindowDragging) return;
      if (!_stageWindowDragging &&
          (e.position - _stageDragStartGlobal).distance < 2.0) {
        return;
      }
      _primaryMoved = true;
      if (s.isStageMode) {
        if (!_stageWindowDragging) {
          _stageWindowDragging = true;
          _stageDragStartBounds = s.windowBounds;
          _stageTransferEpoch = s.stageDisplayTransferEpoch;
          s.beginStageDrag();
        }
        if (_stageTransferEpoch != s.stageDisplayTransferEpoch) {
          _stageTransferEpoch = s.stageDisplayTransferEpoch;
          _stageDragStartGlobal = e.position;
          _stageDragStartBounds = s.windowBounds;
          return;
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
      if (s.zoomSessionActive) s.settleSmoothZoomNow();
      _nativeWindowDragging = true;
      unawaited(_startDesktopWindowDrag());
      return;
    }
    if (_dragMode != _DragMode.panImage) return;
    final delta = e.localPosition - _lastPointer;
    _lastPointer = e.localPosition;
    _tracker?.addPosition(e.timeStamp, e.position);
    s.markInteracting();
    s.panBy(delta);
  }

  Future<void> _startDesktopWindowDrag() async {
    if (PlatformOps.supportsNativeWindowDrag) {
      final started = await PlatformOps.beginWindowDrag();
      if (!started && mounted) {
        _nativeWindowDragging = false;
        _dragMode = _DragMode.none;
        _setPressingHand(false);
      }
      return;
    }
    try {
      await windowManager.startDragging();
    } catch (_) {}
    if (mounted) {
      _nativeWindowDragging = false;
      _dragMode = _DragMode.none;
      _setPressingHand(false);
    }
  }

  void _onUp(PointerUpEvent e) {
    final mode = _dragMode;
    final wasNativeDrag = _nativeWindowDragging;
    final wasStageDrag = _stageWindowDragging;
    final movedWindow = _stageMovedWindow;
    final isPrimaryClick =
        _primaryDown &&
        !_primaryMoved &&
        !wasNativeDrag &&
        !wasStageDrag &&
        !_primaryDownMenuWasOpen &&
        (e.position - _primaryDownGlobal).distance < 4.0;
    _primaryDown = false;
    _primaryMoved = false;
    _primaryDownMenuWasOpen = false;
    _dragMode = _DragMode.none;
    _nativeWindowDragging = false;
    _stageWindowDragging = false;
    _stageMovedWindow = false;
    _stageDragStartBounds = null;
    if (wasStageDrag) s.endStageDrag();
    s.setStagePointerCaptured(false);
    if (_pressingHand) _setPressingHand(false);
    if (mode == _DragMode.panImage ||
        (mode == _DragMode.stageFreeDrag && !movedWindow && wasStageDrag)) {
      final v = _tracker?.getVelocity().pixelsPerSecond ?? Offset.zero;
      _tracker = null;
      if (!isPrimaryClick) _startInertia(v);
    } else {
      _tracker = null;
    }
    if (isPrimaryClick &&
        s.settings.mouseFor(s.mode).leftClick != ClickAction.none) {
      final box = context.findRenderObject() as RenderBox?;
      final canvasSize = box?.size ?? s.viewport;
      s.handleLeftClick(e.localPosition, canvasSize);
      return;
    }
    if (s.zoomSessionActive) {
      s.scheduleSmoothZoomSettle();
    }
  }

  void _onCancel(PointerCancelEvent e) {
    _tracker = null;
    _primaryDown = false;
    _primaryMoved = false;
    _primaryDownMenuWasOpen = false;
    _stageMovedWindow = false;
    if (_stageWindowDragging) {
      _stageWindowDragging = false;
      _stageDragStartBounds = null;
      s.endStageDrag();
    }
    s.setStagePointerCaptured(false);
    if (_nativeWindowDragging) {
      return;
    }
    _dragMode = _DragMode.none;
    if (_pressingHand) _setPressingHand(false);
  }

  @override
  Widget build(BuildContext context) {
    _syncTransition();
    final img = s.image;
    if (img == null) return const SizedBox.expand();
    if (img.disposed) {
      // 缓存把当前图回收了（以前表现为“有时候不显示图片”），重新解码
      WidgetsBinding.instance.addPostFrameCallback((_) => s.ensureImageAlive());
      return const SizedBox.expand();
    }

    final quality = _quality();
    _lastRendered = _CanvasSnapshot.fromState(s, quality);
    final handCursor = Platform.isWindows
        ? SystemMouseCursors.click
        : SystemMouseCursors.grabbing;
    final cursor = _pressingHand ? handCursor : MouseCursor.defer;

    return MouseRegion(
      cursor: cursor,
      child: Listener(
        onPointerSignal: _onSignal,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerHover: (e) => s.notePointerHover(e.localPosition),
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        onPointerPanZoomStart: (_) {
          _stopInertia();
          _stopWheelPan();
          _stopSmoothZoom(settle: true);
        },
        onPointerPanZoomUpdate: (e) {
          // 触控板：双指平移 + 捏合缩放
          if (e.scale != 1.0) {
            s.zoomAt(e.localPosition, 1 + (e.scale - 1) * 0.35);
          }
          if (e.panDelta != Offset.zero) {
            s.panBy(e.panDelta);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown: (d) => _doubleTap(d.localPosition),
          child: AnimatedBuilder(
            animation: _enter,
            builder: (context, _) {
              final t = Curves.easeOutCubic.transform(_enter.value);
              final previous = _previous;
              if (previous == null ||
                  previous.image.disposed ||
                  s.settings.transition == TransitionType.none) {
                return _liveCanvas(quality);
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  _transitionOut(_snapshotCanvas(previous, opacity: 1 - t), t),
                  _transitionIn(_liveCanvas(quality, opacity: t), t),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _liveCanvas(FilterQuality quality, {double opacity = 1.0}) {
    return RepaintBoundary(
      child: ValueListenableBuilder<int>(
        valueListenable: s.transformTick,
        builder: (context, _, _) => CustomPaint(
          painter: ImagePainter(
            image: s.image!,
            second: s.mode == ViewMode.doublePage ? s.secondImage : null,
            scale: s.tr.scale,
            offset: s.tr.offset,
            quarter: s.totalQuarter,
            flipH: s.totalFlipH,
            flipV: s.totalFlipV,
            quality: quality,
            frameIndex: s.frameIndex,
            gap: s.settings.pageGap,
            rtl: s.settings.readingDirection == ReadingDirection.rtl,
            opacity: opacity,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }

  Widget _snapshotCanvas(_CanvasSnapshot snap, {double opacity = 1.0}) {
    return RepaintBoundary(
      child: CustomPaint(
        painter: ImagePainter(
          image: snap.image,
          second: snap.second,
          scale: snap.scale,
          offset: snap.offset,
          quarter: snap.quarter,
          flipH: snap.flipH,
          flipV: snap.flipV,
          quality: snap.quality,
          frameIndex: snap.frameIndex,
          gap: snap.gap,
          rtl: snap.rtl,
          opacity: opacity,
        ),
        size: Size.infinite,
      ),
    );
  }

  Widget _transitionIn(Widget child, double t) {
    switch (s.settings.transition) {
      case TransitionType.none:
      case TransitionType.fade:
        return child;
      case TransitionType.slide:
        return Transform.translate(
          offset: Offset((1 - t) * 36, 0),
          child: child,
        );
      case TransitionType.slideVertical:
        return Transform.translate(
          offset: Offset(0, (1 - t) * 36),
          child: child,
        );
      case TransitionType.scale:
        return Transform.scale(scale: 0.985 + 0.015 * t, child: child);
    }
  }

  Widget _transitionOut(Widget child, double t) {
    switch (s.settings.transition) {
      case TransitionType.none:
        return const SizedBox.shrink();
      case TransitionType.fade:
        return child;
      case TransitionType.slide:
        return Transform.translate(offset: Offset(-20 * t, 0), child: child);
      case TransitionType.slideVertical:
        return Transform.translate(offset: Offset(0, -20 * t), child: child);
      case TransitionType.scale:
        return Transform.scale(scale: 1.0 + 0.01 * t, child: child);
    }
  }

  FilterQuality _quality() {
    switch (s.settings.interpolation) {
      case Interpolation.none:
        return FilterQuality.none;
      case Interpolation.low:
        return FilterQuality.low;
      case Interpolation.medium:
        return FilterQuality.medium;
      case Interpolation.high:
        return FilterQuality.high;
      case Interpolation.auto:
        // 缩小与 1:1 附近保持带 mipmap 的 medium，消除交互中降级 low 的闪烁；
        // 放大超过物理 1:1 时用 low（避免 medium 的模糊 + 开销）。
        return s.tr.scale > s.originalPixelScale * 1.05
            ? FilterQuality.low
            : FilterQuality.medium;
    }
  }

  void _doubleTap(Offset pos) {
    if (s.settings.mouseFor(s.mode).leftClick != ClickAction.none) return;
    switch (s.settings.doubleClickAction) {
      case DoubleClickAction.toggleFullscreen:
        s.toggleFullscreen();
      case DoubleClickAction.toggleZoom:
        _stopSmoothZoom();
        final fit = s.fitScale(s.mode);
        if ((s.tr.scale - fit).abs() < 0.01) {
          s.setZoom(s.originalPixelScale, focal: pos);
        } else {
          s.applyFitForMode();
        }
      case DoubleClickAction.maximize:
        s.toggleMaximize();
      case DoubleClickAction.nextImage:
        s.navigate(1);
      case DoubleClickAction.none:
        break;
    }
  }
}

/// 空白状态：纯黑启动背景 + 居中图标，支持左键按住变手状光标在桌面拖动窗口。
class EmptyState extends StatefulWidget {
  const EmptyState({super.key, required this.state, required this.onOpen});
  final ViewerState state;
  final VoidCallback onOpen;

  @override
  State<EmptyState> createState() => _EmptyStateState();
}

class _EmptyStateState extends State<EmptyState> {
  ViewerState get s => widget.state;

  bool _pressingHand = false;
  bool _pendingDrag = false;
  bool _nativeWindowDragging = false;
  Offset _downLocal = Offset.zero;
  StreamSubscription<void>? _dragEndSub;

  @override
  void initState() {
    super.initState();
    _dragEndSub = PlatformOps.windowDragEndedEvents.listen((_) {
      if (!mounted) return;
      _nativeWindowDragging = false;
      _pendingDrag = false;
      if (_pressingHand) setState(() => _pressingHand = false);
    });
  }

  @override
  void dispose() {
    _dragEndSub?.cancel();
    if (_pressingHand) {
      unawaited(PlatformOps.setGrabbingCursor(false));
    }
    super.dispose();
  }

  void _setPressingHand(bool value) {
    if (_pressingHand != value) {
      setState(() => _pressingHand = value);
    }
    unawaited(PlatformOps.setGrabbingCursor(value));
  }

  void _onDown(PointerDownEvent e) {
    if ((e.buttons & kPrimaryMouseButton) == 0) return;
    _downLocal = e.localPosition;
    _nativeWindowDragging = false;
    _pendingDrag = !s.isFullscreen && !s.isMaximized;
    _setPressingHand(true);
  }

  void _onMove(PointerMoveEvent e) {
    if (!_pendingDrag || _nativeWindowDragging) return;
    if ((e.localPosition - _downLocal).distance < 2.0) return;
    _nativeWindowDragging = true;
    unawaited(_startDesktopWindowDrag());
  }

  Future<void> _startDesktopWindowDrag() async {
    if (PlatformOps.supportsNativeWindowDrag) {
      final started = await PlatformOps.beginWindowDrag();
      if (!started && mounted) {
        _nativeWindowDragging = false;
        _pendingDrag = false;
        _setPressingHand(false);
      }
      return;
    }
    try {
      await windowManager.startDragging();
    } catch (_) {}
    if (mounted) {
      _nativeWindowDragging = false;
      _pendingDrag = false;
      _setPressingHand(false);
    }
  }

  void _onUp(PointerUpEvent e) {
    _pendingDrag = false;
    _nativeWindowDragging = false;
    if (_pressingHand) _setPressingHand(false);
  }

  void _onCancel(PointerCancelEvent e) {
    if (_nativeWindowDragging) return;
    _pendingDrag = false;
    if (_pressingHand) _setPressingHand(false);
  }

  @override
  Widget build(BuildContext context) {
    final handCursor = Platform.isWindows
        ? SystemMouseCursors.click
        : SystemMouseCursors.grabbing;
    final cursor = _pressingHand ? handCursor : MouseCursor.defer;

    return MouseRegion(
      cursor: cursor,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        child: ColoredBox(
          color: Colors.black,
          child: Center(
            child: Icon(
              Icons.image_outlined,
              size: 60,
              color: Colors.white.withValues(alpha: 0.35),
            ),
          ),
        ),
      ),
    );
  }
}

/// 供外部使用的图片帧（缩略图等）
class RawFrame extends StatelessWidget {
  const RawFrame({super.key, required this.image, this.fit = BoxFit.cover});
  final ui.Image image;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) =>
      RawImage(image: image, fit: fit, filterQuality: FilterQuality.low);
}
