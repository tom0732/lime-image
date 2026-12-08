import 'dart:math' as math;
import 'dart:ui';

import '../models/enums.dart';

/// 主看图窗口在无画布贴合模式下的最小逻辑尺寸。
const Size kMinViewerWindowSize = Size(420, 320);

/// 内嵌设置面板或网格总览打开时用于保证可读性的最小窗口逻辑尺寸。
const Size kMinOverlayWindowSize = Size(820, 680);

/// 窗口贴合计算结果（目标窗口矩形、图片视口尺寸、缩放倍率与偏移）。
class WindowFitPlan {
  const WindowFitPlan({
    required this.windowBounds,
    required this.viewportSize,
    required this.scale,
    required this.offset,
  });

  final Rect windowBounds;
  final Size viewportSize;
  final double scale;
  final Offset offset;
}

/// 单击翻页在窗口内的目标热区侧。
enum ClickPageSide { left, right, any }

/// 纯 Dart 无画布窗口贴合几何计算器。
///
/// 统一约束：
/// - 窗口尺寸下限为 [kMinViewerWindowSize]（420×320），上限为当前显示器工作区；
/// - 图片小于最小视口时，所有模式统一等比放大直到宽高同时满足下限
///   （极端长宽比图受限于工作区，避免溢出屏幕）；
/// - 滚轮/按键缩放时窗口紧贴图片伸缩，且保持缩放焦点像素在屏幕上不动。
class WindowFit {
  WindowFit._();

  /// 计算全模式统一的最小尺寸保底倍率。
  ///
  /// 缩放至该倍率后，图片宽高将同时 ≥ 最小视口；若极端长宽比图放大后会超出
  /// 工作区，则以完整容纳在工作区内的倍率为上限，避免撑爆屏幕。
  static double computeMinFitScale({
    required Size contentSize,
    required Rect workArea,
    double chromeHeight = 0,
    Size minWindowSize = kMinViewerWindowSize,
  }) {
    if (contentSize.isEmpty || workArea.isEmpty) return 1.0;
    final bounds = _viewportBounds(
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );
    final minCoverScale = math.max(
      bounds.minVp.width / contentSize.width,
      bounds.minVp.height / contentSize.height,
    );
    final maxContainScale = math.min(
      bounds.maxVp.width / contentSize.width,
      bounds.maxVp.height / contentSize.height,
    );
    final s = math.min(minCoverScale, maxContainScale);
    return (s.isFinite && s > 0) ? s : 1.0;
  }

