import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../l10n/strings.dart';

/// 根据指针相对图片内容视口的坐标计算是否落入左侧 / 右侧中部感应热区。
///
/// 两侧独立感应且仅覆盖垂直居中区域，避免在顶部/底部或画面中央晃动时误弹出。
({bool left, bool right}) computeSideNavHit(
  Offset localPos,
  Size viewportSize,
) {
  final w = viewportSize.width;
  final h = viewportSize.height;
  if (w <= 0 || h <= 0) return (left: false, right: false);
  if (localPos.dx < 0 ||
      localPos.dy < 0 ||
      localPos.dx > w ||
      localPos.dy > h) {
    return (left: false, right: false);
  }
  final zoneW = (w * 0.16).clamp(64.0, 128.0);
  final zoneH = (h * 0.44).clamp(112.0, 260.0);
  final inMidY = (localPos.dy - h / 2).abs() <= zoneH / 2;
  if (!inMidY) return (left: false, right: false);

  if (w < zoneW * 2) {
    final isLeft = localPos.dx < w / 2;
    return (left: isLeft, right: !isLeft);
  }
  return (left: localPos.dx <= zoneW, right: localPos.dx >= w - zoneW);
}

/// 视口两侧垂直居中的悬浮翻页按钮（左侧上一张、右侧下一张）。
///
/// 热区本身不覆盖拦截层，确保热区空白处仍可自由拖图、拖窗、双击与右键；
/// 仅在圆形按钮显示时拦截其本体点击，实现零延迟连续翻页。
class SideNavButtons extends StatelessWidget {
  const SideNavButtons({
    super.key,
    required this.hoverZone,
    required this.enabled,
    required this.canGoPrev,
    required this.canGoNext,
    required this.onPrev,
    required this.onNext,
  });

  final ValueListenable<({bool left, bool right})> hoverZone;
  final bool enabled;
  final bool canGoPrev;
  final bool canGoNext;
  final VoidCallback onPrev;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<({bool left, bool right})>(
      valueListenable: hoverZone,
      builder: (context, zone, _) {
        final showLeft = enabled && canGoPrev && zone.left;
        final showRight = enabled && canGoNext && zone.right;
        return Stack(
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 14),
                child: SideNavButton(
                  key: const ValueKey('sideNavPrev'),
                  visible: showLeft,
                  isLeft: true,
                  tooltip: lt("上一张"),
                  onTap: onPrev,
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 14),
                child: SideNavButton(
                  key: const ValueKey('sideNavNext'),
                  visible: showRight,
                  isLeft: false,
                  tooltip: lt("下一张"),
                  onTap: onNext,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 单个圆形悬浮翻页按钮（半透明深灰底 + 白色尖括号，亮暗图片上均清晰可辨）。
class SideNavButton extends StatefulWidget {
  const SideNavButton({
    super.key,
    required this.visible,
    required this.isLeft,
    required this.tooltip,
    required this.onTap,
  });

  final bool visible;
  final bool isLeft;
  final String tooltip;
  final VoidCallback onTap;

  @override
  State<SideNavButton> createState() => _SideNavButtonState();
}

class _SideNavButtonState extends State<SideNavButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  void didUpdateWidget(covariant SideNavButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible && (_hover || _pressed)) {
      _hover = false;
      _pressed = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = _pressed
        ? const Color(0xFF141414).withValues(alpha: 0.86)
        : _hover
        ? const Color(0xFF1A1A1A).withValues(alpha: 0.74)
        : const Color(0xFF1F1F1F).withValues(alpha: 0.52);

    return IgnorePointer(
      ignoring: !widget.visible,
      child: AnimatedSlide(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        offset: widget.visible
            ? Offset.zero
            : Offset(widget.isLeft ? -0.16 : 0.16, 0),
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          opacity: widget.visible ? 1.0 : 0.0,
          child: Tooltip(
            message: widget.tooltip,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() {
                _hover = false;
                _pressed = false;
              }),
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) {
                  if ((e.buttons & kPrimaryMouseButton) != 0) {
                    setState(() => _pressed = true);
                  }
                },
                onPointerUp: (_) {
                  if (_pressed) setState(() => _pressed = false);
                },
                onPointerCancel: (_) {
                  if (_pressed) setState(() => _pressed = false);
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTap,
                  child: AnimatedScale(
                    scale: _pressed ? 0.94 : 1.0,
                    duration: const Duration(milliseconds: 90),
                    curve: Curves.easeOutCubic,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 120),
                      curve: Curves.easeOutCubic,
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: bgColor,
                        border: Border.all(
                          color: Colors.white.withValues(
                            alpha: _hover ? 0.22 : 0.14,
                          ),
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.22),
                            blurRadius: 10,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Center(
                        child: Icon(
                          widget.isLeft
                              ? Icons.chevron_left_rounded
                              : Icons.chevron_right_rounded,
                          size: 28,
                          color: Colors.white.withValues(
                            alpha: _hover ? 0.98 : 0.88,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
