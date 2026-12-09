import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/main.dart' show DesktopCanvas;
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/sdr/cb_rf_channels.dart';
import 'package:cb_funk/services/sdr/sdr_devices.dart';
import 'package:cb_funk/services/sdr/sdr_driver_setup.dart';
import 'package:cb_funk/services/sdr/sdr_dsp.dart';
import 'package:cb_funk/services/sdr/sdr_service.dart';
import 'package:cb_funk/services/sdr/sdr_worker.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/sdr_overlay.dart';
import 'package:cb_funk/ui/theme.dart';
import 'package:cb_funk/ui/widgets/lcd_display.dart' show SMeter;

const int _fs = CbReceiverDsp.defaultInputRate;
const int _fc = CbReceiverDsp.defaultCenterHz;

/// Ein Signal im Band (komplexe Huellkurve relativ zur Traegerfrequenz)
class _Signal {
  _Signal(this.hz, this.envelope);
  final double hz;

  /// (t) -> (Realteil, Imaginaerteil) der Huellkurve
  final (double, double) Function(double t) envelope;
}

_Signal _am(
  double hz, {
  double tone = 1000,
  double depth = 0.5,
  double a = 0.25,
}) =>
    _Signal(hz, (t) => (a * (1 + depth * math.sin(2 * math.pi * tone * t)), 0));

_Signal _fm(
  double hz, {
  double tone = 1000,
  double dev = 2000,
  double a = 0.25,
}) => _Signal(hz, (t) {
  final phase = dev / tone * -math.cos(2 * math.pi * tone * t);
  return (a * math.cos(phase), a * math.sin(phase));
});

_Signal _carrier(double hz, {double a = 0.25}) => _Signal(hz, (t) => (a, 0));

/// 8-Bit-IQ wie vom RTL-SDR (1,92 MS/s), mit etwas Rauschen
Uint8List _iq(
  List<_Signal> signals, {
  double seconds = 0.5,
  double noise = 0.01,
  double dcI = 0,
  double dcQ = 0,
  int seed = 1,
}) {
  final n = (seconds * _fs).round();
  final out = Uint8List(2 * n);
  final rnd = math.Random(seed);
  for (var k = 0; k < n; k++) {
    final t = k / _fs;
    var re = dcI + (rnd.nextDouble() - 0.5) * 2 * noise;
    var im = dcQ + (rnd.nextDouble() - 0.5) * 2 * noise;
    for (final s in signals) {
      final (er, ei) = s.envelope(t);
      final w = 2 * math.pi * (s.hz - _fc) * t;
      final c = math.cos(w), sn = math.sin(w);
      re += er * c - ei * sn;
      im += er * sn + ei * c;
    }
    out[2 * k] = (re * 128 + 127.4).round().clamp(0, 255);
    out[2 * k + 1] = (im * 128 + 127.4).round().clamp(0, 255);
  }
  return out;
}

/// Audio in Bloecken wie vom Stick (64 KiB)
Float32List _run(CbReceiverDsp dsp, Uint8List iq) {
  final parts = <Float32List>[];
  for (var o = 0; o < iq.length; o += 65536) {
    parts.add(
      dsp.process(Uint8List.sublistView(iq, o, math.min(o + 65536, iq.length))),
    );
  }
  final total = parts.fold<int>(0, (s, p) => s + p.length);
  final all = Float32List(total);
  var i = 0;
  for (final p in parts) {
    all.setAll(i, p);
    i += p.length;
  }
  return all;
}

/// Leistung eines Tons (Goertzel) im eingeschwungenen Teil
double _tone(Float32List a, double hz, {int skip = 7200}) {
  final w = 2 * math.pi * hz / CbReceiverDsp.audioRate;
  final coeff = 2 * math.cos(w);
  var s1 = 0.0, s2 = 0.0;
  var n = 0;
  for (var i = skip; i < a.length; i++) {
    final s = a[i] + coeff * s1 - s2;
    s2 = s1;
    s1 = s;
    n++;
  }
  return (s1 * s1 + s2 * s2 - coeff * s1 * s2) / (n * n) * 4;
}

double _power(Float32List a, {int skip = 7200}) {
  var p = 0.0;
  for (var i = skip; i < a.length; i++) {
    p += a[i] * a[i];
  }
  return p / (a.length - skip);
}

double _db(double ratio) => 10 * math.log(ratio) / math.ln10;

/// Klirr + Rauschen (THD+N) in dB: Ton bei [hz] per Ausgleichsrechnung
/// abziehen, Rest im Verhaeltnis zum Ton
double _thdn(Float32List x, double hz, {int skip = 9600}) {
  var mean = 0.0;
  for (var i = skip; i < x.length; i++) {
    mean += x[i];
  }
  mean /= x.length - skip;
  var ss = 0.0, sc = 0.0, cc = 0.0, xs = 0.0, xc = 0.0;
  for (var i = skip; i < x.length; i++) {
    final w = 2 * math.pi * hz * i / CbReceiverDsp.audioRate;
    final sn = math.sin(w), c = math.cos(w);
    ss += sn * sn;
    cc += c * c;
    sc += sn * c;
    xs += (x[i] - mean) * sn;
    xc += (x[i] - mean) * c;
  }
  final det = ss * cc - sc * sc;
  final a = (xs * cc - xc * sc) / det, b = (xc * ss - xs * sc) / det;
  var tone = 0.0, rest = 0.0;
  for (var i = skip; i < x.length; i++) {
    final w = 2 * math.pi * hz * i / CbReceiverDsp.audioRate;
    final t = a * math.sin(w) + b * math.cos(w);
    tone += t * t;
    final r = x[i] - mean - t;
    rest += r * r;
  }
  return _db(rest / tone);
}

