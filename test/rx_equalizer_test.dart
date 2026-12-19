import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cb_funk/audio/rx_equalizer.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pegelaenderung in dB fuer einen Sinus der Frequenz [hz]
double _gainDb(RxEqualizer eq, double hz) {
  const rate = 8000;
  const n = rate; // 1 s
  final s = Float64List(n);
  for (var i = 0; i < n; i++) {
    s[i] = 0.25 * math.sin(2 * math.pi * hz * i / rate);
  }
  eq.reset();
  // in 20-ms-Bloecken wie in der Audio-Engine
  for (var o = 0; o < n; o += 160) {
    eq.process(Float64List.sublistView(s, o, o + 160));
  }
  // Einschwingen ueberspringen
  var peak = 0.0;
  for (var i = n ~/ 2; i < n; i++) {
    peak = math.max(peak, s[i].abs());
  }
  return 20 * math.log(peak / 0.25) / math.ln10;
}

void main() {
  test('neutral: Ton bleibt bitgenau unverändert', () {
    final eq = RxEqualizer();
    expect(eq.isFlat, isTrue);
    final s = Float64List.fromList([0.1, -0.5, 0.9, 0.0, -1.0]);
    final copy = Float64List.fromList(s);
    eq.process(s);
    expect(s, copy);
    // auch nach Hin- und Zurückstellen
    eq.setGains(bassDb: 6, midDb: -3, trebleDb: 4);
    eq.setGains(bassDb: 0, midDb: 0, trebleDb: 0);
    expect(eq.isFlat, isTrue);
    eq.process(s);
    expect(s, copy);
  });

  test('Bässe heben tiefe Töne, lassen Höhen fast in Ruhe', () {
    final eq = RxEqualizer()..setGains(bassDb: 12, midDb: 0, trebleDb: 0);
    expect(_gainDb(eq, 80), closeTo(12, 1.0));
    expect(_gainDb(eq, 3000).abs(), lessThan(1.0));
  });

  test('Mitten wirken um 1 kHz', () {
    final eq = RxEqualizer()..setGains(bassDb: 0, midDb: -12, trebleDb: 0);
    expect(_gainDb(eq, 1000), closeTo(-12, 0.5));
    expect(_gainDb(eq, 100).abs(), lessThan(1.5));
  });

  test('Höhen heben 3,5 kHz, lassen Bässe fast in Ruhe', () {
    final eq = RxEqualizer()..setGains(bassDb: 0, midDb: 0, trebleDb: 12);
    expect(_gainDb(eq, 3500), closeTo(12, 1.5));
    expect(_gainDb(eq, 100).abs(), lessThan(1.0));
  });

  test('Werte werden auf ±12 dB begrenzt', () {
    final eq = RxEqualizer()..setGains(bassDb: 40, midDb: -40, trebleDb: 3);
    expect(eq.bassDb, 12);
    expect(eq.midDb, -12);
    expect(eq.trebleDb, 3);
  });
}
