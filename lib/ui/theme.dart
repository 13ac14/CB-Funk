import 'dart:math' as math;

import 'package:flutter/material.dart';

class CbColors {
  static const bgTop = Color(0xFF2A2C30);
  static const bgBottom = Color(0xFF16171A);
  static const metal = Color(0xFF3A3D43);
  static const metalDark = Color(0xFF26282C);
  static const displayBg = Color(0xFF07131C);
  static const displayBlue = Color(0xFF7CC8FF); // helles Blau
  static const displayDim = Color(0xFF16303F);
  static const meterRed = Color(0xFFFF6B6B);    // helles Rot
  static const knobMark = Color(0xFFE53935);    // roter Markierungsstrich
  static const silverLight = Color(0xFFE9ECEF);
  static const silverDark = Color(0xFF8E959C);
  static const text = Color(0xFFD7DADF);
  static const textDim = Color(0xFF8A8F98);
  static const accentRed = Color(0xFFFF5252);
  static const online = Color(0xFF4CD964);
}

ThemeData buildTheme() => ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      scaffoldBackgroundColor: CbColors.bgBottom,
      colorScheme: const ColorScheme.dark(
        primary: Color(0xFFB9A8FF),
        surface: Color(0xFF26282C),
      ),
    );

/// Farben des Hauptfensters unter Windows: gebuerstetes Anthrazit-Metall,
/// eisblaues Display, cremefarbene Beschriftung.
class CbMetal {
  static const backdropTop = Color(0xFF232B33);
  static const backdropBottom = Color(0xFF12171C);
  static const bodyTop = Color(0xFF50555A);
  static const body = Color(0xFF3C4044);
  static const bodyBottom = Color(0xFF2C2F32);
  static const panelTop = Color(0xFF42464A);
  static const panelBottom = Color(0xFF2E3134);
  static const edgeLight = Color(0xFF858B90);
  static const edgeDark = Color(0xFF131517);
  static const glassTop = Color(0xFF16262D);
  static const glassBottom = Color(0xFF0A1418);
  static const ice = Color(0xFFB4E9F8);
  static const iceDim = Color(0xFF1F3843);
  static const iceLabel = Color(0xFF93B4BF);
  static const cream = Color(0xFFFFE9C6);
  static const gold = Color(0xFFCDB58C);
  static const goldBright = Color(0xFFFFE0A3);
  static const green = Color(0xFF5CE59A);
  static const text = Color(0xFFE2E5E7);
  static const textDim = Color(0xFF9DA5AA);
}

/// Feine waagerechte Schleifspuren auf dem Gehaeuse (aendert sich nie)
class BrushedMetalPainter extends CustomPainter {
  const BrushedMetalPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final random = math.Random(7);
    final light = Paint()
      ..color = const Color(0x0BFFFFFF)
      ..strokeWidth = 1;
    final dark = Paint()
      ..color = const Color(0x12000000)
      ..strokeWidth = 1;
    for (var y = 1.0; y < size.height; y += 2) {
      for (var i = 0; i < 3; i++) {
        final x = random.nextDouble() * size.width;
        final length = size.width * (0.15 + 0.5 * random.nextDouble());
        canvas.drawLine(
          Offset(x - length / 2, y),
          Offset(x + length / 2, y),
          random.nextBool() ? light : dark,
        );
      }
    }
  }

  @override
  bool shouldRepaint(BrushedMetalPainter oldDelegate) => false;
}

/// Aufgesetzte Metallplatte mit Licht- und Schattenkante, auf Wunsch mit
/// Schrauben in den Ecken
class MetalPanelPainter extends CustomPainter {
  const MetalPanelPainter({this.radius = 10, this.screws = false});

  final double radius;
  final bool screws;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final outer = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    // Lichtkante unterhalb: die Platte liegt in einer Vertiefung
    canvas.drawRRect(
      outer.shift(const Offset(0, 1.2)),
      Paint()..color = const Color(0x40FFFFFF),
    );
    canvas.drawRRect(outer, Paint()..color = CbMetal.edgeDark);
    final plate = outer.deflate(1.8);
    canvas.drawRRect(
      plate,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [CbMetal.panelTop, CbMetal.panelBottom],
        ).createShader(rect),
    );
    canvas.drawRRect(
      plate.deflate(0.6),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x8CB4BCC2), Color(0x1AB4BCC2)],
        ).createShader(rect),
    );
    if (!screws) return;
    const inset = 13.0;
    for (final (i, c) in [
      const Offset(inset, inset),
      Offset(size.width - inset, inset),
      Offset(inset, size.height - inset),
      Offset(size.width - inset, size.height - inset),
    ].indexed) {
      _screw(canvas, c, 0.5 + i * 0.7);
    }
  }

  void _screw(Canvas canvas, Offset c, double turn) {
    const r = 5.0;
    final rect = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(c, r + 1.2, Paint()..color = const Color(0xFF17191B));
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF8B9196), Color(0xFF3B3F43)],
        ).createShader(rect),
    );
    final slot = Paint()
      ..color = const Color(0xFF1B1D1F)
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    for (final a in [turn, turn + math.pi / 2]) {
      final d = Offset(math.cos(a), math.sin(a)) * (r * 0.62);
      canvas.drawLine(c - d, c + d, slot);
    }
  }

  @override
  bool shouldRepaint(MetalPanelPainter oldDelegate) =>
      oldDelegate.radius != radius || oldDelegate.screws != screws;
}

/// Eingelassenes dunkles Glas mit Rahmen und schraeger Spiegelung
class GlassPainter extends CustomPainter {
  const GlassPainter({
    this.radius = 8,
    this.top = CbMetal.glassTop,
    this.bottom = CbMetal.glassBottom,
    this.reflection = true,
    this.innerLine = false,
  });

  final double radius;
  final Color top;
  final Color bottom;
  final bool reflection;

  /// Feine Linie innen rundum (Hauptdisplay)
  final bool innerLine;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final outer = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.drawRRect(
      outer.shift(const Offset(0, 1.2)),
      Paint()..color = const Color(0x45FFFFFF),
    );
    canvas.drawRRect(outer, Paint()..color = const Color(0xFF0B0D0F));
    final glass = outer.deflate(2.5);
    canvas.save();
    canvas.clipRRect(glass);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [top, bottom],
        ).createShader(rect),
    );
    // Schatten der oberen Kante auf dem Glas
    final shade = Rect.fromLTWH(0, 0, size.width, 12);
    canvas.drawRect(
      shade,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x99000000), Color(0x00000000)],
        ).createShader(shade),
    );
    if (reflection) {
      final edge = size.width * 0.46;
      canvas.drawPath(
        Path()
          ..moveTo(0, 0)
          ..lineTo(edge, 0)
          ..lineTo(edge - size.height * 0.62, size.height)
          ..lineTo(0, size.height)
          ..close(),
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Color(0x03FFFFFF), Color(0x12FFFFFF)],
          ).createShader(Rect.fromLTWH(0, 0, edge, size.height)),
      );
    }
    canvas.restore();
    if (innerLine) {
      canvas.drawRRect(
        outer.deflate(8),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..color = const Color(0x66588A9B),
      );
    }
  }

  @override
  bool shouldRepaint(GlassPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.top != top ||
      oldDelegate.bottom != bottom ||
      oldDelegate.reflection != reflection ||
      oldDelegate.innerLine != innerLine;
}