/// Anteil der Abtastwerte am Anschlag (+-1) - hoerbares Knacken/Kratzen
double _clipped(Float32List x, int from, int to) {
  var n = 0;
  for (var i = from; i < to; i++) {
    if (x[i].abs() >= 0.999) n++;
  }
  return n / (to - from);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    // Mikrofon-Plugin gibt es in der Testumgebung nicht
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
  });

  group('Kanaltabelle (HF)', () {
    test('80 Kanäle, 41-80 lückenlos 26,565-26,955 MHz', () {
      expect(CbRfChannels.hz(1), 26965000);
      expect(CbRfChannels.hz(4), 27005000);
      expect(CbRfChannels.hz(9), 27065000);
      expect(CbRfChannels.hz(19), 27185000);
      expect(CbRfChannels.hz(23), 27255000);
      expect(CbRfChannels.hz(24), 27235000);
      expect(CbRfChannels.hz(25), 27245000);
      expect(CbRfChannels.hz(40), 27405000);
      expect(CbRfChannels.hz(41), 26565000);
      expect(CbRfChannels.hz(44), 26595000);
      expect(CbRfChannels.hz(80), 26955000);
      final all = [for (var c = 1; c <= 80; c++) CbRfChannels.hz(c)];
      expect(all.toSet().length, 80);
      expect(all.every((f) => f >= 26565000 && f <= 27405000), isTrue);
      final sorted = CbRfChannels.byFrequency;
      expect(sorted.first, 41);
      expect(sorted.last, 40);
      expect(CbRfChannels.label(19), '27,185 MHz');
      expect(CbRfChannels.label(41), '26,565 MHz');
    });

    test('Nur Kanal 1-80', () {
      expect(() => CbRfChannels.hz(0), throwsArgumentError);
      expect(() => CbRfChannels.hz(81), throwsArgumentError);
      expect(CbRfChannels.amSsbAllowed(40), isTrue);
      expect(CbRfChannels.amSsbAllowed(41), isFalse);
    });

    test('Mittenfrequenz liegt auf keinem Kanal (Gleichanteil-Rest)', () {
      for (var c = 1; c <= 80; c++) {
        expect(
          (CbRfChannels.hz(c) - _fc).abs(),
          greaterThanOrEqualTo(10000),
          reason: 'Kanal $c',
        );
      }
    });
  });

  test('FFT: Ton landet im richtigen Bin', () {
    final fft = Fft(64);
    final re = Float64List(64), im = Float64List(64);
    for (var i = 0; i < 64; i++) {
      re[i] = math.cos(2 * math.pi * 5 * i / 64);
      im[i] = math.sin(2 * math.pi * 5 * i / 64);
    }
    fft.transform(re, im);
    var best = 0;
    for (var i = 0; i < 64; i++) {
      if (re[i] * re[i] + im[i] * im[i] >
          re[best] * re[best] + im[best] * im[best]) {
        best = i;
      }
    }
    expect(best, 5);
  });

  group('Demodulation', () {
    test('AM auf Kanal 19: 1-kHz-Ton', () {
      final dsp = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.am;
      final audio = _run(dsp, _iq([_am(27185000)]));
      expect(audio.length, closeTo(24000, 50));
      final tone = _tone(audio, 1000);
      expect(tone / _power(audio), greaterThan(0.7));
      expect(math.sqrt(tone), greaterThan(0.1));
    });

    test('FM auf Kanal 9 (2 kHz Hub): 1-kHz-Ton', () {
      final dsp = CbReceiverDsp()
        ..channel = 9
        ..mode = SdrDemod.fm;
      final audio = _run(dsp, _iq([_fm(27065000)]));
      final tone = _tone(audio, 1000);
      expect(tone / _power(audio), greaterThan(0.7));
      expect(math.sqrt(tone), greaterThan(0.2));
    });

    test('FM auf Kanal 41 (unterster Kanal)', () {
      final dsp = CbReceiverDsp()
        ..channel = 41
        ..mode = SdrDemod.fm;
      final audio = _run(dsp, _iq([_fm(26565000, tone: 700)]));
      expect(_tone(audio, 700) / _power(audio), greaterThan(0.7));
    });

    test('USB und LSB: richtiges Seitenband, das andere unterdrückt', () {
      final usbTone = _carrier(27185000 + 1000, a: 0.2);
      final lsbTone = _carrier(27185000 - 1000, a: 0.2);
      double heard(SdrDemod mode, _Signal s) {
        final dsp = CbReceiverDsp()
          ..channel = 19
          ..mode = mode;
        return _tone(_run(dsp, _iq([s], noise: 0.002)), 1000);
      }

      final usbOk = heard(SdrDemod.usb, usbTone);
      final usbWrong = heard(SdrDemod.usb, lsbTone);
      final lsbOk = heard(SdrDemod.lsb, lsbTone);
      final lsbWrong = heard(SdrDemod.lsb, usbTone);
      expect(math.sqrt(usbOk), greaterThan(0.1));
      expect(math.sqrt(lsbOk), greaterThan(0.1));
      expect(_db(usbOk / usbWrong), greaterThan(30));
      expect(_db(lsbOk / lsbWrong), greaterThan(30));
    });

    test('Clarifier verschiebt die Tonhöhe (USB, +200 Hz -> 800 Hz)', () {
      final dsp = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.usb
        ..clarifierHz = 200;
      final audio = _run(
        dsp,
        _iq([_carrier(27185000 + 1000, a: 0.2)], noise: 0.002),
      );
      expect(_tone(audio, 800), greaterThan(_tone(audio, 1000) * 100));
    });

    test('Klirrarm: AM (auch übermoduliert, mit Ablage), FM, USB, LSB', () {
      const f = 27185000.0;
      double thd(SdrDemod mode, _Signal s, {double tone = 1000}) {
        final dsp = CbReceiverDsp()
          ..channel = 19
          ..mode = mode;
        return _thdn(_run(dsp, _iq([s], seconds: 1.0)), tone);
      }

      expect(thd(SdrDemod.am, _am(f, depth: 0.8, a: 0.2)), lessThan(-40));
      // 120 % Modulation: Synchrondetektor statt Huellkurve (vorher -21 dB)
      expect(thd(SdrDemod.am, _am(f, depth: 1.2, a: 0.2)), lessThan(-35));
      // 1,5 kHz neben der Kanalmitte: AFC holt den Sender in die Mitte
      expect(
        thd(SdrDemod.am, _am(f + 1500, depth: 0.8, a: 0.2)),
        lessThan(-40),
      );
      expect(thd(SdrDemod.fm, _fm(f)), lessThan(-40));
      // vorher -19,5 dB (Filter schnitt die Seitenlinien ab)
      expect(thd(SdrDemod.fm, _fm(f - 1500)), lessThan(-38));
      expect(thd(SdrDemod.usb, _carrier(f + 1000, a: 0.2)), lessThan(-45));
      expect(thd(SdrDemod.lsb, _carrier(f - 1000, a: 0.2)), lessThan(-45));
      expect(
        thd(SdrDemod.usb, _carrier(f + 2700, a: 0.2), tone: 2700),
        lessThan(-45),
      );
    });

    test('AFC zieht FM/AM-Ablage nach, bei SSB nicht', () {
      const f = 27185000.0;
      final fm = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.fm;
      _run(fm, _iq([_fm(f + 900)], seconds: 0.8));
      expect(fm.afcHz, closeTo(900, 60));
      final am = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.am;
      _run(am, _iq([_am(f - 1200, depth: 0.8, a: 0.2)], seconds: 0.8));
      expect(am.afcHz, closeTo(-1200, 60));
      expect(am.amLocked, isTrue);
      final usb = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.usb;
      _run(usb, _iq([_carrier(f + 900, a: 0.2)], seconds: 0.3));
      expect(usb.afcHz, 0);
      // Kanalwechsel setzt die Nachregelung zurueck
      fm.channel = 20;
      expect(fm.afcHz, 0);
    });

    test('Betriebsartwechsel im laufenden Empfang: kein Kratzen', () {
      const f = 27185000.0;
      final iq = _iq([_am(f, depth: 0.8, a: 0.2)], seconds: 1.6);
      final dsp = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.fm;
      Float32List part(double from, double to) => _run(
        dsp,
        Uint8List.sublistView(
          iq,
          (from * _fs).round() * 2,
          (to * _fs).round() * 2,
        ),
      );

      part(0, 0.3);
      dsp.mode = SdrDemod.am;
      final am = part(0.3, 0.9);
      // direkt nach dem Umschalten nichts am Anschlag, danach sauberes AM
      expect(_clipped(am, 0, 4800), 0);
      expect(_thdn(am, 1000, skip: 9600), lessThan(-40));
      dsp.mode = SdrDemod.usb;
      final usb = part(0.9, 1.2);
      expect(_clipped(usb, 0, usb.length), lessThan(0.002));
      dsp.mode = SdrDemod.am;
      final back = part(1.2, 1.6);
      expect(_clipped(back, 0, back.length), 0);
      expect(_thdn(back, 1000, skip: 9600), lessThan(-40));
    });

    test('Nachbarkanal (Kanal 18): getrennt, öffnet den Squelch nicht', () {
      final iq = _iq([_fm(27175000)]);
      double toneOn(int channel, {double squelch = 0}) {
        final dsp = CbReceiverDsp()
          ..channel = channel
          ..mode = SdrDemod.fm
          ..squelchDb = squelch;
        return _tone(_run(dsp, iq), 1000);
      }

      // ohne Squelch: mindestens 20 dB Trennung
      expect(_db(toneOn(18) / toneOn(19)), greaterThan(20));
      // mit Squelch (Regler-Standard ca. 11 dB): Kanal 19 bleibt stumm
      final dsp = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.fm
        ..squelchDb = SdrService.squelchDbFor(0.3);
      SdrLevels? last;
      dsp.onLevels = (l) => last = l;
      final audio = _run(dsp, iq);
      expect(last!.aboveFloor(19), lessThan(6));
      expect(last!.aboveFloor(18), greaterThan(20));
      expect(_power(audio), lessThan(1e-5));
    });
  });

  group('Bandmessung', () {
    test('Pegel, Rauschboden, belegte Kanäle am Bandrand', () {
      final dsp = CbReceiverDsp()..channel = 19;
      SdrLevels? last;
      dsp.onLevels = (l) => last = l;
      _run(dsp, _iq([_carrier(26565000), _carrier(27405000), _am(27185000)]));
      final l = last!;
      expect(l.aboveFloor(41), greaterThan(20));
      expect(l.aboveFloor(40), greaterThan(20));
      expect(l.aboveFloor(19), greaterThan(20));
      for (final c in [1, 9, 20, 30, 60, 80]) {
        expect(l.aboveFloor(c), lessThan(6), reason: 'Kanal $c');
      }
      expect(l.channel, 19);
      expect(l.overload, isFalse);
    });

    test(
      'Trägerlage für den Abgleich (+300 Hz), unabhängig von der Korrektur',
      () {
        for (final correction in [0.0, 300.0]) {
          final dsp = CbReceiverDsp()
            ..channel = 19
            ..correctionHz = correction;
          SdrLevels? last;
          dsp.onLevels = (l) => last = l;
          _run(dsp, _iq([_carrier(27185000 + 300)], seconds: 0.6));
          expect(last!.peakOffsetHz, isNotNull);
          expect(last!.peakOffsetHz!, closeTo(300, 40));
        }
      },
    );

    test('Gleichanteil des Sticks fällt auf keinen Kanal', () {
      final dsp = CbReceiverDsp()..channel = 3;
      SdrLevels? last;
      dsp.onLevels = (l) => last = l;
      _run(dsp, _iq(const [], dcI: 0.2, dcQ: -0.15));
      for (var c = 1; c <= 80; c++) {
        expect(last!.aboveFloor(c), lessThan(6), reason: 'Kanal $c');
      }
    });

    test('Übersteuerung wird gemeldet', () {
      final dsp = CbReceiverDsp();
      SdrLevels? last;
      dsp.onLevels = (l) => last = l;
      _run(dsp, _iq([_carrier(27185000, a: 1.4)]));
      expect(last!.overload, isTrue);
      // schon leichtes Anschlagen (AM-Spitzen) zaehlt
      final light = CbReceiverDsp()..mode = SdrDemod.am;
      SdrLevels? l2;
      light.onLevels = (l) => l2 = l;
      _run(light, _iq([_am(27185000, depth: 0.8, a: 0.6)]));
      expect(l2!.overload, isTrue);
      // normales Signal nicht
      final normal = CbReceiverDsp()..mode = SdrDemod.am;
      SdrLevels? l3;
      normal.onLevels = (l) => l3 = l;
      _run(normal, _iq([_am(27185000, depth: 0.8, a: 0.3)]));
      expect(l3!.overload, isFalse);
    });

    test('Squelch: Rauschen bleibt stumm, Signal öffnet', () {
      final quiet = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.fm
        ..squelchDb = 12;
      final noiseAudio = _run(quiet, _iq(const [], noise: 0.05));
      expect(_power(noiseAudio), lessThan(1e-5));

      final open = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.fm
        ..squelchDb = 12;
      final audio = _run(open, _iq([_fm(27185000)], noise: 0.05));
      expect(math.sqrt(_tone(audio, 1000)), greaterThan(0.2));
    });

    test('Signalende: Squelch schließt sofort, kein Nachrauschen', () {
      const f = 27185000.0;
      // 0,3 s Rauschen, 0,5 s Signal, 0,5 s Rauschen
      _Signal burst(_Signal s) => _Signal(
        s.hz,
        (t) => t >= 0.3 && t < 0.8 ? s.envelope(t) : (0.0, 0.0),
      );
      for (final (mode, signal) in [
        (SdrDemod.fm, _fm(f)),
        (SdrDemod.am, _am(f, depth: 0.8)),
      ]) {
        final dsp = CbReceiverDsp()
          ..channel = 19
          ..mode = mode
          ..squelchDb = SdrService.squelchDbFor(0.3);
        final audio = _run(
          dsp,
          _iq([burst(signal)], seconds: 1.3, noise: 0.05),
        );
        const r = CbReceiverDsp.audioRate;
        // waehrend des Signals offen und zu hoeren
        final during = Float32List.sublistView(
          audio,
          r * 55 ~/ 100,
          r * 80 ~/ 100,
        );
        expect(
          math.sqrt(_tone(during, 1000, skip: 0)),
          greaterThan(0.1),
          reason: '$mode Signal',
        );
        // Ton laeuft 50 ms verzoegert; ab 80 ms nach Signalende still:
        // kein Nachrauschen (vorher 0,6 s)
        final after = Float32List.sublistView(
          audio,
          r * 88 ~/ 100,
          r * 130 ~/ 100,
        );
        expect(
          _power(after, skip: 0),
          lessThan(1e-6),
          reason: '$mode Nachlauf',
        );
        expect(dsp.squelchOpen, isFalse);
      }
    });

    test('SSB: Sprechpause zerhackt nicht (Nachlauf bleibt)', () {
      const f = 27185000.0 + 1000;
      final talk = _Signal(
        f,
        (t) => t >= 0.3 && (t < 0.6 || t >= 0.9) ? (0.2, 0.0) : (0.0, 0.0),
      );
      final iq = _iq([talk], seconds: 1.2, noise: 0.05);
      final dsp = CbReceiverDsp()
        ..channel = 19
        ..mode = SdrDemod.usb
        ..squelchDb = SdrService.squelchDbFor(0.3);
      // bis in die Pause (0,6-0,9 s) hinein: Squelch bleibt offen
      _run(dsp, Uint8List.sublistView(iq, 0, (0.85 * _fs).round() * 2));
      expect(dsp.squelchOpen, isTrue);
    });

    test('Grundrauschen je Kanal: Dauerstörung gilt nicht als belegt', () {
      final b = ChannelBaseline(framesPerSample: 1, history: 20, minHistory: 5);
      Float32List frame({required bool talk}) {
        final l = Float32List(80)..fillRange(0, 80, -50);
        l[40] = -40; // Kanal 41: dauerhaft 10 dB hoeher (Bandrand)
        if (talk) l[18] = -20; // Kanal 19: Sprache mit Pausen
        return l;
      }

      late Float32List noise;
      for (var i = 0; i < 20; i++) {
        noise = b.update(frame(talk: i % 3 == 0), -50);
      }
      final now = frame(talk: true);
      final l = SdrLevels(
        channelDb: now,
        floorDb: -50,
        noiseDb: noise,
        channel: 19,
        squelchOpen: true,
        peakOffsetHz: null,
        overload: false,
      );
      expect(l.aboveFloor(41), 10);
      expect(l.aboveNoise(41), lessThan(1));
      expect(l.aboveNoise(19), greaterThan(25));
      // Vor genug Verlauf: Rauschboden als Grundrauschen
      final fresh = ChannelBaseline(minHistory: 10);
      expect(fresh.update(frame(talk: false), -50)[40], -50);
    });

    test('S-Stufen', () {
      expect(SdrLevels.sLabel(0), 'S0');
      expect(SdrLevels.sLabel(6), 'S2');
      expect(SdrLevels.sLabel(48), 'S9');
      expect(SdrLevels.sLabel(58), 'S9+10');
    });
  });

  group('Geräteerkennung', () {
    test('RTL-SDR: Daten-Schnittstelle 0 zählt, Infrarot (MI_01) nicht', () {
      final list = SdrDeviceScanner.classify([
        (r'USB\VID_0BDA&PID_2838\00000001', 'usbccgp'),
        (r'USB\VID_0BDA&PID_2838&MI_00\6&38A180A5&0&0000', 'WINUSB'),
        (r'USB\VID_0BDA&PID_2838&MI_01\6&38A180A5&0&0001', ''),
        (r'USB\VID_046D&PID_C52B\5&31210E3E&0&2', 'usbccgp'),
      ]);
      expect(list, hasLength(1));
      expect(list.single.hardware, SdrHardware.rtlSdr);
      expect(list.single.instanceId, contains('&MI_00'));
      expect(list.single.driverOk, isTrue);
      expect(list.single.hardware.kindLabel, 'RX');
    });

    test('RTL-SDR ohne Treiber, HackRF und Pluto', () {
      final list = SdrDeviceScanner.classify([
        (r'USB\VID_0BDA&PID_2838&MI_00\6&1&0000', ''),
        (r'USB\VID_1D50&PID_6089\0000000000000000457863c82b4e1e4f', 'WinUSB'),
        (r'USB\VID_0456&PID_B673\104473dc', 'usbccgp'),
      ]);
      expect(list.map((d) => d.hardware), [
        SdrHardware.rtlSdr,
        SdrHardware.hackRf,
        SdrHardware.pluto,
      ]);
      expect(list[0].driverOk, isFalse);
      expect(list[1].hardware.kindLabel, 'RX/TX');
      expect(list[1].hardware.supported, isFalse);
      expect(list[2].hardware.reaches27MHz, isFalse);
    });

    test('Gerätename und USB-Kennung für die Zadig-Anleitung', () {
      const id = r'USB\VID_0BDA&PID_2838&MI_00\6&1&0000';
      final list = SdrDeviceScanner.classify(
        [(id, '')],
        names: {id: 'Bulk-In, Interface'},
      );
      expect(list.single.usbId, '0BDA 2838 00');
      expect(list.single.displayName, contains('Bulk-In, Interface'));
      expect(list.single.displayName, contains('RTL-SDR'));
      const plain = SdrUsbDevice(
        hardware: SdrHardware.rtlSdr,
        instanceId: r'USB\VID_0BDA&PID_2838\00000001',
        service: 'WinUSB',
      );
      expect(plain.usbId, '0BDA 2838');
      expect(plain.displayName, SdrHardware.rtlSdr.label);
    });
  });

  group('USB-Treiber einrichten (Zadig)', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('cbfunk_zadig'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('startet das mitinstallierte tools\\zadig.exe', () {
      Directory('${dir.path}${Platform.pathSeparator}tools').createSync();
      final exe = File(
        '${dir.path}${Platform.pathSeparator}tools'
        '${Platform.pathSeparator}zadig.exe',
      )..writeAsStringSync('x');
      final opened = <String>[];
      final setup = SdrDriverSetup(
        programDir: dir.path,
        shellOpen: (t) {
          opened.add(t);
          return 42;
        },
      );
      expect(setup.zadigAvailable, isTrue);
      expect(setup.launch(), ZadigLaunch.started);
      expect(opened, [exe.path]);
    });

    test('Administrator-Abfrage abgelehnt', () {
      Directory('${dir.path}${Platform.pathSeparator}tools').createSync();
      File(
        '${dir.path}${Platform.pathSeparator}tools'
        '${Platform.pathSeparator}zadig.exe',
      ).writeAsStringSync('x');
      final setup = SdrDriverSetup(programDir: dir.path, shellOpen: (_) => 5);
      expect(setup.launch(), ZadigLaunch.cancelled);
    });

    test('ohne zadig.exe: offizielle Seite öffnen', () {
      final opened = <String>[];
      final setup = SdrDriverSetup(
        programDir: dir.path,
        shellOpen: (t) {
          opened.add(t);
          return 42;
        },
      );
      expect(setup.zadigAvailable, isFalse);
      expect(setup.launch(), ZadigLaunch.website);
      expect(opened, ['https://zadig.akeo.ie/']);
      final none = SdrDriverSetup(programDir: dir.path, shellOpen: (_) => 2);
      expect(none.launch(), ZadigLaunch.failed);
    });

    test('Zadig liegt im Projekt (wird mitinstalliert) samt Lizenz', () {
      expect(File('windows/tools/zadig.exe').existsSync(), isTrue);
      expect(File('windows/tools/COPYING-zadig.txt').existsSync(), isTrue);
      final readme = File('windows/tools/README-zadig.txt').readAsStringSync();
      expect(readme, contains('zadig.akeo.ie'));
      expect(readme, contains('General Public License Version 3'));
      final cmake = File('windows/CMakeLists.txt').readAsStringSync();
      expect(cmake, contains('tools/zadig.exe'));
    });
  });

  group('Dienst', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('Steuerblock: Werte kommen im Empfangs-Isolate an', () {
      final c = SdrControl.allocate();
      final other = SdrControl.fromAddress(c.address);
      final before = other.generation;
      c.write(
        channel: 41,
        mode: SdrDemod.lsb,
        correctionHz: -123.5,
        clarifierHz: 240,
        squelchDb: 17.5,
        mute: true,
      );
      expect(other.generation, before + 1);
      expect(other.channel, 41);
      expect(other.mode, SdrDemod.lsb);
      expect(other.correctionHz, -123.5);
      expect(other.clarifierHz, 240);
      expect(other.squelchDb, 17.5);
      expect(other.mute, isTrue);
      c.free();
    });

    test('Einstellungen: Vorgaben, Grenzen, Speichern', () async {
      expect(const SdrSettings().gainTenthDb, 297);
      final s = SdrSettings.fromJson({'ppm': 900, 'hz': 99999, 'vol': 3});
      expect(s.ppm, 200);
      expect(s.correctionHz, 20000);
      expect(s.volume, 1.0);
      final back = SdrSettings.fromJson(
        const SdrSettings(gainAuto: true, ppm: -3, correctionHz: 120).toJson(),
      );
      expect(back.gainAuto, isTrue);
      expect(back.ppm, -3);
      expect(back.correctionHz, 120);
    });

    test('Squelch-Feinjustierung verschiebt die Schwelle (±10 dB)', () {
      expect(const SdrSettings().squelchTrimDb, 0);
      expect(SdrSettings.fromJson({'sqlTrim': 99}).squelchTrimDb, 10);
      expect(
        SdrSettings.fromJson(
          const SdrSettings(squelchTrimDb: -4).toJson(),
        ).squelchTrimDb,
        -4,
      );
      expect(
        const SdrSettings().copyWith(squelchTrimDb: -30).squelchTrimDb,
        -10,
      );
      // Regler ganz auf bleibt offen, egal wie fein justiert
      expect(SdrService.squelchDbFor(0, 5), 0);
      expect(SdrService.squelchDbFor(0.3, 0), closeTo(11.1, 1e-9));
      expect(SdrService.squelchDbFor(0.3, 4), closeTo(15.1, 1e-9));
      expect(SdrService.squelchDbFor(0.1, -10), 1); // nie unter 1 dB
      final radio = RadioController(MqttService());
      final sdr = SdrService(radio);
      SharedPreferences.setMockInitialValues({});
      sdr.setSettings(sdr.settings.copyWith(squelchTrimDb: 3));
      expect(
        sdr.squelchDb,
        closeTo(SdrService.squelchDbFor(radio.squelch) + 3, 1e-9),
      );
      sdr.dispose();
    });

    test(
      'Squelch-Regler -> Schwelle; ohne Empfang kein Träger für SCAN',
      () async {
        expect(SdrService.squelchDbFor(0), 0);
        expect(SdrService.squelchDbFor(1), 30);
        final radio = RadioController(MqttService());
        final sdr = SdrService(radio);
        expect(sdr.carrierOn(19), isFalse);
        sdr.dispose();
      },
    );

    test('Pegelmeldung des Empfängers wird übernommen', () {
      final radio = RadioController(MqttService());
      final sdr = SdrService(radio);
      final levels = Float32List(80)..fillRange(0, 80, -50);
      levels[18] = -20;
      final noise = Float32List(80)..fillRange(0, 80, -50);
      noise[40] = -38; // Dauerstoerung Kanal 41
      levels[40] = -39;
      sdr.handleMessage([
        'levels',
        levels,
        -50.0,
        noise,
        19,
        true,
        280.0,
        false,
      ]);
      expect(sdr.levels!.aboveFloor(41), 11);
      expect(sdr.levels!.aboveNoise(41), -1);
      expect(sdr.levels!.aboveFloor(19), 30);
      expect(sdr.levels!.peakOffsetHz, 280);
      // Ohne laufenden Empfang meldet carrierOn nichts
      expect(sdr.carrierOn(19), isFalse);
      sdr.dispose();
    });
  });

  test('Übersteuerung senkt die Verstärkung stufenweise', () async {
    SharedPreferences.setMockInitialValues({});
    expect(SdrService.lowerGain(const [0, 9, 14, 27, 297], 297), 27);
    expect(SdrService.lowerGain(const [0, 9, 14], 0), isNull);
    final radio = RadioController(MqttService());
    final sdr = SdrService(radio);
    radio.rfGain = 1.0; // Stick-Verstaerkung = Grundverstaerkung
    sdr.state = SdrState.on; // ohne Stick: nur die Einstellung aendert sich
    sdr.gains = const [
      0,
      9,
      14,
      27,
      37,
      77,
      87,
      125,
      144,
      157,
      166,
      197,
      207,
      229,
      254,
      280,
      297,
      328,
      338,
      364,
      372,
      386,
      402,
      421,
      434,
      439,
      445,
      480,
      496,
    ];
    List<Object?> msg(bool overload) => [
      'levels',
      Float32List(80),
      0.0,
      Float32List(80),
      19,
      true,
      double.nan,
      overload,
    ];
    sdr.handleMessage(msg(false));
    expect(sdr.settings.gainTenthDb, 297);
    expect(sdr.gainNote, isEmpty);
    sdr.handleMessage(msg(true));
    expect(sdr.settings.gainTenthDb, 280);
    expect(sdr.gainNote, contains('28,0 dB'));
    // hoechstens eine Stufe je 300 ms
    sdr.handleMessage(msg(true));
    expect(sdr.settings.gainTenthDb, 280);
    // gespeichert bleibt die eigene Einstellung (nur diese Sitzung gesenkt)
    await Future<void>.delayed(Duration.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sdr'), contains('"gain":297'));
    // Handeinstellung loescht den Hinweis
    sdr.setSettings(sdr.settings.copyWith(gainTenthDb: 297), user: true);
    expect(sdr.gainNote, isEmpty);
    sdr.state = SdrState.off;
    sdr.dispose();
  });

  test('Haupt-Spektrum: SDR-Balken nur bei laufendem Empfang', () {
    SharedPreferences.setMockInitialValues({});
    final radio = RadioController(MqttService());
    final sdr = SdrService(radio);
    final levels = Float32List(80)..fillRange(0, 80, -50);
    levels[18] = -20; // Kanal 19: 30 dB
    levels[79] = 10; // Kanal 80: ueber 50 dB -> voll
    final noise = Float32List(80)..fillRange(0, 80, -50);
    List<Object?> msg() => [
      'levels',
      levels,
      -50.0,
      noise,
      19,
      true,
      double.nan,
      false,
    ];
    sdr.handleMessage(msg());
    // aus: nichts (Hauptfenster bleibt wie bisher)
    expect(sdr.spectrum, isNull);
    sdr.state = SdrState.on;
    sdr.handleMessage(msg());
    final s = sdr.spectrum!;
    expect(s.bars.length, 80);
    expect(s.bars[18], closeTo(0.6, 1e-6));
    expect(s.bars[79], 1);
    expect(s.bars[0], 0);
    expect(s.busy[18], isTrue);
    expect(s.busy[0], isFalse);
    // SDR ausgeschaltet: Hauptfenster wieder exakt wie bisher
    sdr.state = SdrState.off;
    expect(sdr.spectrum, isNull);
    sdr.dispose();
  });

  testWidgets('Fehlender Treiber: Knopf und Schritt-für-Schritt-Anleitung', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Testschrift ist breiter als die echte: Ueberlauf der Regler-Zeile
    // ignorieren (wie im Fenster-Test oben)
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('overflowed')) return;
      previous?.call(details);
    };
    addTearDown(() => FlutterError.onError = previous);
    SharedPreferences.setMockInitialValues({});
    // Funkgeraet ausserhalb der Testuhr anlegen (eigener Takt-Timer)
    final radio = (await tester.runAsync(
      () async => RadioController(MqttService()),
    ))!;
    var driverOk = false;
    final opened = <String>[];
    final sdr = SdrService(
      radio,
      driverSetup: SdrDriverSetup(
        programDir: r'C:\nicht\vorhanden',
        shellOpen: (t) {
          opened.add(t);
          return 42;
        },
      ),
      scanDevices: () => [
        SdrUsbDevice(
          hardware: SdrHardware.rtlSdr,
          instanceId: r'USB\VID_0BDA&PID_2838&MI_00\6&1&0000',
          service: driverOk ? 'WinUSB' : '',
          name: 'Bulk-In, Interface',
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [SdrOverlay(sdr: sdr, radio: radio, onClose: () {})],
          ),
        ),
      ),
    );
    await tester.pump();
    final button = find.byKey(const ValueKey('sdr-driver-setup'));
    expect(button, findsOneWidget);
    expect(find.text('USB-Treiber jetzt einrichten'), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    // zadig.exe fehlt hier -> offizielle Seite
    expect(opened, ['https://zadig.akeo.ie/']);
    final guide = find.byKey(const ValueKey('sdr-driver-guide'));
    expect(guide, findsOneWidget);
    String all() => tester
        .widgetList<RichText>(
          find.descendant(of: guide, matching: find.byType(RichText)),
        )
        .map((r) => r.text.toPlainText())
        .join('\n');
    expect(all(), contains('Bulk-In, Interface'));
    expect(all(), contains('0BDA 2838 00'));
    expect(all(), contains('„Options“'));
    expect(all(), contains('„List All Devices“'));
    expect(all(), contains('„Interface 0“'));
    expect(all(), contains('Interface 1 / IR und andere USB-Geräte nicht'));
    expect(all(), contains('„WinUSB“'));
    expect(all(), contains('„Install Driver“'));
    expect(all(), contains('„Replace Driver“'));
    expect(all(), contains('„EIN“'));
    expect(all(), contains('zadig.akeo.ie'));
    expect(all(), contains('WinUSB-Treiber fehlt noch'));
    // Treiber eingerichtet: Status wird von selbst neu geprueft
    driverOk = true;
    await tester.pump(const Duration(seconds: 4));
    expect(find.byKey(const ValueKey('sdr-driver-setup')), findsNothing);
    expect(sdr.driverMissingDevice, isNull);
    // Anleitung schliessen
    await tester.tap(find.byTooltip('Anleitung schließen'));
    await tester.pump();
    expect(guide, findsNothing);
    await tester.pumpWidget(const SizedBox());
    sdr.dispose();
  });

  group('S-Meter der Hauptoberfläche', () {
    test('Skala: Rauschen dunkel, S2 schwach, S9 bei 32 dB, bis +40', () {
      int segments(double level) => (level * SMeter.segments).round();
      expect(SdrService.sMeterFor(0), 0);
      expect(segments(SdrService.sMeterFor(4)), 1); // S2
      expect(SdrService.sMeterFor(4), closeTo(1 / 12, 1e-9));
      expect(SdrService.sMeterFor(16), closeTo(4 / 12, 1e-9)); // S5
      expect(SdrService.sMeterFor(32), closeTo(2 / 3, 1e-9)); // S9
      expect(segments(SdrService.sMeterFor(32)), 9);
      expect(SdrService.sMeterFor(52), closeTo(5 / 6, 1e-9)); // S9+20
      expect(SdrService.sMeterFor(72), closeTo(1, 1e-9)); // S9+40
      expect(SdrService.sMeterFor(100), 1);
      expect(SdrService.sTextFor(2), 'S1');
      expect(SdrService.sTextFor(5), 'S2');
      expect(SdrService.sTextFor(31), 'S8');
      expect(SdrService.sTextFor(33), 'S9');
      expect(SdrService.sTextFor(42), 'S9+10');
      expect(SdrService.sTextFor(52), 'S9+20');
      expect(SdrService.sTextFor(72), 'S9+40');
      // steigt stetig
      var last = 0.0;
      for (var db = 0.0; db <= 90; db += 1) {
        final v = SdrService.sMeterFor(db);
        expect(v, greaterThanOrEqualTo(last));
        last = v;
      }
    });

    test('Bake 42 dB über dem Rauschen: S9+10, unabhängig von der '
        'Verstärkung (RF-GAIN / Übersteuerungs-Absenkung)', () {
      SharedPreferences.setMockInitialValues({});
      final radio = RadioController(MqttService());
      radio.setChannel(11);
      final sdr = SdrService(radio)
        ..state = SdrState.on
        ..gains = const [0, 87, 197, 297, 496]
        ..debugAppliedGain = 297;
      // Pegel wie vom Stick: alles verschiebt sich mit der Verstaerkung
      List<Object?> msg(double gainDb, double signalAboveNoise) {
        final floor = -90 + gainDb;
        final levels = Float32List(80)..fillRange(0, 80, floor);
        levels[10] = floor + signalAboveNoise;
        return [
          'levels',
          levels,
          floor,
          Float32List(80)..fillRange(0, 80, floor),
          11,
          true,
          double.nan,
          false,
        ];
      }

      for (var i = 0; i < 10; i++) {
        sdr.handleMessage(msg(29.7, 42));
      }
      expect(sdr.sText, 'S9+10');
      final s1 = sdr.sMeterLevel();
      expect(s1, closeTo(SdrService.sMeterFor(42), 1e-6));
      // Verstaerkung 10 dB runter (Signal und Rauschen am Stick 10 dB
      // kleiner): Anzeige bleibt
      sdr.debugAppliedGain = 197;
      for (var i = 0; i < 10; i++) {
        sdr.handleMessage(msg(19.7, 42));
      }
      expect(sdr.sMeterLevel(), closeTo(s1, 1e-6));
      expect(sdr.sText, 'S9+10');
      // Nahfeld: 72 dB -> S9+40
      for (var i = 0; i < 30; i++) {
        sdr.handleMessage(msg(19.7, 72));
      }
      expect(sdr.sText, 'S9+40');
      sdr.state = SdrState.off;
      sdr.dispose();
    });

    test('RF-GAIN-Regler senkt die Verstärkung am Stick (bis 40 dB)', () {
      SharedPreferences.setMockInitialValues({});
      final radio = RadioController(MqttService());
      final sdr = SdrService(radio)
        ..gains = const [
          0,
          9,
          14,
          27,
          37,
          77,
          87,
          125,
          144,
          157,
          166,
          197,
          207,
          229,
          254,
          280,
          297,
          328,
          338,
          364,
          372,
          386,
          402,
          421,
          434,
          439,
          445,
          480,
          496,
        ];
      radio.rfGain = 1.0;
      expect(sdr.rfAttenuationDb, 0);
      expect(sdr.stickGainTenthDb, 297); // Grundverstaerkung
      radio.rfGain = 0.75;
      expect(sdr.rfAttenuationDb, closeTo(10, 1e-9));
      expect(sdr.stickGainTenthDb, 197);
      radio.rfGain = 0.5;
      expect(sdr.stickGainTenthDb, 87); // ~9,7 dB -> naechste Stufe 8,7
      radio.rfGain = 0;
      expect(sdr.stickGainTenthDb, 0);
      // Uebersteuerung bei RF-GAIN 0,8: die Stufe AM STICK sinkt
      radio.rfGain = 0.8;
      expect(sdr.stickGainTenthDb, 207);
      sdr.state = SdrState.on;
      sdr.handleMessage([
        'levels',
        Float32List(80),
        0.0,
        Float32List(80),
        19,
        true,
        double.nan,
        true,
      ]);
      expect(sdr.stickGainTenthDb, 197);
      expect(sdr.gainNote, contains('19,7 dB'));
      sdr.state = SdrState.off;
      sdr.setSettings(sdr.settings.copyWith(gainAuto: true));
      expect(sdr.stickGainTenthDb, isNull); // Tuner-Automatik
      expect(SdrService.nearestGain(const [0, 87, 197], 150), 197);
      sdr.dispose();
    });

    test('SDR-Pegel: geglättet, Kanalwechsel sofort, aus = 0', () {
      SharedPreferences.setMockInitialValues({});
      final radio = RadioController(MqttService());
      radio.setChannel(19);
      final sdr = SdrService(radio);
      List<Object?> msg(double ch19AboveDb, {double ch20 = 0}) {
        final levels = Float32List(80)..fillRange(0, 80, -60);
        levels[18] = -60 + ch19AboveDb;
        levels[19] = -60 + ch20;
        return [
          'levels',
          levels,
          -60.0,
          Float32List(80)..fillRange(0, 80, -60),
          radio.channel,
          true,
          double.nan,
          false,
        ];
      }

      // aus: nichts
      sdr.handleMessage(msg(48));
      expect(sdr.sMeterLevel(), 0);
      sdr.state = SdrState.on;
      sdr.handleMessage(msg(48));
      // erster Wert sofort
      expect(sdr.sMeterLevel(), closeTo(SdrService.sMeterFor(48), 1e-9));
      // Signal weg: faellt ruhig (kein Sprung auf 0)
      sdr.handleMessage(msg(0));
      final one = sdr.sMeterLevel();
      expect(one, greaterThan(0.4));
      expect(one, lessThan(SdrService.sMeterFor(48)));
      for (var i = 0; i < 40; i++) {
        sdr.handleMessage(msg(0));
      }
      expect(sdr.sMeterLevel(), 0); // nach 2 s sicher unten, nichts haengt
      // kurze Rauschspitze (2 Messungen) zuckt kaum
      sdr.handleMessage(msg(8));
      sdr.handleMessage(msg(0));
      expect(sdr.sMeterLevel(), lessThan(0.1));
      // Kanalwechsel: sofort der neue Kanal, kein Nachlaufen des alten
      for (var i = 0; i < 5; i++) {
        sdr.handleMessage(msg(60, ch20: 10));
      }
      radio.setChannel(20);
      expect(sdr.sMeterLevel(), 0); // bis zur naechsten Messung
      sdr.handleMessage(msg(60, ch20: 10));
      expect(sdr.sMeterLevel(), closeTo(SdrService.sMeterFor(10), 1e-9));
      // Funkgeraet aus
      radio.power = false;
      expect(sdr.sMeterLevel(), 0);
      sdr.state = SdrState.off;
      sdr.dispose();
    });

    test('Zusammenspiel: stärkere Quelle zählt, Senden/Papagei ohne SDR', () {
      SharedPreferences.setMockInitialValues({});
      final radio = RadioController(MqttService());
      var sdrLevel = 0.5;
      radio.externalSMeter = () => sdrLevel;
      void ticks(double net, [int n = 30]) {
        for (var i = 0; i < n; i++) {
          radio.audio.onLevel!(net);
        }
      }

      // nur SDR (kein Netz-Empfang): S-Meter zeigt den SDR, RX an
      ticks(0);
      expect(radio.sMeter, closeTo(0.5, 0.01));
      expect(radio.rxIndicator, isTrue);
      // Netz-Empfang staerker (z. B. Gateway-Kanal 11): Netz zaehlt
      ticks(0.8);
      expect(radio.sMeter, closeTo(0.8, 0.01));
      // Netz-Durchgang endet: ruhig zurueck auf den SDR-Pegel, nicht auf 0
      ticks(0);
      expect(radio.sMeter, closeTo(0.5, 0.01));
      // SDR auch weg: faellt auf 0, RX aus - nichts bleibt haengen
      sdrLevel = 0;
      ticks(0, 80);
      expect(radio.sMeter, 0);
      expect(radio.rxIndicator, isFalse);
      // Beim Senden / Papagei zeigt das S-Meter die eigene Modulation
      sdrLevel = 0.9;
      radio.transmitting = true;
      ticks(0.2);
      expect(radio.sMeter, closeTo(0.2, 0.01));
      radio.transmitting = false;
      radio.parrot = true;
      ticks(0.1, 80);
      expect(radio.sMeter, closeTo(0.1, 0.01));
      radio.parrot = false;
      // ohne SDR-Anbindung wie bisher
      radio.externalSMeter = null;
      ticks(0, 80);
      expect(radio.sMeter, 0);
    });
  });

  test('SCAN verweilt, solange der SDR ein Signal meldet', () async {
    SharedPreferences.setMockInitialValues({'channel': 11});
    final radio = RadioController(MqttService());
    await radio.loadSettings();
    var busy = true;
    radio.externalCarrier = (ch) => busy && ch == 11;
    radio.toggleScan();
    expect(radio.scanning, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(radio.channel, 11);
    busy = false;
    await Future<void>.delayed(const Duration(milliseconds: 3600));
    expect(radio.channel, isNot(11));
    radio.toggleScan();
    expect(radio.scanning, isFalse);
  });

  testWidgets('Taste SDR öffnet das Fenster, Senden gesperrt', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('overflowed')) return;
      previous?.call(details);
    };
    addTearDown(() => FlutterError.onError = previous);
    SharedPreferences.setMockInitialValues({'channel': 19});
    final radio = (await tester.runAsync(() async {
      final r = RadioController(MqttService());
      await r.loadSettings();
      return r;
    }))!;
    await tester.pumpWidget(
      ChangeNotifierProvider<RadioController>.value(
        value: radio,
        child: MaterialApp(
          theme: buildTheme(),
          builder: (c, child) => DesktopCanvas(child: child!),
          home: const RadioScreen(),
        ),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('SDR'), findsOneWidget);
    expect(radio.externalCarrier, isNotNull);
    // SDR aus: Haupt-Spektrum wie bisher, ohne SDR-Balken
    expect(find.text('SPECTRUM · 1–80'), findsOneWidget);
    expect(find.byKey(const Key('spectrum-sdr-legend')), findsNothing);
    await tester.tap(find.text('SDR'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(SdrOverlay), findsOneWidget);
    expect(find.text('KANAL 19'), findsOneWidget);
    expect(find.text('27,185 MHz'), findsOneWidget);
    expect(find.textContaining('SENDEN gesperrt'), findsOneWidget);
    // Squelch-Feinjustierung im SDR-Fenster
    expect(find.byKey(const ValueKey('sdr-squelch-trim')), findsOneWidget);
    expect(find.text('0 dB'), findsOneWidget);
    await tester.tap(find.byTooltip('dB +'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('+1 dB'), findsOneWidget);
    await tester.tap(find.byTooltip('Feinjustierung zurücksetzen'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('0 dB'), findsOneWidget);
    // Funkbetrieb unberuehrt
    expect(radio.channel, 19);
    await tester.tap(find.text('SDR'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(SdrOverlay), findsNothing);
  });
}
