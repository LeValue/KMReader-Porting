import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/page_motion.dart';

/// The leading edge travels from the outside of the lower page to the
/// inside of the upper one. Both pages are centered, even at different fits.
double coverTravel(Rect lower, Rect upper) => (lower.width + upper.width) / 2;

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
    this.paperBounds,
  });
  final PageController controller;
  final int index;
  final bool reverse, cover;
  final Color background;
  final Widget child;
  final PageMotion motion;
  final Rect Function(Size, int)? paperBounds;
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
        final size = constraints.biggest;
        final viewport = Offset.zero & size;
        final offset = page - index, sign = reverse ? -1.0 : 1.0;
        final p = page - page.floor();
        final moving = p > 0 && offset.abs() < 1;
        final lower = cover ? offset >= 0 : offset < 0;
        var correction = 0.0;
        var clip = viewport;
        var shadow = viewport;
        var edge = 0.0;
        if (moving && cover) {
          final first = paperBounds?.call(size, page.floor()) ?? viewport;
          final last = paperBounds?.call(size, page.ceil()) ?? viewport;
          final travel = coverTravel(first, last);
          edge = reverse ? first.left + p * travel : first.right - p * travel;
          // Cancel the PageView offset and move only the incoming artwork.
          // Clip both layers at the same seam, keeping letterboxing outside.
          final shift = lower ? 0.0 : sign * (1 - p) * travel;
          correction = offset * size.width * sign + shift;
          final window = Rect.lerp(first, last, p)!;
          final leftSide = lower != reverse;
          clip = Rect.fromLTRB(
            (leftSide ? window.left : edge) - shift,
            0,
            (leftSide ? edge : window.right) - shift,
            size.height,
          );
          shadow = first;
        } else if (moving && lower) {
          // Slide keeps the earlier sheet on top. The later one is painted
          // last by the sliver, so reveal only its exposed strip.
          correction = .9 * offset * size.width * sign;
          edge = reverse ? size.width - correction : -correction;
          clip = Rect.fromLTRB(
            reverse ? 0 : edge,
            0,
            reverse ? edge : size.width,
            size.height,
          );
        }
        return Transform.translate(
          offset: Offset(correction, 0),
          child: ClipRect(
            clipper: _SheetClip(clip),
            child: CustomPaint(
              foregroundPainter: moving && lower
                  ? _PageShade(p, edge, shadow, cover != reverse)
                  : null,
              child: child!,
            ),
          ),
        );
      },
    ),
  );
}

class _SheetClip extends CustomClipper<Rect> {
  const _SheetClip(this.rect);
  final Rect rect;
  @override
  Rect getClip(Size size) => rect;
  @override
  bool shouldReclip(_SheetClip old) => rect != old.rect;
}

class _PageShade extends CustomPainter {
  const _PageShade(this.progress, this.seam, this.paper, this.left);
  final double progress, seam;
  final Rect paper;
  final bool left;
  @override
  void paint(Canvas canvas, Size size) {
    final wave = math.sin(math.pi * progress);
    final direction = left ? -1 : 1;
    canvas.drawRect(
      paper,
      Paint()..color = Colors.black.withValues(alpha: .08 * wave),
    );
    canvas.drawRect(
      paper,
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
                Offset(seam + direction * paper.width * .45, size.height),
              ),
            ),
    );
  }

  @override
  bool shouldRepaint(_PageShade old) =>
      progress != old.progress ||
      seam != old.seam ||
      paper != old.paper ||
      left != old.left;
}