  /// 计算切换图片 / 切换查看模式 / 旋转后的窗口贴合方案。
  static WindowFitPlan computeForMode({
    required ViewMode mode,
    required Size contentSize,
    required Rect currentBounds,
    required Rect workArea,
    required double devicePixelRatio,
    required double minZoom,
    required double maxZoom,
    required bool upscaleSmallImages,
    required ReadingDirection readingDirection,
    double chromeHeight = 0,
    double? lockedScale,
    Offset? lockedAnchor,
    bool centerSmallImages = true,
    Size minWindowSize = kMinViewerWindowSize,
  }) {
    final dpr = math.max(1.0, devicePixelRatio);
    final originalScale = 1.0 / dpr;
    final bounds = _viewportBounds(
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );

    if (contentSize.isEmpty) {
      final fallback = currentBounds.isEmpty
          ? Rect.fromCenter(
              center: workArea.center,
              width: bounds.effMinW,
              height: bounds.effMinH,
            )
          : currentBounds;
      final clamped = clampBoundsToWorkArea(fallback, workArea);
      return WindowFitPlan(
        windowBounds: clamped,
        viewportSize: Size(
          clamped.width,
          math.max(1.0, clamped.height - chromeHeight),
        ),
        scale: originalScale,
        offset: Offset.zero,
      );
    }

    final minFitScale = computeMinFitScale(
      contentSize: contentSize,
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );
    final effMinZoom = math.max(minZoom, minFitScale);
    final effMaxZoom = math.max(maxZoom, effMinZoom);
    double clampScale(double v) => v.clamp(effMinZoom, effMaxZoom);

    final sw = bounds.maxVp.width / contentSize.width;
    final sh = bounds.maxVp.height / contentSize.height;
    final contain = math.min(sw, sh);

    double scale;
    switch (mode) {
      case ViewMode.originalSize:
        scale = clampScale(originalScale);
      case ViewMode.autoFit:
      case ViewMode.doublePage:
        final base = upscaleSmallImages
            ? contain
            : math.min(contain, originalScale);
        scale = clampScale(base);
      case ViewMode.fitWidth:
      case ViewMode.comic:
      case ViewMode.longStrip:
        final base = upscaleSmallImages ? sw : math.min(sw, originalScale);
        scale = clampScale(base);
      case ViewMode.fitHeight:
        final base = upscaleSmallImages ? sh : math.min(sh, originalScale);
        scale = clampScale(base);
      case ViewMode.focusLock:
      case ViewMode.centerLock:
        if (lockedScale != null && lockedScale.isFinite && lockedScale > 0) {
          scale = clampScale(lockedScale);
        } else {
          final base = upscaleSmallImages
              ? contain
              : math.min(contain, originalScale);
          scale = clampScale(base);
        }
    }

    final scaledW = contentSize.width * scale;
    final scaledH = contentSize.height * scale;
    final winW = _ceilPx(scaledW).clamp(bounds.effMinW, workArea.width);
    final rawH = _ceilPx(scaledH);
    final vpH = rawH.clamp(bounds.minVp.height, bounds.maxVp.height);
    final winH = (vpH + chromeHeight).clamp(bounds.effMinH, workArea.height);
    final finalVp = Size(winW, math.max(1.0, winH - chromeHeight));

    final center = currentBounds.isEmpty
        ? workArea.center
        : currentBounds.center;
    final targetBounds = clampBoundsToWorkArea(
      Rect.fromCenter(center: center, width: winW, height: winH),
      workArea,
    );

    Offset offset;
    if (mode == ViewMode.focusLock && lockedAnchor != null) {
      final anchorPx = Offset(
        lockedAnchor.dx * contentSize.width,
        lockedAnchor.dy * contentSize.height,
      );
      offset = finalVp.center(Offset.zero) - anchorPx * scale;
    } else if (mode == ViewMode.centerLock) {
      final centerPx = Offset(contentSize.width / 2, contentSize.height / 2);
      offset = finalVp.center(Offset.zero) - centerPx * scale;
    } else if (mode.isScrollMode) {
      offset = Offset.zero;
    } else {
      offset = Offset(
        (finalVp.width - scaledW) / 2,
        (finalVp.height - scaledH) / 2,
      );
      if (mode == ViewMode.fitWidth && scaledH > finalVp.height) {
        offset = Offset(offset.dx, 0);
      }
      if (mode == ViewMode.fitHeight && scaledW > finalVp.width) {
        final dx = readingDirection == ReadingDirection.rtl
            ? finalVp.width - scaledW
            : 0.0;
        offset = Offset(dx, offset.dy);
      }
    }

    if (!mode.isScrollMode) {
      offset = clampOffsetForViewport(
        offset,
        Size(scaledW, scaledH),
        finalVp,
        centerSmallImages: centerSmallImages,
      );
    }

    return WindowFitPlan(
      windowBounds: targetBounds,
      viewportSize: finalVp,
      scale: scale,
      offset: offset,
    );
  }

  /// 计算缩放操作时的实时贴合窗口方案，尽量保持缩放焦点像素停留在屏幕原位。
  static WindowFitPlan computeForZoom({
    required Size contentSize,
    required Rect currentBounds,
    required Rect workArea,
    required double oldScale,
    required Offset oldOffset,
    required Offset focal,
    required double targetScale,
    required double minZoom,
    required double maxZoom,
    double topReserved = 0,
    double bottomReserved = 0,
    bool centerSmallImages = true,
    Size minWindowSize = kMinViewerWindowSize,
  }) {
    final chromeHeight = topReserved + bottomReserved;
    final bounds = _viewportBounds(
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );
    final minFitScale = computeMinFitScale(
      contentSize: contentSize,
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );
    final effMinZoom = math.max(minZoom, minFitScale);
    final effMaxZoom = math.max(maxZoom, effMinZoom);
    final newScale = targetScale.clamp(effMinZoom, effMaxZoom);

    final safeOldScale = oldScale > 0 ? oldScale : 1.0;
    final contentPoint = (focal - oldOffset) / safeOldScale;
    final screenFocal = currentBounds.topLeft + Offset(0, topReserved) + focal;

    final imgW = contentSize.width * newScale;
    final imgH = contentSize.height * newScale;
    final imgLeft = screenFocal.dx - contentPoint.dx * newScale;
    final imgTop = screenFocal.dy - contentPoint.dy * newScale;

    final winW = _ceilPx(imgW).clamp(bounds.effMinW, workArea.width);
    final vpH = _ceilPx(imgH).clamp(bounds.minVp.height, bounds.maxVp.height);
    final winH = (vpH + chromeHeight).clamp(bounds.effMinH, workArea.height);
    final finalVp = Size(winW, math.max(1.0, winH - chromeHeight));

    final double desiredLeft;
    if (imgW <= finalVp.width) {
      desiredLeft = imgLeft - (finalVp.width - imgW) / 2;
    } else {
      desiredLeft = currentBounds.left.clamp(
        imgLeft,
        imgLeft + imgW - finalVp.width,
      );
    }

    final double desiredVpTop;
    if (imgH <= finalVp.height) {
      desiredVpTop = imgTop - (finalVp.height - imgH) / 2;
    } else {
      desiredVpTop = (currentBounds.top + topReserved).clamp(
        imgTop,
        imgTop + imgH - finalVp.height,
      );
    }
    final desiredTop = desiredVpTop - topReserved;

    final targetBounds = clampBoundsToWorkArea(
      Rect.fromLTWH(desiredLeft, desiredTop, winW, winH),
      workArea,
    );

    final newVpOrigin = targetBounds.topLeft + Offset(0, topReserved);
    final rawOffset = Offset(imgLeft - newVpOrigin.dx, imgTop - newVpOrigin.dy);
    final offset = clampOffsetForViewport(
      rawOffset,
      Size(imgW, imgH),
      finalVp,
      centerSmallImages: centerSmallImages,
    );

    return WindowFitPlan(
      windowBounds: targetBounds,
      viewportSize: finalVp,
      scale: newScale,
      offset: offset,
    );
  }

