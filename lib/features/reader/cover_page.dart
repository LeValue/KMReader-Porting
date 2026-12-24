import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/page_motion.dart';

/// Slide keeps both sheets at the scroll position. Cover holds the lower sheet
/// still while the upper sheet follows the scroll position.
class CoverPage extends StatelessWidget {
  const CoverPage({
    super.key,
    required this.controller,
    required this.index,
    required this.reverse,
    required this.background,
    required this.child,
    this.motion = const PageMotion(),
    this.cover = true,
  });
  final PageController controller;
  final int index;
  final bool reverse, cover;
  final Color background;
  final Widget child;
  final PageMotion motion;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => AnimatedBuilder(
      animation: controller,
      child: ColoredBox(color: background, child: child),
      builder: (context, child) {
        final page =
            controller.hasClients && controller.position.hasContentDimensions
            ? controller.page ?? controller.initialPage.toDouble()
            : controller.initialPage.toDouble();
        final offset = page - index,
            sign = reverse ? -1.0 : 1.0,
            w = constraints.maxWidth;
        final moving = page % 1 > .001 && page % 1 < .999;
        final lower = cover ? offset >= 0 : offset < 0;
        final sheet = CustomPaint(
          foregroundPainter: _PageShade(
            offset,
            reverse,
            cover,
            moving && lower,
          ),
          child: child!,
        );
        return Transform.translate(
          offset: Offset(moving && cover && lower ? offset * w * sign : 0, 0),
          child: sheet,
        );
      },
    ),
  );
}

class _PageShade extends CustomPainter {
  const _PageShade(this.offset, this.reverse, this.cover, this.active);
  final double offset;
  final bool reverse, cover, active;
  @override
  void paint(Canvas canvas, Size size) {
    if (!active) return;
    final p = (cover ? offset : 1 + offset).clamp(0.0, 1.0);
    final wave = math.sin(math.pi * p);
    final edge = cover ? (1 - p) * size.width : 0.0;
    final seam = reverse ? size.width - edge : edge;
    final direction = (cover ? -1.0 : 1.0) * (reverse ? -1 : 1);
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = Colors.black.withValues(alpha: .08 * wave),
    );
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader =
            LinearGradient(
              colors: direction > 0
                  ? [
                      Colors.black.withValues(alpha: .10 * wave),
                      Colors.transparent,
                    ]
                  : [
                      Colors.transparent,
                      Colors.black.withValues(alpha: .10 * wave),
                    ],
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
            ).createShader(
              Rect.fromPoints(
                Offset(seam, 0),
                Offset(seam + direction * size.width * .45, size.height),
              ),
            ),
    );
  }

  @override
  bool shouldRepaint(_PageShade old) =>
      offset != old.offset ||
      reverse != old.reverse ||
      cover != old.cover ||
      active != old.active;
}
