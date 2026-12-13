import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Supported crisp vector icons drawn purely via `CustomPaint` without
/// depending on Material or Cupertino icon font assets.
enum IapGlyph {
  close,
  check,
  sparkle,
  lock,
  shield,
  warning,
}

/// Renders a crisp antialiased vector icon in pure `flutter/widgets.dart`.
class IapVectorIcon extends StatelessWidget {
  const IapVectorIcon(
    this.glyph, {
    super.key,
    this.size = 18,
    required this.color,
  });

  final IapGlyph glyph;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _IapGlyphPainter(glyph, color),
    );
  }
}

/// Minimal rotating arc spinner requiring zero Material/Cupertino widgets.
class IapLoadingSpinner extends StatefulWidget {
  const IapLoadingSpinner({
    super.key,
    this.size = 20,
    required this.color,
    this.strokeWidth = 2.4,
  });

  final double size;
  final Color color;
  final double strokeWidth;

  @override
  State<IapLoadingSpinner> createState() => _IapLoadingSpinnerState();
}

class _IapLoadingSpinnerState extends State<IapLoadingSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 850),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: _controller,
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _SpinnerPainter(widget.color, widget.strokeWidth),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  const _SpinnerPainter(this.color, this.strokeWidth);

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final trackPaint = Paint()
      ..color = color.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final arcPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final inset = rect.deflate(strokeWidth / 2);
    canvas.drawArc(inset, 0, math.pi * 2, false, trackPaint);
    canvas.drawArc(inset, -math.pi / 2, math.pi * 1.35, false, arcPaint);
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth;
}

class _IapGlyphPainter extends CustomPainter {
  const _IapGlyphPainter(this.glyph, this.color);

  final IapGlyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.115).clamp(1.6, 2.8)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    switch (glyph) {
      case IapGlyph.close:
        canvas.drawLine(
          Offset(w * 0.24, h * 0.24),
          Offset(w * 0.76, h * 0.76),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.76, h * 0.24),
          Offset(w * 0.24, h * 0.76),
          stroke,
        );

      case IapGlyph.check:
        final path = Path()
          ..moveTo(w * 0.20, h * 0.53)
          ..lineTo(w * 0.42, h * 0.74)
          ..lineTo(w * 0.80, h * 0.28);
        canvas.drawPath(path, stroke);

      case IapGlyph.sparkle:
        final fill = Paint()
          ..color = color
          ..style = PaintingStyle.fill;
        final cx = w * 0.5;
        final cy = h * 0.5;
        final r = w * 0.40;
        final inner = w * 0.12;
        final star = Path()
          ..moveTo(cx, cy - r)
          ..quadraticBezierTo(cx, cy, cx + r, cy)
          ..quadraticBezierTo(cx, cy, cx, cy + r)
          ..quadraticBezierTo(cx, cy, cx - r, cy)
          ..quadraticBezierTo(cx, cy, cx, cy - r)
          ..close();
        canvas.drawPath(star, fill);
        canvas.drawCircle(Offset(w * 0.82, h * 0.22), inner * 0.65, fill);

      case IapGlyph.lock:
        final shackle = Path()
          ..moveTo(w * 0.32, h * 0.44)
          ..lineTo(w * 0.32, h * 0.31)
          ..arcToPoint(
            Offset(w * 0.68, h * 0.31),
            radius: Radius.circular(w * 0.18),
          )
          ..lineTo(w * 0.68, h * 0.44);
        canvas.drawPath(shackle, stroke);
        final body = RRect.fromRectAndRadius(
          Rect.fromLTRB(w * 0.22, h * 0.44, w * 0.78, h * 0.84),
          Radius.circular(w * 0.12),
        );
        canvas.drawRRect(body, stroke);

      case IapGlyph.shield:
        final path = Path()
          ..moveTo(w * 0.50, h * 0.12)
          ..lineTo(w * 0.84, h * 0.26)
          ..lineTo(w * 0.84, h * 0.52)
          ..quadraticBezierTo(w * 0.84, h * 0.78, w * 0.50, h * 0.90)
          ..quadraticBezierTo(w * 0.16, h * 0.78, w * 0.16, h * 0.52)
          ..lineTo(w * 0.16, h * 0.26)
          ..close();
        canvas.drawPath(path, stroke);
        final check = Path()
          ..moveTo(w * 0.35, h * 0.52)
          ..lineTo(w * 0.46, h * 0.63)
          ..lineTo(w * 0.67, h * 0.39);
        canvas.drawPath(check, stroke);

      case IapGlyph.warning:
        final tri = Path()
          ..moveTo(w * 0.50, h * 0.15)
          ..lineTo(w * 0.88, h * 0.82)
          ..lineTo(w * 0.12, h * 0.82)
          ..close();
        canvas.drawPath(tri, stroke);
        canvas.drawLine(
          Offset(w * 0.50, h * 0.40),
          Offset(w * 0.50, h * 0.58),
          stroke,
        );
        canvas.drawCircle(
          Offset(w * 0.50, h * 0.70),
          (w * 0.055).clamp(1.0, 2.0),
          Paint()..color = color,
        );
    }
  }

  @override
  bool shouldRepaint(_IapGlyphPainter old) =>
      old.glyph != glyph || old.color != color;
}
