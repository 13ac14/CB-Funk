import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../platform/app_platform.dart';

/// Rahmen fuer die schwebenden Fenster (SSTV, Packet, Mesh) ueber dem
/// Funkgeraet: Titelleiste zum Verschieben, Schliessen-Knopf und - nur am PC
/// in Desktop-Ansicht - Groesse aendern (Rand/Ecke ziehen, Umschalter
/// Normal/Gross, Doppelklick auf die Titelleiste). Groesse und Position werden
/// je Fenster gespeichert.
///
/// Auf kleinen Zeichenflaechen (Handy-Vorschau, spaeter Mobil-Layout) bleibt
/// alles wie bisher: feste Groesse, nur verschiebbar, nichts gespeichert.
class OverlayWindow extends StatefulWidget {
  const OverlayWindow({
    super.key,
    required this.storageKey,
    required this.initial,
    required this.icon,
    required this.title,
    required this.closeTooltip,
    required this.onClose,
    required this.child,
    this.resizable,
  });

  /// Speicherplatz fuer Groesse/Position, z. B. 'winMesh'
  final String storageKey;

  /// Startposition und Normalgroesse (zugleich Mindestgroesse)
  final Rect initial;

  final IconData icon;
  final Widget title;
  final String closeTooltip;
  final VoidCallback onClose;
  final Widget child;

  /// null = automatisch (Windows und Desktop-Zeichenflaeche)
  final bool? resizable;

  /// Voreinstellung "Gross"
  static const Size largeSize = Size(900, 690);

  /// Zeichenflaeche ohne Groessenaenderung (bisheriges Verhalten)
  static const Size fixedCanvas = Size(1280, 720);

  /// Abstand zum Rand der Zeichenflaeche bei maximaler Groesse
  static const double margin = 6;

  /// Desktop-Ansicht: Windows und eine Zeichenflaeche im PC-Format
  static bool desktopLayout(Size canvas) =>
      Platform.isWindows && canvas.width >= 1000 && canvas.height >= 600;

  /// Gespeicherte Lage pruefen: nie kleiner als normal, nie groesser als die
  /// Zeichenflaeche, immer vollstaendig sichtbar.
  static Rect fit(Rect r, Size minSize, Size canvas) {
    double finite(double v, double fallback) => v.isFinite ? v : fallback;
    final maxW = math.max(minSize.width, canvas.width - 2 * margin);
    final maxH = math.max(minSize.height, canvas.height - 2 * margin);
    final w = finite(r.width, minSize.width).clamp(minSize.width, maxW);
    final h = finite(r.height, minSize.height).clamp(minSize.height, maxH);
    final x = finite(
      r.left,
      0,
    ).clamp(0.0, math.max(0.0, canvas.width - w)).toDouble();
    final y = finite(
      r.top,
      0,
    ).clamp(0.0, math.max(0.0, canvas.height - h)).toDouble();
    return Rect.fromLTWH(x, y, w, h);
  }

  @override
  State<OverlayWindow> createState() => _OverlayWindowState();
}

class _OverlayWindowState extends State<OverlayWindow> {
  /// Lage am PC (Desktop-Ansicht), gespeichert
  late Rect _rect = widget.initial;

  /// Lage ohne Groessenaenderung (bisheriges Verhalten, nicht gespeichert)
  late Offset _fixedPos = widget.initial.topLeft;
  bool _userChanged = false;

