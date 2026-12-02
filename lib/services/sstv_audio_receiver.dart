import 'dart:math' as math;
import 'dart:typed_data';

import 'sstv_modem.dart';

/// SSTV-Empfang von einem Audioeingang (Soundkarte, Funkgeraet).
///
/// 1. Lauscht auf den VIS-Kopf (1900-Hz-Vorton, 1200-Hz-Startbit, 8 Bits)
///    und erkennt daraus den Modus.
/// 2. Gleicht Taktabweichungen zwischen sendender und empfangender
///    Soundkarte aus: Die Sync-Impulse jeder Zeile werden gesucht, daraus
///    Versatz und Taktverhaeltnis geschaetzt und der Strom auf das
///    Soll-Raster umgerechnet.
/// 3. Gibt den Strom ab Bildanfang an [onSamples] weiter (wie Netzempfang)
///    und meldet das Ende mit [onEnd].
class SstvAudioReceiver {
  SstvAudioReceiver({
    required this.onStart,
    required this.onSamples,
    required this.onEnd,
    this.onUnknownVis,
  });

  static const int _rate = SstvModem.sampleRate;
  static const int _block = 80; // 10 ms

  /// VIS erkannt: Modus der folgenden Sendung
  final void Function(SstvMode mode) onStart;

  /// Auf das Soll-Raster gebrachte Samples ab Bildanfang
  final void Function(Int16List samples) onSamples;

  /// Sendung vollstaendig weitergegeben
  final void Function() onEnd;

  /// VIS-Kopf erkannt, aber Modus unbekannt oder Paritaet falsch
  final void Function(int code)? onUnknownVis;

  // Rohdaten (absolute Sample-Positionen ab _base)
  final List<int> _raw = <int>[];
  int _base = 0;
  int get _end => _base + _raw.length;

  // VIS-Suche
  int _scan = 0;
  int _run1900 = 0;
  int _glitch = 0;
  int _run1200 = 0;
  int? _boundary;

  // Empfang
  SstvMode? _mode;
  double _start = 0; // Rohposition des Bildanfangs
  double _ratio = 1; // Rohsamples je Soll-Sample
  int _emitted = 0;
  int _total = 0;
  int _nextLine = 0;
  final List<(double, double)> _syncs = <(double, double)>[];

  /// Laeuft gerade ein Bild?
  SstvMode? get receivingMode => _mode;

  /// Geschaetzte Taktabweichung in ppm (nur waehrend eines Bildes)
  double get clockPpm => (_ratio - 1) * 1e6;

  void reset() {
    _raw.clear();
    _base = 0;
    _scan = 0;
    _resetSearch();
    _mode = null;
  }

  void _resetSearch() {
    _run1900 = 0;
    _glitch = 0;
    _run1200 = 0;
    _boundary = null;
  }

  void add(Int16List samples) {
    _raw.addAll(samples);
    if (_mode == null) {
      _searchVis();
    }
    if (_mode != null) {
      _track();
    }
    _trim();
  }

  /// Nicht mehr benoetigte Rohdaten verwerfen (2 s Vorgeschichte bleibt).
  void _trim() {
    var keepFrom = _end - 2 * _rate;
    if (_mode != null) {
      final needed = (_start + _emitted * _ratio).floor() - 2 * _rate;
      keepFrom = math.min(keepFrom, needed);
    } else if (_boundary != null) {
      keepFrom = math.min(keepFrom, _boundary! - 2 * _rate);
    }
    final drop = keepFrom - _base;
    if (drop > _rate) {
      _raw.removeRange(0, drop);
      _base += drop;
      _scan = math.max(_scan, _base);
    }
  }

  int _at(int absolute) {
    final i = absolute - _base;
    return i >= 0 && i < _raw.length ? _raw[i] : 0;
  }

  /// Anteil eines Tons an der Signalenergie (reiner Ton ~1, Rauschen klein)
  double _tone(int start, int length, double hz) {
    final w = 2 * math.pi * hz / _rate;
    final c = 2 * math.cos(w);
    var s1 = 0.0, s2 = 0.0, energy = 0.0;
    for (var k = start; k < start + length; k++) {
      final x = _at(k).toDouble();
      energy += x * x;
      final s0 = x + c * s1 - s2;
      s2 = s1;
      s1 = s0;
    }
    // Zu leise (unter ca. -58 dBFS): kein Signal
    if (energy < length * 40.0 * 40.0) return 0;
    final power = s1 * s1 + s2 * s2 - c * s1 * s2;
    return power * 2 / (length * energy);
  }

  // ---------------------------------------------------------------- VIS

  void _searchVis() {
    while (_mode == null) {
      final boundary = _boundary;
      if (boundary != null) {
        if (!_decodeVis(boundary)) return; // noch nicht genug Daten
        continue;
      }
      if (_scan + _block > _end) return;
      final start = _scan;
      _scan += _block;
      if (_tone(start, _block, 1900) > 0.5) {
        _run1900++;
        _glitch = 0;
        _run1200 = 0;
      } else if (_run1900 >= 20 && _tone(start, _block, 1200) > 0.5) {
        // Startbit (30 ms) nach mind. 200 ms Vorton; die 10-ms-Pause
        // zwischen den Vortoenen ist hoechstens ein Block lang
        _run1200++;
        if (_run1200 >= 2) {
          _boundary = _refineBoundary(start - _block);
          _run1900 = 0;
          _run1200 = 0;
        }
      } else if (_run1900 > 0 && _glitch < 1 && _run1200 == 0) {
        _glitch++; // einzelner Stoerblock im Vorton
      } else {
        _run1900 = 0;
        _glitch = 0;
        _run1200 = 0;
      }
    }
  }