  /// 计算平滑缩放放大期间透明窗口的预扩矩形。
  ///
  /// 若 [targetBounds] 已完全包含于 [currentBounds]（如缩小或窗口已贴满工作区），
  /// 直接返回 [currentBounds] 以避免动画期间触发系统窗口 resize；
  /// 否则一次性预扩到完整 [workArea]，使整个连续缩放会话内 0 次二次 resize，
  /// 彻底消除透明窗口反复重建表面引发的闪烁。
  static Rect computeExpandedZoomBounds({
    required Rect currentBounds,
    required Rect targetBounds,
    required Rect workArea,
    double lookaheadMultiplier = 1.6,
  }) {
    if (currentBounds.isEmpty || targetBounds.isEmpty) return targetBounds;
    const eps = 0.5;
    final fitsInside =
        targetBounds.left >= currentBounds.left - eps &&
        targetBounds.top >= currentBounds.top - eps &&
        targetBounds.right <= currentBounds.right + eps &&
        targetBounds.bottom <= currentBounds.bottom + eps;
    if (fitsInside) return currentBounds;
    if (workArea.isEmpty) return targetBounds;

    final left = workArea.left.roundToDouble();
    final top = workArea.top.roundToDouble();
    final width = math.max(1.0, workArea.width.roundToDouble());
    final height = math.max(1.0, workArea.height.roundToDouble());
    return Rect.fromLTWH(left, top, width, height);
  }

  /// 计算滚动模式（漫画 / 长图）根据条带总尺寸贴合窗口后的目标矩形。
  static Rect computeBoundsForStrip({
    required Size stripContentSize,
    required Rect currentBounds,
    required Rect workArea,
    double chromeHeight = 0,
    Size minWindowSize = kMinViewerWindowSize,
  }) {
    final bounds = _viewportBounds(
      workArea: workArea,
      chromeHeight: chromeHeight,
      minWindowSize: minWindowSize,
    );
    final stripW = _ceilPx(stripContentSize.width);
    final stripH = _ceilPx(stripContentSize.height);
    final winW = stripW.clamp(bounds.effMinW, workArea.width);
    final vpH = stripH.clamp(bounds.minVp.height, bounds.maxVp.height);
    final winH = (vpH + chromeHeight).clamp(bounds.effMinH, workArea.height);
    final center = currentBounds.isEmpty
        ? workArea.center
        : currentBounds.center;
    return clampBoundsToWorkArea(
      Rect.fromCenter(center: center, width: winW, height: winH),
      workArea,
    );
  }

