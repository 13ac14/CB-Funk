/// Sprechpausen-Waechter fuer den Gateway-Betrieb.
///
/// Zaehlt Durchgaenge (Funk -> Netz und Netz -> Funk), die ohne echte Pause
/// direkt aufeinander folgen. Folgen mehrere so dicht hintereinander, wird
/// einmalig eine kurze Ansage faellig, damit angeschlossene Funkgeraete
/// abfallen koennen und nicht ueberhitzen. Danach ist fuer [cooldown] Ruhe.
class GatewayPauseGuard {
  GatewayPauseGuard({DateTime Function()? clock})
    : _now = clock ?? DateTime.now;

  /// Kuerzere Pausen zwischen zwei Durchgaengen gelten als "ohne Pause"
  static const Duration minimumPause = Duration(seconds: 3);

  /// So viele Uebergaenge ohne Pause in Folge loesen die Ansage aus
  /// (2 = drei Durchgaenge direkt hintereinander)
  static const int backToBackLimit = 2;

  /// Nach einer Ansage fruehestens wieder nach
  static const Duration cooldown = Duration(minutes: 10);

  /// Ansage erst, wenn der Kanal so lange frei ist
  static const Duration quietBeforeAnnouncement = Duration(milliseconds: 400);

  final DateTime Function() _now;

  bool _active = false;
  DateTime? _lastEnd;
  DateTime? _lastAnnouncement;
  int _streak = 0;
  bool _pending = false;

  /// Laeuft gerade ein Durchgang?
  bool get active => _active;

  /// Ansage vorgemerkt (wird gespielt, sobald der Kanal kurz frei ist)
  bool get pending => _pending;

  /// Ein Durchgang beginnt.
  void start() {
    if (_active) return;
    _active = true;
    final now = _now();
    final lastEnd = _lastEnd;
    if (lastEnd != null && now.difference(lastEnd) < minimumPause) {
      _streak++;
    } else {
      _streak = 0;
    }
    final last = _lastAnnouncement;
    if (_streak >= backToBackLimit &&
        (last == null || now.difference(last) >= cooldown)) {
      _pending = true;
    }
  }

  /// Ein Durchgang ist zu Ende.
  void end() {
    if (!_active) return;
    _active = false;
    _lastEnd = _now();
  }

  /// Jetzt ansagen? (vorgemerkt, kein Durchgang, Kanal kurz frei)
  bool get shouldAnnounce {
    final lastEnd = _lastEnd;
    return _pending &&
        !_active &&
        lastEnd != null &&
        _now().difference(lastEnd) >= quietBeforeAnnouncement;
  }

  /// Die Ansage wurde gespielt.
  void announced() {
    _pending = false;
    _streak = 0;
    _lastAnnouncement = _now();
  }

  void reset() {
    _active = false;
    _lastEnd = null;
    _streak = 0;
    _pending = false;
  }
}

/// Liest eine WAV-Datei (PCM, 16 Bit, mono, 8000 Hz). null bei anderem
/// Format.
List<int>? parseWavPcm16Mono8k(List<int> bytes) {
  int u16(int o) => bytes[o] | (bytes[o + 1] << 8);
  int u32(int o) => u16(o) | (u16(o + 2) << 16);
  String tag(int o) => String.fromCharCodes(bytes.sublist(o, o + 4));
  if (bytes.length < 44 || tag(0) != 'RIFF' || tag(8) != 'WAVE') return null;
  var offset = 12;
  var formatOk = false;
  while (offset + 8 <= bytes.length) {
    final id = tag(offset);
    final size = u32(offset + 4);
    final body = offset + 8;
    if (id == 'fmt ') {
      formatOk =
          u16(body) == 1 && // PCM
          u16(body + 2) == 1 && // mono
          u32(body + 4) == 8000 &&
          u16(body + 14) == 16;
    } else if (id == 'data') {
      if (!formatOk) return null;
      final end = (body + size).clamp(body, bytes.length);
      final samples = <int>[];
      for (var o = body; o + 1 < end; o += 2) {
        final v = u16(o);
        samples.add(v >= 0x8000 ? v - 0x10000 : v);
      }
      return samples;
    }
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  return null;
}
