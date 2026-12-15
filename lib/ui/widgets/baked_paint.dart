import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Wie CustomPaint, zeichnet die Flaeche aber nur einmal in ein Bild und
/// zeigt danach dieses Bild. Die Grafikausgabe unter Windows rechnet sonst
/// jeden Strich und jedes Leuchten bei jedem Bild neu, solange das Spektrum
/// laeuft. Neu gezeichnet wird nur, wenn sich Inhalt, Groesse oder
/// Fenstermassstab aendern.
class BakedPaint extends SingleChildRenderObjectWidget {
  const BakedPaint({
    super.key,
    required this.painter,
    this.bleed = 4,
    super.child,
  });

  final CustomPainter painter;

  /// Rand fuer Schatten und Leuchten ausserhalb der eigenen Flaeche
  final double bleed;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBakedPaint(painter, bleed, View.of(context));

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {
    (renderObject as _RenderBakedPaint)
      ..painter = painter
      ..bleed = bleed
      ..view = View.of(context);
  }
}

class _RenderBakedPaint extends RenderProxyBox with WidgetsBindingObserver {
  _RenderBakedPaint(this._painter, this._bleed, this.view);

  ui.FlutterView view;
  ui.Image? _image;
  Size _imageFor = Size.zero;
  double _scale = 0;
  Offset _fraction = Offset.zero;

  CustomPainter _painter;
  set painter(CustomPainter value) {
    final old = _painter;
    _painter = value;
    if (value.runtimeType != old.runtimeType || value.shouldRepaint(old)) {
      _drop();
      markNeedsPaint();
    }
  }

  double _bleed;
  set bleed(double value) {
    if (value == _bleed) return;
    _bleed = value;
    _drop();
    markNeedsPaint();
  }

  void _drop() {
    _image?.dispose();
    _image = null;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void detach() {
    WidgetsBinding.instance.removeObserver(this);
    _drop();
    super.detach();
  }

  @override
  void dispose() {
    _drop();
    super.dispose();
  }

  /// Fenstergroesse oder Bildschirm-Skalierung geaendert
  @override
  void didChangeMetrics() => markNeedsPaint();

  @override
  Size computeSizeForNoChild(BoxConstraints constraints) => constraints.biggest;

  // Wie CustomPaint: die ganze Flaeche nimmt Maus und Finger an
  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!size.isEmpty) _paintImage(context.canvas, offset);
    super.paint(context, offset);
  }

  void _paintImage(Canvas canvas, Offset offset) {
    final transform = getTransformTo(null);
    final dpr = view.devicePixelRatio;
    final scale = transform.getMaxScaleOnAxis() * dpr;
    if (!scale.isFinite || scale <= 0) return;
    // Auf ganze Bildschirmpunkte ausrichten, sonst wirken Linien unscharf
    final corner =
        MatrixUtils.transformPoint(transform, Offset(-_bleed, -_bleed)) * dpr;
    final fraction = Offset(
      corner.dx - corner.dx.floorToDouble(),
      corner.dy - corner.dy.floorToDouble(),
    );
    if (_image == null ||
        _imageFor != size ||
        (_scale - scale).abs() > 0.0005 ||
        (_fraction - fraction).distance > 0.02) {
      _drop();
      _imageFor = size;
      _scale = scale;
      _fraction = fraction;
      final recorder = ui.PictureRecorder();
      final target = Canvas(recorder)
        ..translate(fraction.dx, fraction.dy)
        ..scale(scale)
        ..translate(_bleed, _bleed);
      _painter.paint(target, size);
      final picture = recorder.endRecording();
      _image = picture.toImageSync(
        ((size.width + 2 * _bleed) * scale + fraction.dx).ceil(),
        ((size.height + 2 * _bleed) * scale + fraction.dy).ceil(),
      );
      picture.dispose();
    }
    final image = _image!;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      (offset - Offset(_bleed, _bleed) - _fraction / _scale) &
          Size(image.width / _scale, image.height / _scale),
      Paint()..filterQuality = FilterQuality.low,
    );
  }
}

/// Text mit Leuchten dahinter. Nur das Leuchten liegt als fertiges Bild
/// darunter; der Text selbst bleibt ein normaler, scharfer Text.
class GlowText extends StatelessWidget {
  const GlowText(
    this.text, {
    super.key,
    required this.style,
    this.glow,
    this.maxLines,
    this.softWrap,
    this.overflow,
  });

  final String text;
  final TextStyle style;

  /// null = kein Leuchten
  final Shadow? glow;
  final int? maxLines;
  final bool? softWrap;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    final label = Text(
      text,
      maxLines: maxLines,
      softWrap: softWrap,
      overflow: overflow,
      style: style,
    );
    final glow = this.glow;
    if (glow == null) return label;
    return BakedPaint(
      bleed: glow.blurRadius * 2,
      painter: _GlowPainter(
        text,
        DefaultTextStyle.of(context).style.merge(style),
        glow,
        MediaQuery.textScalerOf(context),
      ),
      child: label,
    );
  }
}

class _GlowPainter extends CustomPainter {
  const _GlowPainter(this.text, this.style, this.glow, this.scaler);

  final String text;
  final TextStyle style;
  final Shadow glow;
  final TextScaler scaler;

  @override
  void paint(Canvas canvas, Size size) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: style.copyWith(color: const Color(0x00000000), shadows: [glow]),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    painter.paint(canvas, Offset.zero);
    painter.dispose();
  }

  @override
  bool shouldRepaint(_GlowPainter old) =>
      old.text != text ||
      old.style != style ||
      old.glow != glow ||
      old.scaler != scaler;
}
