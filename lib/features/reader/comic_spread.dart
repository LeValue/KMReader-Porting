import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Physical leaves share a height and meet at the spine. Letterboxing belongs
/// outside the complete spread, never between two independently centered pages.
List<Rect> comicLeafBounds(
  Size viewport,
  List<double> aspects, {
  String fit = 'contain',
}) {
  if (aspects.isEmpty) return const [];
  final safe = aspects.map((a) => a.isFinite && a > 0 ? a : 1.0).toList();
  if (fit != 'contain') {
    final width = viewport.width / safe.length;
    return List.generate(safe.length, (i) {
      final height = fit == 'fitWidth'
          ? math.min(viewport.height, width / safe[i])
          : viewport.height;
      return Rect.fromLTWH(
        i * width,
        (viewport.height - height) / 2,
        width,
        height,
      );
    });
  }
  final total = safe.fold<double>(0, (a, b) => a + b);
  final height = math.min(viewport.height, viewport.width / total);
  final top = (viewport.height - height) / 2;
  var left = (viewport.width - height * total) / 2;
  final leaves = <Rect>[];
  for (final aspect in safe) {
    final leaf = Rect.fromLTWH(left, top, height * aspect, height);
    leaves.add(leaf);
    left = leaf.right;
  }
  return leaves;
}

({Rect sheet, Rect? back, Rect? stationary}) comicCurlGeometry(
  List<Rect> source,
  List<Rect> destination,
  int direction,
) {
  if (source.length == 1) {
    return (sheet: source.single, back: null, stationary: null);
  }
  final turning = direction > 0 ? source.last : source.first;
  final stationary = direction > 0 ? source.first : source.last;
  if (destination.length == 2) {
    final back = direction > 0 ? destination.first : destination.last;
    final hinge = direction > 0 ? turning.left : turning.right;
    final backHinge = direction > 0 ? back.right : back.left;
    if ((hinge - backHinge).abs() < .5 &&
        (turning.width - back.width).abs() < .5 &&
        (turning.top - back.top).abs() < .5 &&
        (turning.bottom - back.bottom).abs() < .5) {
      return (sheet: turning, back: back, stationary: stationary);
    }
  }
  // The two textures cannot share a hinge and paper size. Curl the outgoing
  // spread as one surface so its artwork and gutter keep their exact fit.
  return (
    sheet: turning.expandToInclude(stationary),
    back: null,
    stationary: null,
  );
}

void paintComicSpine(Canvas canvas, Rect left, Rect right) {
  final top = math.max(left.top, right.top);
  final bottom = math.min(left.bottom, right.bottom);
  final width = math.min(22.0, math.min(left.width, right.width) * .1);
  if (width <= 0 || bottom <= top) return;
  final bounds = Rect.fromLTRB(
    left.right - width,
    top,
    right.left + width,
    bottom,
  );
  canvas.drawRect(
    bounds,
    Paint()
      ..shader = const LinearGradient(
        colors: [
          Colors.transparent,
          Color(0x33000000),
          Color(0x20000000),
          Colors.transparent,
        ],
        stops: [0, .49, .51, 1],
      ).createShader(bounds),
  );
}

class _ComicSpine extends CustomPainter {
  const _ComicSpine(this.left, this.right);
  final Rect left, right;

  @override
  void paint(Canvas canvas, Size size) => paintComicSpine(canvas, left, right);

  @override
  bool shouldRepaint(_ComicSpine old) => left != old.left || right != old.right;
}

class ComicSpread extends StatelessWidget {
  const ComicSpread({
    super.key,
    required this.aspects,
    required this.children,
    this.rtl = false,
    this.fit = 'contain',
    this.showSpine = false,
  });
  final List<double> aspects;
  final List<Widget> children;
  final bool rtl;
  final String fit;
  final bool showSpine;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final ordered = rtl ? children.reversed.toList() : children;
      final bounds = comicLeafBounds(
        constraints.biggest,
        rtl ? aspects.reversed.toList() : aspects,
        fit: fit,
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          for (var i = 0; i < ordered.length; i++)
            Positioned.fromRect(rect: bounds[i], child: ordered[i]),
          if (showSpine && bounds.length == 2)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _ComicSpine(bounds.first, bounds.last),
                ),
              ),
            ),
        ],
      );
    },
  );
}
