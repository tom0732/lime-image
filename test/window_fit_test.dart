import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/window_fit.dart';
import 'package:limeimage/models/enums.dart';

void main() {
  const workArea = Rect.fromLTWH(0, 0, 1920, 1040);
  const initialBounds = Rect.fromLTWH(320, 110, 1280, 820);

  group('WindowFit.computeForMode', () {
    test('originalSize renders physical 1:1 across DPI scales', () {
      final dpr1 = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: const Size(800, 600),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(dpr1.scale, closeTo(1.0, 1e-9));
      expect(dpr1.windowBounds.size, const Size(800, 600));
      expect(dpr1.offset, Offset.zero);

      final dpr15 = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: const Size(1200, 900),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.5,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(dpr15.scale, closeTo(1 / 1.5, 1e-9));
      expect(dpr15.windowBounds.size, const Size(800, 600));

      final dpr2 = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: const Size(1200, 900),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 2.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(dpr2.scale, closeTo(0.5, 1e-9));
      expect(dpr2.windowBounds.size, const Size(600, 450));
    });

    test('upscales images smaller than 420x320 in all modes', () {
      const tiny = Size(200, 150);
      for (final mode in [
        ViewMode.autoFit,
        ViewMode.originalSize,
        ViewMode.fitWidth,
        ViewMode.fitHeight,
        ViewMode.doublePage,
        ViewMode.focusLock,
        ViewMode.centerLock,
      ]) {
        final plan = WindowFit.computeForMode(
          mode: mode,
          contentSize: tiny,
          currentBounds: initialBounds,
          workArea: workArea,
          devicePixelRatio: 1.0,
          minZoom: 0.05,
          maxZoom: 32,
          upscaleSmallImages: false,
          readingDirection: ReadingDirection.ltr,
        );
        final renderedW = tiny.width * plan.scale;
        final renderedH = tiny.height * plan.scale;
        expect(renderedW, greaterThanOrEqualTo(420 - 1e-6), reason: mode.name);
        expect(renderedH, greaterThanOrEqualTo(320 - 1e-6), reason: mode.name);
        expect(plan.windowBounds.width, closeTo(427, 1), reason: mode.name);
        expect(plan.windowBounds.height, closeTo(320, 1), reason: mode.name);
      }

      // 800x600 at 200% DPI has 400x300 logical size (< 420x320), so it also
      // upscales cleanly to cover 420x320.
      final hiDpiSmall = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: const Size(800, 600),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 2.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(800 * hiDpiSmall.scale, greaterThanOrEqualTo(420 - 1e-6));
      expect(600 * hiDpiSmall.scale, greaterThanOrEqualTo(320 - 1e-6));
      expect(hiDpiSmall.windowBounds.size, const Size(427, 320));
    });

    test('clamps extreme aspect ratio tiny image within workArea', () {
      const strip = Size(200, 10);
      final plan = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: strip,
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(strip.width * plan.scale, closeTo(1920, 1e-6));
      expect(plan.windowBounds.width, 1920);
      expect(plan.windowBounds.height, 320);
      expect(plan.windowBounds.left, greaterThanOrEqualTo(workArea.left));
      expect(plan.windowBounds.right, lessThanOrEqualTo(workArea.right));
    });

    test('originalSize keeps oversized image at 1:1 and fills workArea', () {
      final plan = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: const Size(4000, 3000),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(plan.scale, closeTo(1.0, 1e-9));
      expect(plan.windowBounds, workArea);
      expect(plan.offset, const Offset((1920 - 4000) / 2, (1040 - 3000) / 2));
    });

    test('autoFit shrinks oversized image and hugs its aspect ratio', () {
      final plan = WindowFit.computeForMode(
        mode: ViewMode.autoFit,
        contentSize: const Size(4000, 3000),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      final expectedScale = 1040 / 3000;
      expect(plan.scale, closeTo(expectedScale, 1e-9));
      expect(plan.windowBounds.width, closeTo(4000 * expectedScale, 1));
      expect(plan.windowBounds.height, 1040);
    });

    test('fitWidth and fitHeight hug the secondary axis tightly', () {
      final wPlan = WindowFit.computeForMode(
        mode: ViewMode.fitWidth,
        contentSize: const Size(1600, 600),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: true,
        readingDirection: ReadingDirection.ltr,
      );
      expect(wPlan.windowBounds.width, 1920);
      expect(wPlan.windowBounds.height, 720);

      final hPlan = WindowFit.computeForMode(
        mode: ViewMode.fitHeight,
        contentSize: const Size(600, 1600),
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.0,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(hPlan.scale, closeTo(1040 / 1600, 1e-9));
      expect(hPlan.windowBounds.height, 1040);
      expect(hPlan.windowBounds.width, 420);
    });

    test('ceils fractional fitted dimensions to avoid sub-pixel overflow', () {
      const content = Size(1001, 701);
      final plan = WindowFit.computeForMode(
        mode: ViewMode.originalSize,
        contentSize: content,
        currentBounds: initialBounds,
        workArea: workArea,
        devicePixelRatio: 1.5,
        minZoom: 0.05,
        maxZoom: 32,
        upscaleSmallImages: false,
        readingDirection: ReadingDirection.ltr,
      );
      expect(plan.windowBounds.width, 668);
      expect(plan.windowBounds.height, 468);
      expect(
        plan.windowBounds.width,
        greaterThanOrEqualTo(content.width * plan.scale),
      );
      expect(
        plan.windowBounds.height,
        greaterThanOrEqualTo(content.height * plan.scale),
      );
    });
  });

  group('WindowFit.computeForZoom', () {
    test('resizes window tightly while anchoring focal pixel', () {
      const content = Size(800, 600);
      const startBounds = Rect.fromLTWH(560, 220, 800, 600);
      const focal = Offset(100, 120);
      final screenFocalBefore = startBounds.topLeft + focal;

      final zoomed = WindowFit.computeForZoom(
        contentSize: content,
        currentBounds: startBounds,
        workArea: workArea,
        oldScale: 1.0,
        oldOffset: Offset.zero,
        focal: focal,
        targetScale: 1.25,
        minZoom: 0.05,
        maxZoom: 32,
      );

      expect(zoomed.scale, closeTo(1.25, 1e-9));
      expect(zoomed.windowBounds.size, const Size(1000, 750));
      final screenFocalAfter =
          zoomed.windowBounds.topLeft + zoomed.offset + focal * zoomed.scale;
      expect(screenFocalAfter.dx, closeTo(screenFocalBefore.dx, 1.0));
      expect(screenFocalAfter.dy, closeTo(screenFocalBefore.dy, 1.0));
    });

    test('clamps zoom-out floor to 420x320 cover scale', () {
      const content = Size(800, 600);
      const startBounds = Rect.fromLTWH(560, 220, 800, 600);

      final zoomedOut = WindowFit.computeForZoom(
        contentSize: content,
        currentBounds: startBounds,
        workArea: workArea,
        oldScale: 1.0,
        oldOffset: Offset.zero,
        focal: const Offset(400, 300),
        targetScale: 0.1,
        minZoom: 0.05,
        maxZoom: 32,
      );

      expect(zoomedOut.scale, closeTo(320 / 600, 1e-9));
      expect(zoomedOut.windowBounds.width, closeTo(427, 1));
      expect(zoomedOut.windowBounds.height, 320);
    });

    test('preserves chrome height and clamps within workArea when huge', () {
      const content = Size(800, 600);
      const startBounds = Rect.fromLTWH(560, 180, 800, 634);

      final huge = WindowFit.computeForZoom(
        contentSize: content,
        currentBounds: startBounds,
        workArea: workArea,
        oldScale: 1.0,
        oldOffset: Offset.zero,
        focal: const Offset(400, 300),
        targetScale: 3.0,
        minZoom: 0.05,
        maxZoom: 32,
        topReserved: 34,
      );

      expect(huge.scale, closeTo(3.0, 1e-9));
      expect(huge.windowBounds, workArea);
      expect(huge.viewportSize, const Size(1920, 1006));
    });

    test('expands tiny window to readable size for overlay modals', () {
      final expanded = WindowFit.computeOverlayExpandedBounds(
        currentBounds: const Rect.fromLTWH(700, 350, 427, 320),
        workArea: workArea,
      );
      expect(expanded.width, greaterThanOrEqualTo(kMinOverlayWindowSize.width));
      expect(
        expanded.height,
        greaterThanOrEqualTo(kMinOverlayWindowSize.height),
      );
      expect(expanded.left, greaterThanOrEqualTo(workArea.left));
      expect(expanded.top, greaterThanOrEqualTo(workArea.top));
      expect(expanded.right, lessThanOrEqualTo(workArea.right));
      expect(expanded.bottom, lessThanOrEqualTo(workArea.bottom));
    });
  });

  group('WindowFit click-page anti-miss anchoring', () {
    test('anchorBoundsToCursor moves small window to catch right cursor', () {
      const smallCentered = Rect.fromLTWH(750, 360, 420, 320);
      const cursor = Offset(1400, 520);

      final anchored = WindowFit.anchorBoundsToCursor(
        desiredBounds: smallCentered,
        workArea: workArea,
        cursorScreenPos: cursor,
        side: ClickPageSide.right,
        topHoverGuard: 48,
      );

      expect(anchored.size, smallCentered.size);
      expect(anchored.top, smallCentered.top);
      expect(cursor.dx, greaterThan(anchored.center.dx + 20));
      expect(cursor.dx, lessThan(anchored.right - 20));
      expect(anchored.right, lessThanOrEqualTo(workArea.right));
    });

    test('anchorBoundsToCursor keeps bounds unchanged when already safe', () {
      const largeCentered = Rect.fromLTWH(160, 70, 1600, 900);
      const cursor = Offset(1400, 520);

      final anchored = WindowFit.anchorBoundsToCursor(
        desiredBounds: largeCentered,
        workArea: workArea,
        cursorScreenPos: cursor,
        side: ClickPageSide.right,
        topHoverGuard: 48,
      );

      expect(anchored, largeCentered);
    });

    test('anchorBoundsToCursor avoids auto-hide title bar hover zone', () {
      const flatCentered = Rect.fromLTWH(560, 360, 800, 320);
      const cursorNearTop = Offset(1120, 372);

      final anchored = WindowFit.anchorBoundsToCursor(
        desiredBounds: flatCentered,
        workArea: workArea,
        cursorScreenPos: cursorNearTop,
        side: ClickPageSide.right,
        topHoverGuard: 48,
      );

      expect(anchored.left, flatCentered.left);
      expect(cursorNearTop.dy - anchored.top, greaterThanOrEqualTo(48));
    });

    test('anchorBoundsToCursor clamps cleanly near screen edge', () {
      const smallCentered = Rect.fromLTWH(750, 360, 420, 320);
      const edgeCursor = Offset(1905, 520);

      final anchored = WindowFit.anchorBoundsToCursor(
        desiredBounds: smallCentered,
        workArea: workArea,
        cursorScreenPos: edgeCursor,
        side: ClickPageSide.right,
      );

      expect(anchored.right, workArea.right);
      expect(edgeCursor.dx, greaterThan(anchored.center.dx));
      expect(edgeCursor.dx, lessThan(anchored.right));
    });

    test('computeCursorSnapTarget snaps minimal delta and skips safe pos', () {
      const smallCentered = Rect.fromLTWH(750, 360, 420, 320);
      const cursor = Offset(1400, 520);

      final snap = WindowFit.computeCursorSnapTarget(
        targetBounds: smallCentered,
        cursorScreenPos: cursor,
        side: ClickPageSide.right,
        topHoverGuard: 48,
      );

      expect(snap, isNotNull);
      expect(snap!.dx, closeTo(420 - 48, 1e-6));
      expect(snap.dy, closeTo(520 - 360, 1e-6));

      // Returning to large centered image: snapped screen cursor is already in
      // the right safe zone, so no extra cursor jump is emitted.
      const largeCentered = Rect.fromLTWH(160, 70, 1600, 900);
      final snappedScreen = smallCentered.topLeft + snap;
      final backSnap = WindowFit.computeCursorSnapTarget(
        targetBounds: largeCentered,
        cursorScreenPos: snappedScreen,
        side: ClickPageSide.right,
        topHoverGuard: 48,
      );
      expect(backSnap, isNull);
    });

    test('computeCursorSnapTarget snaps crossed left click back to left', () {
      const centered = Rect.fromLTWH(560, 220, 800, 600);
      const crossedCursor = Offset(1050, 400);

      final snap = WindowFit.computeCursorSnapTarget(
        targetBounds: centered,
        cursorScreenPos: crossedCursor,
        side: ClickPageSide.left,
      );

      expect(snap, isNotNull);
      expect(snap!.dx, lessThan(centered.width / 2 - 20));
      expect(snap.dy, closeTo(400 - 220, 1e-6));
    });
  });
}
