/// Sprechpausen-Waechter fuer den Gateway-Betrieb.
///
/// Ueberwacht dauerhaft die Durchgaenge (Funk -> Netz und Netz -> Funk).
/// Folgen mehrere ohne echte Pause direkt aufeinander, wird eine kurze
/// Ansage faellig, damit angeschlossene Funkgeraete abfallen koennen und
/// nicht ueberhitzen. Das wiederholt sich, solange weiter ohne Pause
/// gesprochen wird - aber nie oefter als alle [announcementGap], nie
/// mitten in einen Durchgang und nie ohne neue Durchgaenge (keine
/// Endlosschleife: die Ansage selbst zaehlt nicht als Durchgang).
class GatewayPauseGuard {
  GatewayPauseGuard({
    DateTime Function()? clock,
    this.announcementGap = defaultAnnouncementGap,
    this.log,
  }) : _now = clock ?? DateTime.now;

  /// Kuerzere Pausen zwischen zwei Durchgaengen gelten als "ohne Pause"
  static const Duration minimumPause = Duration(seconds: 3);

  /// So viele Uebergaenge ohne Pause in Folge loesen die Ansage aus
  /// (2 = drei Durchgaenge direkt hintereinander)
  static const int backToBackLimit = 2;

  /// Mindestabstand zwischen zwei Ansagen
  static const Duration defaultAnnouncementGap = Duration(minutes: 2);

  /// Ansage erst, wenn der Kanal so lange frei ist
  static const Duration quietBeforeAnnouncement = Duration(milliseconds: 400);

  final DateTime Function() _now;

  /// Mindestabstand zwischen zwei Ansagen (fuer Tests verkuerzbar)
  Duration announcementGap;

  /// Debug-Ausgabe fuers Log
  void Function(String message)? log;

  bool _active = false;
  DateTime? _lastEnd;
  DateTime? _lastAnnouncement;
  int _streak = 0;
  bool _pending = false;
  bool _gapNoticeLogged = false;
  int _announcements = 0;

  /// Laeuft gerade ein Durchgang?
  bool get active => _active;

  /// Ansage vorgemerkt (wird gespielt, sobald der Kanal kurz frei ist)
  bool get pending => _pending;

  /// Durchgaenge ohne Pause in Folge (seit der letzten Ansage/Pause)
  int get streak => _streak;

  /// Anzahl gespielter Ansagen seit dem Start
  int get announcements => _announcements;

  /// Ein Durchgang beginnt.
  void start() {
    if (_active) return;
    _active = true;
    final now = _now();
    final lastEnd = _lastEnd;
    final gap = lastEnd == null ? null : now.difference(lastEnd);
    if (gap != null && gap < minimumPause) {
      _streak++;
    } else {
      _streak = 0;
    }
    log?.call(
      'Durchgang beginnt · Pause davor '
      '${gap == null ? '–' : '${(gap.inMilliseconds / 1000).toStringAsFixed(1)} s'}'
      ' · ohne Pause in Folge: $_streak',
    );
    if (_streak < backToBackLimit || _pending) return;
    final last = _lastAnnouncement;
    final sinceLast = last == null ? null : now.difference(last);
    if (sinceLast == null || sinceLast >= announcementGap) {
      _pending = true;
      _gapNoticeLogged = false;
      log?.call(
        'Sprechpausen fehlen: Ansage vorgemerkt (nach diesem Durchgang)',
      );
    } else if (!_gapNoticeLogged) {
      _gapNoticeLogged = true;
      final wait = announcementGap - sinceLast;
      log?.call(
        'Sprechpausen fehlen weiter: nächste Ansage frühestens in '
        '${wait.inSeconds} s (Mindestabstand)',
      );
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

  /// Die Ansage wurde gespielt. Fuer die naechste muessen wieder mehrere
  /// Durchgaenge ohne Pause folgen.
  void announced() {
    _pending = false;
    _streak = 0;
    _lastAnnouncement = _now();
    _announcements++;
    log?.call(
      'Ansage gespielt (Nr. $_announcements) · Überwachung läuft weiter, '
      'nächste frühestens in ${announcementGap.inSeconds} s',
    );
  }

  /// Zaehlung zuruecksetzen (Haken umgeschaltet, Kanal 24/25, Gateway aus).
  /// Der Mindestabstand zur letzten Ansage bleibt bestehen.
  void reset() {
    _active = false;
    _lastEnd = null;
    _streak = 0;
    _pending = false;
    _gapNoticeLogged = false;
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