  /// 计算内嵌设置 / 网格总览打开时的临时扩展窗口矩形。
  static Rect computeOverlayExpandedBounds({
    required Rect currentBounds,
    required Rect workArea,
    Size minOverlaySize = kMinOverlayWindowSize,
  }) {
    final maxW = math.max(1.0, workArea.width);
    final maxH = math.max(1.0, workArea.height);
    final minW = math.min(minOverlaySize.width, workArea.width);
    final minH = math.min(minOverlaySize.height, workArea.height);
    final targetW = math.max(currentBounds.width, minW).clamp(1.0, maxW);
    final targetH = math.max(currentBounds.height, minH).clamp(1.0, maxH);
    final center = currentBounds.isEmpty
        ? workArea.center
        : currentBounds.center;
    return clampBoundsToWorkArea(
      Rect.fromCenter(center: center, width: targetW, height: targetH),
      workArea,
    );
  }

  /// 方案 A：窗口接住鼠标。
  ///
  /// 若 [cursorScreenPos] 已经落在 [desiredBounds] 的同侧可点击安全区内，
  /// 则保持 [desiredBounds] 原样不动；否则仅做最小平移使鼠标落入舒适安全区，
  /// 并确保最终窗口仍完整位于 [workArea] 内。
  static Rect anchorBoundsToCursor({
    required Rect desiredBounds,
    required Rect workArea,
    required Offset cursorScreenPos,
    required ClickPageSide side,
    double topReserved = 0,
    double bottomReserved = 0,
    double topHoverGuard = 0,
  }) {
    if (desiredBounds.isEmpty) return desiredBounds;
    final hard = _clickAnchorZone(
      windowSize: desiredBounds.size,
      side: side,
      topReserved: topReserved,
      bottomReserved: bottomReserved,
      topHoverGuard: topHoverGuard,
      comfort: false,
    );
    final relX = cursorScreenPos.dx - desiredBounds.left;
    final relY = cursorScreenPos.dy - desiredBounds.top;
    final xOk = relX >= hard.minX && relX <= hard.maxX;
    final yOk = relY >= hard.minY && relY <= hard.maxY;
    if (xOk && yOk) return desiredBounds;

    final comfort = _clickAnchorZone(
      windowSize: desiredBounds.size,
      side: side,
      topReserved: topReserved,
      bottomReserved: bottomReserved,
      topHoverGuard: topHoverGuard,
      comfort: true,
    );
    final newLeft = xOk
        ? desiredBounds.left
        : desiredBounds.left.clamp(
            cursorScreenPos.dx - comfort.maxX,
            cursorScreenPos.dx - comfort.minX,
          );
    final newTop = yOk
        ? desiredBounds.top
        : desiredBounds.top.clamp(
            cursorScreenPos.dy - comfort.maxY,
            cursorScreenPos.dy - comfort.minY,
          );
    return clampBoundsToWorkArea(
      Rect.fromLTWH(newLeft, newTop, desiredBounds.width, desiredBounds.height),
      workArea,
    );
  }

  /// 方案 C：光标吸附到窗口。
  ///
  /// 若 [cursorScreenPos] 已经落在 [targetBounds] 的同侧可点击安全区内，
  /// 返回 `null`（不移动光标）；否则返回相对 [targetBounds] 左上角的最小位移
  /// 逻辑吸附坐标，使光标稳稳回到新窗口同侧舒适热区。
  static Offset? computeCursorSnapTarget({
    required Rect targetBounds,
    required Offset cursorScreenPos,
    required ClickPageSide side,
    double topReserved = 0,
    double bottomReserved = 0,
    double topHoverGuard = 0,
  }) {
    if (targetBounds.isEmpty) return null;
    final hard = _clickAnchorZone(
      windowSize: targetBounds.size,
      side: side,
      topReserved: topReserved,
      bottomReserved: bottomReserved,
      topHoverGuard: topHoverGuard,
      comfort: false,
    );
    final relX = cursorScreenPos.dx - targetBounds.left;
    final relY = cursorScreenPos.dy - targetBounds.top;
    final xOk = relX >= hard.minX && relX <= hard.maxX;
    final yOk = relY >= hard.minY && relY <= hard.maxY;
    if (xOk && yOk) return null;

    final comfort = _clickAnchorZone(
      windowSize: targetBounds.size,
      side: side,
      topReserved: topReserved,
      bottomReserved: bottomReserved,
      topHoverGuard: topHoverGuard,
      comfort: true,
    );
    final snapX = xOk ? relX : relX.clamp(comfort.minX, comfort.maxX);
    final snapY = yOk ? relY : relY.clamp(comfort.minY, comfort.maxY);
    return Offset(snapX, snapY);
  }

