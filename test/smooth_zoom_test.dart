import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/smooth_zoom.dart';
import 'package:limeimage/core/window_fit.dart';
import 'package:limeimage/ui/side_nav_buttons.dart';

void main() {
  group('wheelZoomNotches & wheelZoomFactor', () {
    test('snaps standard mechanical wheel deltas to exact ±1 notch', () {
      expect(wheelZoomNotches(120), 1.0);
      expect(wheelZoomNotches(-120), -1.0);
      expect(wheelZoomNotches(100), 1.0);
      expect(wheelZoomNotches(-100), -1.0);
      expect(wheelZoomFactor(120, 1.15), 1.0 / 1.15);
      expect(wheelZoomFactor(-120, 1.15), 1.15);
    });

    test('scales fine high-resolution deltas proportionally and clamps', () {
      expect(wheelZoomNotches(30), closeTo(0.25, 1e-9));
      expect(wheelZoomNotches(-15), closeTo(-0.125, 1e-9));
      expect(wheelZoomNotches(600), 3.0);
      expect(wheelZoomNotches(-600), -3.0);
      expect(wheelZoomNotches(0), 0.0);
      expect(wheelZoomNotches(double.nan), 0.0);
      expect(wheelZoomFactor(0, 1.15), 1.0);

      final up = wheelZoomFactor(-30, 1.15);
      final down = wheelZoomFactor(30, 1.15);
      expect(up, greaterThan(1.0));
      expect(up, lessThan(1.15));
      expect(up * down, closeTo(1.0, 1e-12));
    });
  });

  group('SmoothZoomEngine', () {
    test('converges monotonically in log-space and preserves symmetry', () {
      final engine = SmoothZoomEngine();
      var scale = 1.0;

      for (var i = 0; i < 4; i++) {
        engine.addFactor(
          currentScale: scale,
          factor: 1.15,
          focal: const Offset(200, 150),
          minScale: 0.05,
          maxScale: 32.0,
          durationMs: 120,
        );
      }
      expect(engine.active, isTrue);
      final expectedPeak = 1.15 * 1.15 * 1.15 * 1.15;
      expect(engine.targetScale, closeTo(expectedPeak, 1e-9));

      var prev = scale;
      var steps = 0;
      while (engine.active && steps < 120) {
        final res = engine.step(scale, 16.0);
        expect(res.scale, greaterThanOrEqualTo(prev));
        prev = res.scale;
        scale = res.scale;
        steps++;
      }
      expect(engine.active, isFalse);
      expect(scale, closeTo(expectedPeak, 1e-9));
      expect(steps, greaterThan(3));

      for (var i = 0; i < 4; i++) {
        engine.addFactor(
          currentScale: scale,
          factor: 1.0 / 1.15,
          focal: const Offset(200, 150),
          minScale: 0.05,
          maxScale: 32.0,
          durationMs: 120,
        );
      }
      while (engine.active) {
        scale = engine.step(scale, 16.0).scale;
      }
      expect(scale, closeTo(1.0, 1e-9));
    });

    test('shifts focal point cleanly when window origin changes', () {
      final engine = SmoothZoomEngine();
      engine.addFactor(
        currentScale: 1.0,
        factor: 1.2,
        focal: const Offset(100, 80),
        minScale: 0.05,
        maxScale: 32.0,
        durationMs: 120,
      );
      engine.shiftFocal(const Offset(50, 30));
      expect(engine.focal, const Offset(150, 110));
    });
  });

  group('WindowFit.computeExpandedZoomBounds', () {
    const workArea = Rect.fromLTWH(0, 0, 1920, 1040);

    test('returns current bounds unchanged when shrinking or contained', () {
      const current = Rect.fromLTWH(560, 220, 800, 600);
      const smaller = Rect.fromLTWH(660, 295, 600, 450);
      final expanded = WindowFit.computeExpandedZoomBounds(
        currentBounds: current,
        targetBounds: smaller,
        workArea: workArea,
      );
      expect(expanded, current);
    });

    test('pre-expands with lookahead and clamps inside workArea', () {
      const current = Rect.fromLTWH(560, 220, 800, 600);
      const target = Rect.fromLTWH(460, 145, 1000, 750);
      final expanded = WindowFit.computeExpandedZoomBounds(
        currentBounds: current,
        targetBounds: target,
        workArea: workArea,
      );
      expect(expanded.left, lessThan(target.left));
      expect(expanded.top, lessThan(target.top));
      expect(expanded.right, greaterThan(target.right));
      expect(expanded.bottom, greaterThan(target.bottom));
      expect(expanded.left, greaterThanOrEqualTo(workArea.left));
      expect(expanded.top, greaterThanOrEqualTo(workArea.top));
      expect(expanded.right, lessThanOrEqualTo(workArea.right));
      expect(expanded.bottom, lessThanOrEqualTo(workArea.bottom));
    });
  });

  group('computeSideNavHit', () {
    test('detects independent middle-left and middle-right zones only', () {
      const vp = Size(1000, 600);
      expect(computeSideNavHit(const Offset(40, 300), vp), (
        left: true,
        right: false,
      ));
      expect(computeSideNavHit(const Offset(960, 300), vp), (
        left: false,
        right: true,
      ));
      // 画面中央不触发
      expect(computeSideNavHit(const Offset(500, 300), vp), (
        left: false,
        right: false,
      ));
      // 左上角与右下角（超出中部垂直高度）不触发
      expect(computeSideNavHit(const Offset(40, 40), vp), (
        left: false,
        right: false,
      ));
      expect(computeSideNavHit(const Offset(960, 570), vp), (
        left: false,
        right: false,
      ));
      // 越界不触发
      expect(computeSideNavHit(const Offset(-5, 300), vp), (
        left: false,
        right: false,
      ));
    });

    test(
      'keeps left and right zones mutually exclusive on narrow viewport',
      () {
        const narrow = Size(100, 300);
        expect(computeSideNavHit(const Offset(25, 150), narrow), (
          left: true,
          right: false,
        ));
        expect(computeSideNavHit(const Offset(75, 150), narrow), (
          left: false,
          right: true,
        ));
      },
    );
  });
}
