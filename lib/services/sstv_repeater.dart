import 'dart:typed_data';

import 'sstv_modem.dart';

/// Zuletzt empfangenes SSTV-Bild (PNG) und sein Modus (null = unbekannt)
typedef RepeaterImage = (Uint8List png, SstvMode? mode);

/// SSTV-Repeater: sendet das zuletzt empfangene Bild in festem Abstand
/// erneut aus. Standardmaessig aus; nach dem Einschalten erst nach einem
/// vollen Intervall. Ist noch kein Bild empfangen, wird nichts gesendet.
/// Ist der Kanal belegt (Senden/Empfang), wird gewartet, bis er frei ist.
class SstvRepeater {
  SstvRepeater({
    required this.isBusy,
    required this.lastImage,
    required this.send,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  /// Waehlbare Intervalle in Minuten
  static const List<int> intervalOptions = <int>[30, 60, 120];

  /// Nach einem Sendefehler erneut versuchen nach
  static const Duration retryAfterError = Duration(minutes: 1);

  final bool Function() isBusy;
  final RepeaterImage? Function() lastImage;
  final Future<void> Function(RepeaterImage image) send;
  final DateTime Function() _now;

  bool enabled = false;
  int intervalMinutes = 60;
  DateTime? nextDue;
  bool waiting = false;
  bool _sending = false;
  String status = 'Repeater aus';

  Duration get interval => Duration(minutes: intervalMinutes);

  void setEnabled(bool value) {
    enabled = value;
    waiting = false;
    if (value) {
      nextDue = _now().add(interval);
      status = 'Repeater an · nächste Aussendung ${_clock(nextDue!)}';
    } else {
      nextDue = null;
      status = 'Repeater aus';
    }
  }

  void setInterval(int minutes) {
    if (!intervalOptions.contains(minutes)) return;
    intervalMinutes = minutes;
    if (enabled) setEnabled(true);
  }

  /// Regelmaessig aufrufen (z. B. alle 15 s). true, wenn sich der Status
  /// geaendert hat.
  Future<bool> tick() async {
    final due = nextDue;
    if (!enabled || _sending || due == null || _now().isBefore(due)) {
      return false;
    }
    final image = lastImage();
    if (image == null) {
      nextDue = _now().add(interval);
      waiting = false;
      status =
          'Repeater: noch kein empfangenes Bild · nächster Versuch '
          '${_clock(nextDue!)}';
      return true;
    }
    if (isBusy()) {
      final changed = !waiting;
      waiting = true;
      status = 'Repeater: Kanal belegt, wartet bis frei';
      return changed;
    }
    waiting = false;
    _sending = true;
    try {
      await send(image);
      nextDue = _now().add(interval);
      status =
          'Repeater: Bild gesendet ${_clock(_now())} · nächste '
          '${_clock(nextDue!)}';
    } catch (error) {
      nextDue = _now().add(retryAfterError);
      status =
          'Repeater: Senden fehlgeschlagen, neuer Versuch ${_clock(nextDue!)}';
    } finally {
      _sending = false;
    }
    if (!enabled) {
      // Waehrend der Sendung ausgeschaltet
      nextDue = null;
      status = 'Repeater aus';
    }
    return true;
  }

  static String _clock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';
}