  /// 将窗口矩形钳位在指定显示器工作区内（优先保持尺寸，位置回拉至可见区）。
  static Rect clampBoundsToWorkArea(Rect rect, Rect workArea) {
    if (workArea.isEmpty) return rect;
    final w = math.min(rect.width, workArea.width);
    final h = math.min(rect.height, workArea.height);
    final minLeft = workArea.left;
    final minTop = workArea.top;
    final maxLeft = workArea.right - w;
    final maxTop = workArea.bottom - h;
    final left = rect.left.clamp(minLeft, math.max(minLeft, maxLeft));
    final top = rect.top.clamp(minTop, math.max(minTop, maxTop));
    return Rect.fromLTWH(left.roundToDouble(), top.roundToDouble(), w, h);
  }

  /// 将缩放后的图片偏移量钳位在视口内（小于视口时按设置居中）。
  static Offset clampOffsetForViewport(
    Offset offset,
    Size scaledSize,
    Size viewport, {
    bool centerSmallImages = true,
  }) {
    var dx = offset.dx;
    var dy = offset.dy;
    if (scaledSize.width <= viewport.width) {
      if (centerSmallImages) dx = (viewport.width - scaledSize.width) / 2;
    } else {
      dx = dx.clamp(viewport.width - scaledSize.width, 0.0);
    }
    if (scaledSize.height <= viewport.height) {
      if (centerSmallImages) dy = (viewport.height - scaledSize.height) / 2;
    } else {
      dy = dy.clamp(viewport.height - scaledSize.height, 0.0);
    }
    return Offset(dx, dy);
  }

  static double _ceilPx(double v) => (v - 1e-6).ceilToDouble();

  static ({double minX, double maxX, double minY, double maxY})
  _clickAnchorZone({
    required Size windowSize,
    required ClickPageSide side,
    required double topReserved,
    required double bottomReserved,
    required double topHoverGuard,
    required bool comfort,
  }) {
    final w = math.max(1.0, windowSize.width);
    final h = math.max(1.0, windowSize.height);
    final contentTop = topReserved.clamp(0.0, h);
    final contentBottom = math.max(contentTop + 1.0, h - bottomReserved);
    final vpH = contentBottom - contentTop;

    final basePadY = comfort
        ? math.min(40.0, vpH * 0.2)
        : math.min(12.0, vpH * 0.15);
    final guardTop = math.min(topHoverGuard, vpH * 0.35);
    final padTop = math.max(basePadY, guardTop);
    final padBottom = basePadY;

    final double minY;
    final double maxY;
    if (contentTop + padTop <= contentBottom - padBottom) {
      minY = contentTop + padTop;
      maxY = contentBottom - padBottom;
    } else {
      final midY = (contentTop + contentBottom) / 2;
      minY = midY;
      maxY = midY;
    }

    final padX = comfort ? math.min(48.0, w * 0.16) : math.min(12.0, w * 0.1);
    final deadX = comfort ? math.min(28.0, w * 0.08) : math.min(6.0, w * 0.04);
    final halfW = w / 2;
    final double rawMinX;
    final double rawMaxX;
    final double fallbackX;
    switch (side) {
      case ClickPageSide.any:
        rawMinX = padX;
        rawMaxX = w - padX;
        fallbackX = halfW;
      case ClickPageSide.left:
        rawMinX = padX;
        rawMaxX = halfW - deadX;
        fallbackX = w * 0.25;
      case ClickPageSide.right:
        rawMinX = halfW + deadX;
        rawMaxX = w - padX;
        fallbackX = w * 0.75;
    }
    final double minX;
    final double maxX;
    if (rawMinX <= rawMaxX) {
      minX = rawMinX;
      maxX = rawMaxX;
    } else {
      minX = fallbackX;
      maxX = fallbackX;
    }
    return (minX: minX, maxX: maxX, minY: minY, maxY: maxY);
  }

  static ({double effMinW, double effMinH, Size minVp, Size maxVp})
  _viewportBounds({
    required Rect workArea,
    required double chromeHeight,
    required Size minWindowSize,
  }) {
    final safeW = math.max(1.0, workArea.width);
    final safeH = math.max(1.0, workArea.height);
    final effMinW = math.min(minWindowSize.width, safeW);
    final effMinH = math.min(minWindowSize.height, safeH);
    final minVpW = math.max(1.0, effMinW);
    final minVpH = math.max(1.0, effMinH - chromeHeight);
    final maxVpW = math.max(minVpW, workArea.width);
    final maxVpH = math.max(minVpH, workArea.height - chromeHeight);
    return (
      effMinW: effMinW,
      effMinH: effMinH,
      minVp: Size(minVpW, minVpH),
      maxVp: Size(maxVpW, maxVpH),
    );
  }
}
