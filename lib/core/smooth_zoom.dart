import 'dart:math' as math;
import 'dart:ui';

/// 将滚轮 delta 换算为标准格数。
///
/// 普通机械滚轮（Windows 常见 ±100 / ±120）稳定吸附为 ±1.0 格，确保往返缩放精确对称；
/// 高精度滚轮与触控板按 120px/格 连续比例缩放并做安全限幅，消除轻拨猛跳。
double wheelZoomNotches(double dy) {
  if (!dy.isFinite) return 0;
  final abs = dy.abs();
  if (abs < 1e-6) return 0;
  if (abs >= 80 && abs <= 140) return dy.sign;
  return (dy / 120.0).clamp(-3.0, 3.0);
}

/// 根据滚轮 delta 与单格倍率 [step] 计算本次缩放系数。
/// [dy] > 0 表示缩小（向下滚），[dy] < 0 表示放大（向上滚）。
double wheelZoomFactor(double dy, double step) {
  final notches = wheelZoomNotches(dy);
  if (notches == 0) return 1.0;
  if (notches == 1.0) return 1.0 / step;
  if (notches == -1.0) return step;
  return math.pow(step, -notches).toDouble();
}

/// 对数空间指数逼近平滑缩放引擎。
///
/// 与 [WheelScroller] 同款物理模型：连续滚轮仅累积目标倍率而非重启动画，
/// 速度自然叠加且每帧相对倍率变化恒定，兼顾丝滑感与跟手性。
class SmoothZoomEngine {
  static const double _logEpsilon = 8e-4;

  bool _active = false;
  double _targetScale = 1.0;
  Offset _focal = Offset.zero;
  double _tauMs = 40.0;

  bool get active => _active;
  double get targetScale => _targetScale;
  Offset get focal => _focal;

  /// 在对数空间累积目标缩放倍率，返回钳位后的新目标倍率。
  double addFactor({
    required double currentScale,
    required double factor,
    required Offset focal,
    required double minScale,
    required double maxScale,
    required int durationMs,
  }) {
    if (!currentScale.isFinite ||
        currentScale <= 0 ||
        !factor.isFinite ||
        factor <= 0) {
      return currentScale;
    }
    final lo = minScale.isFinite && minScale > 0 ? minScale : 1e-6;
    final hi = maxScale.isFinite && maxScale >= lo ? maxScale : lo;
    final base = _active ? _targetScale : currentScale;
    final next = (base * factor).clamp(lo, hi);
    _targetScale = next;
    _focal = focal;
    // 一个时长内走完约 95% → tau = durationMs / ln(20) ≈ durationMs / 3
    _tauMs = math.max(16.0, durationMs / 3.0);
    _active =
        (math.log(_targetScale) - math.log(currentScale)).abs() >= _logEpsilon;
    return _targetScale;
  }

  /// 系统窗口原点发生变化时，同步平移焦点坐标以保持屏幕锚点不动。
  void shiftFocal(Offset delta) {
    if (_active) _focal += delta;
  }

  /// 推进一步（[dtMs] 为帧间隔毫秒），返回下一帧倍率及是否已收敛。
  ({double scale, bool done}) step(double currentScale, double dtMs) {
    if (!_active || !currentScale.isFinite || currentScale <= 0) {
      _active = false;
      return (scale: currentScale, done: true);
    }
    final clampedDt = dtMs.clamp(1.0, 50.0);
    final logCur = math.log(currentScale);
    final logTarget = math.log(_targetScale);
    final diff = logTarget - logCur;
    if (diff.abs() < _logEpsilon) {
      final finalScale = _targetScale;
      _active = false;
      return (scale: finalScale, done: true);
    }
    final alpha = 1.0 - math.exp(-clampedDt / _tauMs);
    final nextScale = math.exp(logCur + diff * alpha);
    return (scale: nextScale, done: false);
  }

  void reset() {
    _active = false;
  }
}
