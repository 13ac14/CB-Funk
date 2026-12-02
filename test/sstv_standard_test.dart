import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/services/sstv_modem.dart';

/// Prueft das gesendete SSTV-Audio gegen den SSTV-Standard (VIS-Kopf,
/// Zeilenlaengen, Sync-Lage, Robot-36-Trenner), damit externe Decoder
/// (MMSSTV, Robot36-App, QSSTV) das Bild erkennen.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const rate = SstvModem.sampleRate;
  const visMs = 910.0; // 300 + 10 + 300 + 30 + 7*30 + 30 + 30

  final expectedVis = <SstvMode, int>{
    SstvMode.martin1: 0xAC,
    SstvMode.scottie1: 0x3C,
    SstvMode.robot36: 0x88,
  };
  final lineMs = <SstvMode, double>{
    SstvMode.martin1: 446.446,
    SstvMode.scottie1: 428.22,
    SstvMode.robot36: 150.0,
  };

  final signals = <SstvMode, Int16List>{};
  setUpAll(() async {
    for (final mode in SstvMode.values) {
      final frames = await SstvModem.encodeImage(
        await _png(SstvModem.imageHeight(mode)),
        mode,
      ).toList();
      signals[mode] = Int16List.fromList([for (final f in frames) ...f]);
    }
  });

  for (final mode in SstvMode.values) {
    group(mode.label, () {
      test('VIS-Kopf nach Standard (${_hex(expectedVis[mode]!)})', () {
        final s = signals[mode]!;
        // Vorton, Pause, Vorton, Startbit
        expect(_freq(s, 0, 300), closeTo(1900, 15));
        expect(_freq(s, 300, 10), closeTo(1200, 40));
        expect(_freq(s, 310, 300), closeTo(1900, 15));
        expect(_freq(s, 610, 30), closeTo(1200, 15));
        // 7 Datenbits + Paritaet, niedrigstes Bit zuerst, 1100 Hz = 1
        var vis = 0;
        for (var bit = 0; bit < 8; bit++) {
          final f = _freq(s, 640 + bit * 30.0, 30);
          expect(
            (f - 1100).abs() < 20 || (f - 1300).abs() < 20,
            isTrue,
            reason: 'Bit $bit: $f Hz',
          );
          if ((f - 1100).abs() < 20) vis |= 1 << bit;
        }
        expect(_hex(vis), _hex(expectedVis[mode]!));
        // Gerade Paritaet ueber alle 8 Bits
        expect(_bitCount(vis).isEven, isTrue);
        // Stoppbit
        expect(_freq(s, 880, 30), closeTo(1200, 15));
      });

      test('Zeilenlänge ${lineMs[mode]} ms, Gesamtlänge exakt', () {
        final s = signals[mode]!;
        final height = SstvModem.imageHeight(mode);
        final startSyncMs = mode == SstvMode.scottie1 ? 9.0 : 0.0;
        final totalMs = visMs + startSyncMs + height * lineMs[mode]!;
        expect(s.length, closeTo(totalMs * rate / 1000, 2));
      });

      test('Sync-Impulse (1200 Hz) liegen an der Norm-Position', () {
        final s = signals[mode]!;
        final height = SstvModem.imageHeight(mode);
        final (syncOffsetMs, syncMs) = switch (mode) {
          SstvMode.martin1 => (0.0, 4.862),
          // Scottie: Sync nach Trenner, Gruen, Trenner, Blau
          SstvMode.scottie1 => (9.0 + 1.5 + 138.24 + 1.5 + 138.24, 9.0),
          SstvMode.robot36 => (0.0, 9.0),
        };
        for (final line in [0, 1, height ~/ 2, height - 1]) {
          final at = visMs + syncOffsetMs + line * lineMs[mode]!;
          expect(
            _freq(s, at + 0.4, syncMs - 0.8),
            closeTo(1200, 40),
            reason: 'Zeile $line',
          );
        }
        if (mode == SstvMode.scottie1) {
          // Einmaliger Start-Sync vor der ersten Zeile
          expect(_freq(s, visMs + 0.5, 8), closeTo(1200, 20));
        }
      });
    });
  }

  test('Robot 36: Trenner 1500/2300 Hz je Zeilenparität, Porch 1900 Hz', () {
    final s = signals[SstvMode.robot36]!;
    for (final line in [0, 1, 2, 3, 120, 239]) {
      final start = visMs + line * 150.0;
      final separator = _freq(s, start + 9 + 3 + 88 + 0.5, 3.5);
      expect(
        separator,
        closeTo(line.isEven ? 1500 : 2300, 30),
        reason: 'Trenner Zeile $line',
      );
      expect(
        _freq(s, start + 9 + 3 + 88 + 4.5 + 0.2, 1.1),
        closeTo(1900, 60),
        reason: 'Porch Zeile $line',
      );
    }
  });

  test('Robot 36: gerade Zeilen R-Y, ungerade B-Y', () async {
    // Rein rotes Bild: R-Y deutlich ueber, B-Y unter der Mitte (128)
    final pixels = Uint8List(320 * 240 * 4);
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] = 255;
      pixels[i + 3] = 255;
    }
    final frames = await SstvModem.encodeImage(
      await _pngFrom(pixels, 240),
      SstvMode.robot36,
    ).toList();
    final s = Int16List.fromList([for (final f in frames) ...f]);
    double chromaValue(int line) {
      final start = visMs + line * 150.0 + 9 + 3 + 88 + 4.5 + 1.5;
      return (_freq(s, start + 2, 40) - 1500) / 800 * 255;
    }

    // R-Y fuer Rot: 128 + 112,4 * 255 / 256 = 240
    expect(chromaValue(0), closeTo(240, 6));
    // B-Y fuer Rot: 128 - 37,9 * 255 / 256 = 90
    expect(chromaValue(1), closeTo(90, 6));
  });
}

String _hex(int v) => '0x${v.toRadixString(16).toUpperCase().padLeft(2, '0')}';

int _bitCount(int v) {
  var n = 0;
  for (var x = v; x != 0; x >>= 1) {
    n += x & 1;
  }
  return n;
}

/// Mittlere Frequenz im Bereich [startMs, startMs + lengthMs) per
/// x[k-1] + x[k+1] = 2 cos(w) x[k] (exakt fuer einen reinen Sinus).
double _freq(Int16List s, double startMs, double lengthMs) {
  final a = (startMs * SstvModem.sampleRate / 1000).ceil() + 1;
  final b = ((startMs + lengthMs) * SstvModem.sampleRate / 1000).floor() - 1;
  var num = 0.0;
  var den = 0.0;
  for (var k = a; k < b; k++) {
    final x = s[k].toDouble();
    num += x * (s[k - 1] + s[k + 1]);
    den += x * x;
  }
  final c = (num / (2 * den)).clamp(-1.0, 1.0);
  return math.acos(c) * SstvModem.sampleRate / (2 * math.pi);
}

Future<Uint8List> _png(int height) {
  final pixels = Uint8List(320 * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < 320; x++) {
      final o = (y * 320 + x) * 4;
      pixels[o] = x * 255 ~/ 319;
      pixels[o + 1] = 255 - x * 255 ~/ 319;
      pixels[o + 2] = y * 255 ~/ (height - 1);
      pixels[o + 3] = 255;
    }
  }
  return _pngFrom(pixels, height);
}

Future<Uint8List> _pngFrom(Uint8List pixels, int height) async {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    320,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  final image = await completer.future;
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}
