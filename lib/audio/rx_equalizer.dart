import 'dart:math' as math;
import 'dart:typed_data';

import '../config/app_config.dart';

/// 3-Band-Equalizer fuer den EMPFANG (nur was aus dem Lautsprecher kommt).
///
/// Bässe: Kuhschwanz unten bei 200 Hz, Mitten: Glocke bei 1 kHz,
/// Höhen: Kuhschwanz oben bei 2,5 kHz. Der Ton laeuft mit 8 kHz, echte
/// Hoehen gibt es deshalb nur bis knapp 4 kHz.
///
/// Steht alles auf 0 dB, bleibt der Ton unveraendert (Filter uebersprungen).
class RxEqualizer {
  RxEqualizer({this.sampleRate = AppConfig.audioRate});

  static const double minDb = -12;
  static const double maxDb = 12;
  static const double bassHz = 200;
  static const double midHz = 1000;
  static const double trebleHz = 2500;

  final int sampleRate;
  final _Biquad _bass = _Biquad();
  final _Biquad _mid = _Biquad();
  final _Biquad _treble = _Biquad();

  double _bassDb = 0;
  double _midDb = 0;
  double _trebleDb = 0;

  double get bassDb => _bassDb;
  double get midDb => _midDb;
  double get trebleDb => _trebleDb;

  bool get isFlat => _bassDb == 0 && _midDb == 0 && _trebleDb == 0;

  void setGains({
    required double bassDb,
    required double midDb,
    required double trebleDb,
  }) {
    double c(double v) => v.clamp(minDb, maxDb).toDouble();
    final b = c(bassDb), m = c(midDb), t = c(trebleDb);
    if (b != _bassDb) _bass.lowShelf(bassHz, b, sampleRate);
    if (m != _midDb) _mid.peaking(midHz, m, 0.9, sampleRate);
    if (t != _trebleDb) _treble.highShelf(trebleHz, t, sampleRate);
    _bassDb = b;
    _midDb = m;
    _trebleDb = t;
  }

  /// Filterspeicher leeren (neuer Sprecher, Kanalwechsel)
  void reset() {
    _bass.reset();
    _mid.reset();
    _treble.reset();
  }

  /// Bearbeitet die Abtastwerte (-1..1) an Ort und Stelle
  void process(Float64List samples) {
    if (isFlat) return;
    final useBass = _bassDb != 0;
    final useMid = _midDb != 0;
    final useTreble = _trebleDb != 0;
    for (var i = 0; i < samples.length; i++) {
      var x = samples[i];
      if (useBass) x = _bass.process(x);
      if (useMid) x = _mid.process(x);
      if (useTreble) x = _treble.process(x);
      samples[i] = x;
    }
  }
}

/// Biquad nach dem "Audio EQ Cookbook" (R. Bristow-Johnson),
/// transponierte Direktform II
class _Biquad {
  double _b0 = 1, _b1 = 0, _b2 = 0, _a1 = 0, _a2 = 0;
  double _z1 = 0, _z2 = 0;

  void reset() {
    _z1 = 0;
    _z2 = 0;
  }

  double process(double x) {
    final y = _b0 * x + _z1;
    _z1 = _b1 * x - _a1 * y + _z2;
    _z2 = _b2 * x - _a2 * y;
    return y;
  }

  void _set(double b0, double b1, double b2, double a0, double a1, double a2) {
    _b0 = b0 / a0;
    _b1 = b1 / a0;
    _b2 = b2 / a0;
    _a1 = a1 / a0;
    _a2 = a2 / a0;
  }

  void lowShelf(double hz, double db, int rate) {
    final a = math.pow(10, db / 40).toDouble();
    final w = 2 * math.pi * hz / rate;
    final cs = math.cos(w);
    final alpha = math.sin(w) / 2 * math.sqrt2; // Flankensteilheit S = 1
    final s = 2 * math.sqrt(a) * alpha;
    _set(
      a * ((a + 1) - (a - 1) * cs + s),
      2 * a * ((a - 1) - (a + 1) * cs),
      a * ((a + 1) - (a - 1) * cs - s),
      (a + 1) + (a - 1) * cs + s,
      -2 * ((a - 1) + (a + 1) * cs),
      (a + 1) + (a - 1) * cs - s,
    );
  }

  void highShelf(double hz, double db, int rate) {
    final a = math.pow(10, db / 40).toDouble();
    final w = 2 * math.pi * hz / rate;
    final cs = math.cos(w);
    final alpha = math.sin(w) / 2 * math.sqrt2;
    final s = 2 * math.sqrt(a) * alpha;
    _set(
      a * ((a + 1) + (a - 1) * cs + s),
      -2 * a * ((a - 1) + (a + 1) * cs),
      a * ((a + 1) + (a - 1) * cs - s),
      (a + 1) - (a - 1) * cs + s,
      2 * ((a - 1) - (a + 1) * cs),
      (a + 1) - (a - 1) * cs - s,
    );
  }

  void peaking(double hz, double db, double q, int rate) {
    final a = math.pow(10, db / 40).toDouble();
    final w = 2 * math.pi * hz / rate;
    final cs = math.cos(w);
    final alpha = math.sin(w) / (2 * q);
    _set(
      1 + alpha * a,
      -2 * cs,
      1 - alpha * a,
      1 + alpha / a,
      -2 * cs,
      1 - alpha / a,
    );
  }
}