  /// Genaue Lage des Uebergangs 1900 Hz -> 1200 Hz (Beginn Startbit)
  int _refineBoundary(int approx) {
    var best = approx;
    var bestScore = -1.0;
    for (var p = approx - _block; p <= approx + _block; p++) {
      final score = _tone(p - 40, 40, 1900) + _tone(p, 40, 1200);
      if (score > bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  /// Liest die 8 VIS-Bits. false = Daten fehlen noch.
  bool _decodeVis(int boundary) {
    const bitLength = 240; // 30 ms
    if (_end < boundary + bitLength * 10) return false;
    var code = 0;
    var ones = 0;
    for (var bit = 0; bit < 8; bit++) {
      final start = boundary + bitLength * (bit + 1) + 40;
      final one = _tone(start, 160, 1100) > _tone(start, 160, 1300);
      if (one) {
        code |= 1 << bit;
        ones++;
      }
    }
    _resetSearch();
    _scan = math.max(_scan, boundary + bitLength * 10);
    SstvMode? mode;
    for (final candidate in SstvMode.values) {
      if (candidate.visCode == (code & 0x7f)) mode = candidate;
    }
    if (mode == null || ones.isOdd) {
      onUnknownVis?.call(code);
      return true;
    }
    _begin(mode, boundary);
    return true;
  }

  // ------------------------------------------------------------ Empfang

  void _begin(SstvMode mode, int boundary) {
    _mode = mode;
    _start = (boundary - SstvModem.visStartBitSample(mode)).toDouble();
    _ratio = 1;
    _emitted = 0;
    _total = SstvModem.totalSamples(mode);
    _nextLine = 0;
    _syncs.clear();
    onStart(mode);
  }

  void _track() {
    final mode = _mode!;
    final height = SstvModem.imageHeight(mode);
    // Sync-Impulse der Zeilen messen, sobald sie vollstaendig da sind
    while (_nextLine < height) {
      final (syncStart, syncLength) = SstvModem.lineSync(mode, _nextLine);
      final nominalCenter = syncStart + syncLength / 2;
      final predicted = _start + nominalCenter * _ratio;
      final radius = syncLength + 60;
      if (predicted + radius + syncLength > _end) break;
      final window = (syncLength * 0.8).round();
      var best = -1.0;
      var bestPos = predicted;
      for (
        var q = (predicted - radius).round();
        q <= (predicted + radius).round();
        q++
      ) {
        final score = _tone(q - window ~/ 2, window, 1200);
        if (score > best) {
          best = score;
          bestPos = q.toDouble();
        }
      }
      if (best > 0.5 && (bestPos - predicted).abs() < radius - 2) {
        _syncs.add((nominalCenter, bestPos));
        _fit();
      }
      _nextLine++;
    }
    // Soll-Samples ausgeben bis zum naechsten noch nicht gemessenen Sync
    final limit = _nextLine >= height
        ? _total
        : math.min(_total, SstvModem.lineSync(mode, _nextLine).$1);
    final out = <int>[];
    while (_emitted < limit) {
      final x = _start + _emitted * _ratio;
      final i = x.floor();
      if (i + 1 >= _end) break;
      final f = x - i;
      out.add((_at(i) * (1 - f) + _at(i + 1) * f).round());
      _emitted++;
    }
    if (out.isNotEmpty) onSamples(Int16List.fromList(out));
    if (_emitted >= _total) {
      _mode = null;
      _scan = math.max(_scan, (_start + _total * _ratio).floor());
      onEnd();
    }
  }

  /// Versatz und Taktverhaeltnis aus den gemessenen Syncs (kleinste
  /// Quadrate). Solange erst ein kurzer Bildabschnitt (unter 2 s) gemessen
  /// ist, waere das Taktverhaeltnis zu ungenau: dann nur der Versatz.
  void _fit() {
    final n = _syncs.length;
    final span = _syncs.last.$1 - _syncs.first.$1;
    if (n < 4 || span < 2 * _rate) {
      var offset = 0.0;
      for (final (nominal, raw) in _syncs) {
        offset += raw - nominal * _ratio;
      }
      _start = offset / n;
      return;
    }
    var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0;
    for (final (x, y) in _syncs) {
      sx += x;
      sy += y;
      sxx += x * x;
      sxy += x * y;
    }
    final denominator = n * sxx - sx * sx;
    if (denominator.abs() < 1e-6) return;
    final ratio = (n * sxy - sx * sy) / denominator;
    if (ratio < 0.99 || ratio > 1.01) return; // unplausibel
    _ratio = ratio;
    _start = (sy - ratio * sx) / n;
  }
}
