import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../theme.dart';
import 'baked_paint.dart';

/// Drehregler in Silber mit rotem Markierungsstrich.
/// Bedienung per Touch/Maus: Kreisen um die Mitte.
class Knob extends StatelessWidget {
  const Knob({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.size = 74,
    this.warmStyle = false,
    this.chromeStyle = false,
  });

  final String label;
  final double value; // 0..1
  final ValueChanged<double> onChanged;
  final bool enabled;
  final double size;
  final bool warmStyle;
  final bool chromeStyle;

  static const double _minAngle = -135 * math.pi / 180;
  static const double _maxAngle = 135 * math.pi / 180;

  void _update(Offset local) {
    final c = Offset(size / 2, size / 2);
    final d = local - c;
    if (d.distance < 4) return;
    var a = math.atan2(d.dx, -d.dy); // 0 = oben, im Uhrzeigersinn
    a = a.clamp(_minAngle, _maxAngle).toDouble();
    onChanged((a - _minAngle) / (_maxAngle - _minAngle));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Opacity(
          opacity: enabled ? 1 : 0.45,
          child: GestureDetector(
            onPanStart: enabled ? (d) => _update(d.localPosition) : null,
            onPanUpdate: enabled ? (d) => _update(d.localPosition) : null,
            onTapDown: enabled ? (d) => _update(d.localPosition) : null,
            child: SizedBox(
              width: size,
              height: size,
              child: chromeStyle && !warmStyle
                  ? BakedPaint(painter: _MetalKnobPainter(value))
                  : CustomPaint(painter: _KnobPainter(value, warmStyle)),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: enabled
                ? (warmStyle
                      ? const Color(0xFFFFD89B)
                      : chromeStyle
                      ? CbMetal.text
                      : CbColors.text)
                : CbColors.textDim,
          ),
        ),
      ],
    );
  }
}

class _KnobPainter extends CustomPainter {
  _KnobPainter(this.value, this.warmStyle);
  final double value;
  final bool warmStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;

    final tick = Paint()
      ..color = warmStyle ? const Color(0xFFC89A61) : CbColors.textDim
      ..strokeWidth = 1.2;
    for (var i = 0; i <= 10; i++) {
      final a = Knob._minAngle + (Knob._maxAngle - Knob._minAngle) * i / 10;
      final p1 = c + Offset(math.sin(a), -math.cos(a)) * (r * 0.92);
      final p2 = c + Offset(math.sin(a), -math.cos(a)) * (r * 1.0);
      canvas.drawLine(p1, p2, tick);
    }

    final kr = r * 0.78;
    canvas.drawCircle(
      c + const Offset(0, 2),
      kr,
      Paint()..color = Colors.black54,
    );
    canvas.drawCircle(
      c,
      kr,
      Paint()
        ..shader = SweepGradient(
          colors: warmStyle
              ? const [
                  Color(0xFFFFE8B0),
                  Color(0xFF9A6B35),
                  Color(0xFFFFD278),
                  Color(0xFF76502B),
                  Color(0xFFFFE8B0),
                ]
              : const [
                  CbColors.silverLight,
                  CbColors.silverDark,
                  CbColors.silverLight,
                  CbColors.silverDark,
                  CbColors.silverLight,
                ],
        ).createShader(Rect.fromCircle(center: c, radius: kr)),
    );
    canvas.drawCircle(
      c,
      kr * 0.82,
      Paint()
        ..shader = RadialGradient(
          colors: warmStyle
              ? const [Color(0xFFCEA86E), Color(0xFF805A31)]
              : const [Color(0xFFF4F6F8), Color(0xFFA7AEB5)],
        ).createShader(Rect.fromCircle(center: c, radius: kr)),
    );

    final a = Knob._minAngle + (Knob._maxAngle - Knob._minAngle) * value;
    final dir = Offset(math.sin(a), -math.cos(a));
    canvas.drawLine(
      c + dir * (kr * 0.25),
      c + dir * (kr * 0.92),
      Paint()
        ..color = warmStyle ? const Color(0xFF452718) : CbColors.knobMark
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_KnobPainter old) =>
      old.value != value || old.warmStyle != warmStyle;
}

/// Gedrehtes Aluminium mit feinem Skalenkranz (Hauptfenster unter Windows)
class _MetalKnobPainter extends CustomPainter {
  const _MetalKnobPainter(this.value);
  final double value;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;
    final kr = r * 0.74;

    // Skala: jeder dritte Strich ist laenger
    const ticks = 30;
    for (var i = 0; i <= ticks; i++) {
      final a = Knob._minAngle + (Knob._maxAngle - Knob._minAngle) * i / ticks;
      final dir = Offset(math.sin(a), -math.cos(a));
      final major = i % 3 == 0;
      canvas.drawLine(
        c + dir * (r * (major ? 0.87 : 0.90)),
        c + dir * (r * 0.99),
        Paint()
          ..color = major ? const Color(0xFFBEC5CA) : const Color(0xFF737A80)
          ..strokeWidth = major ? 1.4 : 0.9,
      );
    }

    // Schlagschatten und dunkle Fuge zum Gehaeuse
    canvas.drawCircle(
      c + Offset(0, r * 0.09),
      kr * 1.02,
      Paint()
        ..color = const Color(0xB0000000)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.08),
    );
    canvas.drawCircle(c, kr + 1.6, Paint()..color = const Color(0xFF15181A));

    // Flanke: oben Licht, unten Schatten
    final side = Rect.fromCircle(center: c, radius: kr);
    canvas.drawCircle(
      c,
      kr,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF6F8F9), Color(0xFF9AA1A6), Color(0xFF4B5156)],
          stops: [0, 0.5, 1],
        ).createShader(side),
    );

    // Plan gedrehte Flaeche: Lichtkegel laufen ueber die Rillen
    final faceRadius = kr * 0.86;
    final face = Rect.fromCircle(center: c, radius: faceRadius);
    canvas.drawCircle(
      c,
      faceRadius + 0.8,
      Paint()..color = const Color(0xFF5C6368),
    );
    canvas.drawCircle(
      c,
      faceRadius,
      Paint()
        ..shader = const SweepGradient(
          transform: GradientRotation(-0.55),
          colors: [
            Color(0xFFE9ECEE),
            Color(0xFFA4ABB0),
            Color(0xFF858D93),
            Color(0xFFB4BABF),
            Color(0xFFF4F6F7),
            Color(0xFFA9B0B5),
            Color(0xFF81898F),
            Color(0xFFAEB5BA),
            Color(0xFFE9ECEE),
          ],
        ).createShader(face),
    );
    final groove = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.5
      ..color = const Color(0x1F000000);
    for (var g = faceRadius * 0.12; g < faceRadius; g += 2.2) {
      canvas.drawCircle(c, g, groove);
    }
    canvas.drawCircle(
      c,
      faceRadius - 0.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xCCFFFFFF), Color(0x33000000)],
        ).createShader(face),
    );

    // Roter Markierungsstrich, eingelassen
    final a = Knob._minAngle + (Knob._maxAngle - Knob._minAngle) * value;
    final dir = Offset(math.sin(a), -math.cos(a));
    final start = c + dir * (kr * 0.36);
    final end = c + dir * (kr * 0.93);
    final width = (r * 0.055).clamp(2.2, 3.6).toDouble();
    canvas.drawLine(
      start,
      end,
      Paint()
        ..color = const Color(0x99303030)
        ..strokeWidth = width + 1.6
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawLine(
      start,
      end,
      Paint()
        ..color = const Color(0xFFD2232A)
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_MetalKnobPainter old) => old.value != value;
}
