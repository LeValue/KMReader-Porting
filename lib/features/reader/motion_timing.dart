import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// No wall-clock catch-up jump after a late frame. The first delivered frame is
/// the origin; pointer motion stays direct and only automatic settling is paced.
class ReaderMotionSimulation extends Simulation {
  ReaderMotionSimulation(
    this.from,
    this.to,
    Duration duration, {
    this.velocity = 0,
    this.automatic = true,
  }) : seconds = duration.inMicroseconds / Duration.microsecondsPerSecond;
  final double from, to, seconds, velocity;
  final bool automatic;
  double? _last;
  double _elapsed = 0;
  @override
  double x(double time) {
    if (_last != null) _elapsed += (time - _last!).clamp(0, .032);
    _last = time;
    final t = (_elapsed / seconds).clamp(0.0, 1.0);
    final delta = to - from;
    final tangent = delta == 0
        ? 0.0
        : (velocity * seconds / delta).clamp(0.0, 3.0);
    final eased = automatic
        ? readerEase.transform(t)
        : -2 * t * t * t + 3 * t * t + tangent * (t * t * t - 2 * t * t + t);
    return from + delta * eased;
  }

  @override
  double dx(double time) {
    final t = (_elapsed / seconds).clamp(0.0, 1.0), delta = to - from;
    final tangent = delta == 0
        ? 0.0
        : (velocity * seconds / delta).clamp(0.0, 3.0);
    return delta /
        seconds *
        (automatic
            ? 30 * t * t * (1 - t) * (1 - t)
            : -6 * t * t + 6 * t + tangent * (3 * t * t - 4 * t + 1));
  }

  @override
  bool isDone(double time) => _elapsed >= seconds;
}

class _ReaderEase extends Curve {
  const _ReaderEase();
  @override
  double transformInternal(double t) => t * t * t * (10 + t * (-15 + 6 * t));
}

const Curve readerEase = _ReaderEase();

/// Keep PageView's native spring and velocity, but avoid catching up a stalled
/// render thread in a single large scroll-position jump after release.
class PacedReaderSimulation extends Simulation {
  PacedReaderSimulation(this.source);
  final Simulation source;
  double? _last;
  double _time = 0;
  @override
  double x(double time) {
    if (_last != null) _time += (time - _last!).clamp(0, .032);
    _last = time;
    return source.x(_time);
  }

  @override
  double dx(double time) => source.dx(_time);
  @override
  bool isDone(double time) => source.isDone(_time);
}

class ReaderPagePhysics extends PageScrollPhysics {
  const ReaderPagePhysics({
    super.parent,
    this.isAnimating,
    this.swipeOrigin,
    this.swipeExtent,
    this.coverExtent,
  });
  final bool Function()? isAnimating;
  final int? Function()? swipeOrigin;
  final double Function()? swipeExtent;
  final double Function(int lowerIndex)? coverExtent;
  @override
  ReaderPagePhysics applyTo(ScrollPhysics? ancestor) => ReaderPagePhysics(
    parent: buildParent(ancestor),
    isAnimating: isAnimating,
    swipeOrigin: swipeOrigin,
    swipeExtent: swipeExtent,
    coverExtent: coverExtent,
  );

  ({double first, double last, double stride, int origin})? _swipeBounds(
    ScrollMetrics position,
  ) {
    final origin = swipeOrigin?.call();
    if (origin == null ||
        position is! PageMetrics ||
        !position.hasContentDimensions ||
        position.viewportDimension <= 0) {
      return null;
    }
    final stride = position.viewportDimension * position.viewportFraction;
    return (
      first: math.max(position.minScrollExtent, (origin - 1) * stride),
      last: math.min(position.maxScrollExtent, (origin + 1) * stride),
      stride: stride,
      origin: origin,
    );
  }

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    final movement = super.applyPhysicsToUserOffset(position, offset);
    final bounds = _swipeBounds(position);
    if (bounds == null) return movement;
    final current = position.pixels;
    final extent = coverExtent;
    if (extent == null) {
      return current - (current - movement).clamp(bounds.first, bounds.last);
    }
    // PageView advances a viewport per turn. Map the pointer to the actual
    // cover seam, including a reversal across differently sized neighbours.
    final origin = bounds.origin * bounds.stride;
    final from = current - origin;
    double scale(double dx) {
      if (dx == 0) return 1;
      final width = extent(bounds.origin + (dx < 0 ? -1 : 0));
      return width > 0 ? width / bounds.stride : 1;
    }

    final to = from * scale(from) - movement;
    return current - (origin + to / scale(to)).clamp(bounds.first, bounds.last);
  }

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    // A programmatic frame already owns the offset. jumpTo must not launch a
    // competing snap spring between its next two delivered frames.
    if (isAnimating?.call() ?? false) return null;
    final bounds = _swipeBounds(position);
    if (bounds != null) {
      // Slide stays in screen pixels. Cover already uses fitted page units.
      final tolerance = toleranceFor(position);
      final start = position.pixels;
      final bias = velocity.abs() > tolerance.velocity ? velocity.sign / 2 : 0;
      final extent = swipeExtent?.call() ?? bounds.stride;
      final paper = extent > 0
          ? math.min(extent, bounds.stride)
          : bounds.stride;
      final travelled = start - bounds.origin * bounds.stride;
      if (coverExtent != null && travelled != 0) {
        final width = coverExtent!(bounds.origin + (travelled < 0 ? -1 : 0));
        if (width > 0) velocity *= bounds.stride / width;
      }
      final page = bounds.origin + (travelled / paper + bias).round();
      final target = (page * bounds.stride).clamp(bounds.first, bounds.last);
      if (start == target) return null;
      return PacedReaderSimulation(
        ClampedSimulation(
          ScrollSpringSimulation(
            spring,
            start,
            target,
            velocity,
            tolerance: tolerance,
          ),
          xMin: math.min(start, target),
          xMax: math.max(start, target),
        ),
      );
    }
    final source = super.createBallisticSimulation(position, velocity);
    return source == null ? null : PacedReaderSimulation(source);
  }
}