  Size get _minSize => widget.initial.size;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  bool _enabled(Size canvas) =>
      widget.resizable ?? OverlayWindow.desktopLayout(canvas);

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(widget.storageKey);
      if (raw == null || raw.isEmpty || !mounted || _userChanged) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      double v(String k) => (j[k] as num).toDouble();
      final stored = Rect.fromLTWH(v('x'), v('y'), v('w'), v('h'));
      if (!mounted || _userChanged) return;
      setState(() => _rect = stored);
    } catch (_) {
      // unlesbar: Vorgabe bleibt
    }
  }

  void _save(Rect r) {
    final data = jsonEncode({
      'x': r.left.roundToDouble(),
      'y': r.top.roundToDouble(),
      'w': r.width.roundToDouble(),
      'h': r.height.roundToDouble(),
    });
    unawaited(
      SharedPreferences.getInstance()
          .then((p) => p.setString(widget.storageKey, data))
          .catchError((Object _) => false),
    );
  }

  void _change(Rect next, Size canvas) {
    _userChanged = true;
    setState(() => _rect = OverlayWindow.fit(next, _minSize, canvas));
  }

  /// Aktuelle, gegen die Zeichenflaeche gepruefte Lage
  Rect _current(bool enabled, Size canvas) => enabled
      ? OverlayWindow.fit(_rect, _minSize, canvas)
      : OverlayWindow.fit(_fixedPos & _minSize, _minSize, canvas);

  bool _isLarge(Rect r) =>
      r.width > _minSize.width + 0.5 || r.height > _minSize.height + 0.5;

  void _toggleSize(Rect current, Size canvas) {
    final size = _isLarge(current) ? _minSize : OverlayWindow.largeSize;
    _change(
      Rect.fromLTWH(current.left, current.top, size.width, size.height),
      canvas,
    );
    _save(_rect);
  }

  @override
  Widget build(BuildContext context) {
    final mediaSize = MediaQuery.maybeSizeOf(context);
    final enabled = _enabled(mediaSize ?? OverlayWindow.fixedCanvas);
    // Ohne Groessenaenderung: bisheriges Verhalten (feste Groesse, 1280x720)
    final canvas = enabled
        ? (mediaSize ?? OverlayWindow.fixedCanvas)
        : OverlayWindow.fixedCanvas;
    final rect = _current(enabled, canvas);
    final large = enabled && _isLarge(rect);

    void move(DragUpdateDetails d) {
      final r = _current(enabled, canvas);
      final moved = OverlayWindow.fit(r.shift(d.delta), r.size, canvas);
      setState(() {
        if (enabled) {
          _userChanged = true;
          _rect = moved;
        } else {
          _fixedPos = moved.topLeft;
        }
      });
    }

    void resize(DragUpdateDetails d, {bool w = false, bool h = false}) {
      final r = _current(enabled, canvas);
      // Waechst nur bis zum Rand der Zeichenflaeche; das Fenster bleibt stehen
      _change(
        Rect.fromLTWH(
          r.left,
          r.top,
          math.min(r.width + (w ? d.delta.dx : 0), canvas.width - r.left),
          math.min(r.height + (h ? d.delta.dy : 0), canvas.height - r.top),
        ),
        canvas,
      );
    }

    void saveNow(DragEndDetails _) {
      if (enabled) _save(_rect);
    }

    final frame = Material(
      elevation: 22,
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF21150F),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFC18A53), width: 2),
          boxShadow: const [
            BoxShadow(
              color: Colors.black87,
              blurRadius: 18,
              offset: Offset(0, 7),
            ),
          ],
        ),
        child: Column(
          children: [
            _titleBar(
              enabled: enabled,
              large: large,
              onMove: move,
              onMoveEnd: saveNow,
              onToggle: () => _toggleSize(rect, canvas),
            ),
            Expanded(
              child: AppPlatform.android
                  ? _AndroidMinSize(child: widget.child)
                  : widget.child,
            ),
          ],
        ),
      ),
    );

    // Android: Fenster fuellen den ganzen Bildschirm (Hochformat)
    if (AppPlatform.android) {
      return Positioned.fill(child: SafeArea(child: frame));
    }

    return Positioned(
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
      child: !enabled
          ? frame
          : Stack(
              children: [
                Positioned.fill(child: frame),
                // rechter Rand
                Positioned(
                  right: 0,
                  top: 40,
                  bottom: 18,
                  width: 6,
                  child: _handle(
                    const ValueKey('overlay-resize-right'),
                    SystemMouseCursors.resizeLeftRight,
                    (d) => resize(d, w: true),
                    saveNow,
                  ),
                ),
                // unterer Rand
                Positioned(
                  left: 18,
                  right: 18,
                  bottom: 0,
                  height: 6,
                  child: _handle(
                    const ValueKey('overlay-resize-bottom'),
                    SystemMouseCursors.resizeUpDown,
                    (d) => resize(d, h: true),
                    saveNow,
                  ),
                ),
                // Ecke unten rechts
                Positioned(
                  right: 0,
                  bottom: 0,
                  width: 18,
                  height: 18,
                  child: _handle(
                    const ValueKey('overlay-resize-corner'),
                    SystemMouseCursors.resizeUpLeftDownRight,
                    (d) => resize(d, w: true, h: true),
                    saveNow,
                    child: const CustomPaint(painter: _GripPainter()),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _handle(
    Key key,
    MouseCursor cursor,
    GestureDragUpdateCallback onUpdate,
    GestureDragEndCallback onEnd, {
    Widget? child,
  }) => MouseRegion(
    cursor: cursor,
    child: GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPanUpdate: onUpdate,
      onPanEnd: onEnd,
      child: child ?? const SizedBox.expand(),
    ),
  );

  Widget _titleBar({
    required bool enabled,
    required bool large,
    required GestureDragUpdateCallback onMove,
    required GestureDragEndCallback onMoveEnd,
    required VoidCallback onToggle,
  }) => Container(
    height: 38,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    decoration: const BoxDecoration(
      color: Color(0xFF51301D),
      borderRadius: BorderRadius.vertical(top: Radius.circular(11)),
    ),
    child: Row(
      children: [
        Expanded(
          child: GestureDetector(
            key: const ValueKey('overlay-title'),
            behavior: HitTestBehavior.opaque,
            onPanUpdate: onMove,
            onPanEnd: onMoveEnd,
            onDoubleTap: enabled ? onToggle : null,
            child: Row(
              children: [
                Icon(widget.icon, color: const Color(0xFFFFD89B), size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: DefaultTextStyle.merge(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFFE4B7),
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.4,
                    ),
                    child: widget.title,
                  ),
                ),
                const SizedBox(height: 38),
                const Text(
                  'VERSCHIEBEN',
                  style: TextStyle(color: Color(0xFFCFB18A), fontSize: 8),
                ),
                const SizedBox(width: 6),
              ],
            ),
          ),
        ),
        if (enabled)
          IconButton(
            key: const ValueKey('overlay-size-toggle'),
            tooltip: large
                ? 'Normale Größe (Doppelklick auf die Titelleiste)'
                : 'Größer (Doppelklick auf die Titelleiste)',
            onPressed: onToggle,
            icon: Icon(
              large ? Icons.close_fullscreen : Icons.open_in_full,
              size: 15,
            ),
            color: const Color(0xFFFFD89B),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
          ),
        IconButton(
          tooltip: widget.closeTooltip,
          onPressed: widget.onClose,
          icon: const Icon(Icons.close, size: 17),
          color: const Color(0xFFFFD89B),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 26, height: 26),
        ),
      ],
    ),
  );
}

/// Drei kurze Schraeglinien als Griff unten rechts
class _GripPainter extends CustomPainter {
  const _GripPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFF9B7048)
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    for (final d in [5.0, 9.0, 13.0]) {
      canvas.drawLine(
        Offset(size.width - 3, size.height - 3 - d + 3),
        Offset(size.width - 3 - d + 3, size.height - 3),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Android: Die Fenster sind fuer PC-Breite gestaltet. Auf schmalen oder
/// niedrigen Bildschirmen (Hochformat, POC-Funkgeraete) wird der Inhalt in
/// Mindestgroesse gezeichnet und laesst sich verschieben statt abgeschnitten
/// zu werden.
class _AndroidMinSize extends StatelessWidget {
  const _AndroidMinSize({required this.child});

  static const double minWidth = 680;
  static const double minHeight = 440;

  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final width = math.max(c.maxWidth, minWidth);
      final height = math.max(c.maxHeight, minHeight);
      Widget content = SizedBox(width: width, height: height, child: child);
      if (height > c.maxHeight) {
        content = SingleChildScrollView(child: content);
      }
      if (width > c.maxWidth) {
        content = SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(height: c.maxHeight, child: content),
        );
      }
      return content;
    },
  );
}
