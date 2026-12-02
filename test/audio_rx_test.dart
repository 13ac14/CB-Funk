import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/services/packet_audio_receiver.dart';
import 'package:cb_funk/services/packet_radio_modem.dart';
import 'package:cb_funk/services/sstv_audio_receiver.dart';
import 'package:cb_funk/services/sstv_modem.dart';

/// Empfang von einer Soundkarte: Das gesendete Signal wird wie bei einer
/// echten Uebertragung verfaelscht (Stille davor/danach, Rauschen, anderer
/// Pegel, Taktabweichung der Soundkarten, 50-ms-Bloecke) und dann den
/// Empfaengern uebergeben.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SSTV vom Audioeingang', () {
    for (final (mode, ppm) in [
      (SstvMode.robot36, 0.0),
      (SstvMode.robot36, 300.0),
      (SstvMode.martin1, -200.0),
      (SstvMode.scottie1, 150.0),
    ]) {
      test('${mode.label}, Taktabweichung ${ppm.toStringAsFixed(0)} ppm, '
          'Rauschen: Modus erkannt, Bild sauber', () async {
        final height = SstvModem.imageHeight(mode);
        final source = _pattern(height);
        final frames = await SstvModem.encodeImage(
          await _png(source, height),
          mode,
        ).toList();
        final clean = <int>[for (final f in frames) ...f];
        final audio = _soundcard(
          clean,
          ppm: ppm,
          gain: 0.6,
          noise: 600,
          leadSeconds: 2.3,
        );

        SstvMode? detected;
        final received = <int>[];
        var ended = 0;
        final receiver = SstvAudioReceiver(
          onStart: (m) => detected = m,
          onSamples: received.addAll,
          onEnd: () => ended++,
        );
        _feed(audio, receiver.add);

        expect(detected, mode);
        expect(ended, 1);
        expect(received.length, SstvModem.totalSamples(mode));
        final decoded = SstvModem.decodeAnalog(received, mode);
        expect(decoded, isNotNull);
        final error = _meanError(decoded!.rgba, source);
        // Rauschen + Robot-Farbunterabtastung: kleine Abweichung erlaubt
        expect(error, lessThan(mode == SstvMode.robot36 ? 15 : 8));
      });
    }

    test('Rauschen ohne SSTV löst keinen Empfang aus', () {
      var started = false;
      final receiver = SstvAudioReceiver(
        onStart: (_) => started = true,
        onSamples: (_) {},
        onEnd: () {},
      );
      final random = math.Random(3);
      _feed(
        List<int>.generate(8000 * 20, (_) => random.nextInt(8000) - 4000),
        receiver.add,
      );
      // Dauerton 1900 Hz ohne Startbit ebenfalls nicht
      _feed(
        List<int>.generate(
          8000 * 3,
          (i) => (math.sin(2 * math.pi * 1900 * i / 8000) * 9000).round(),
        ),
        receiver.add,
      );
      expect(started, isFalse);
    });

    test('Zwei Bilder nacheinander werden beide empfangen', () async {
      final height = SstvModem.imageHeight(SstvMode.robot36);
      final frames = await SstvModem.encodeImage(
        await _png(_pattern(height), height),
        SstvMode.robot36,
      ).toList();
      final one = <int>[for (final f in frames) ...f];
      final audio = _soundcard(
        [...one, ...List<int>.filled(8000 * 3, 0), ...one],
        noise: 300,
        leadSeconds: 1,
      );
      var ended = 0;
      final receiver = SstvAudioReceiver(
        onStart: (_) {},
        onSamples: (_) {},
        onEnd: () => ended++,
      );
      _feed(audio, receiver.add);
      expect(ended, 2);
    });
  });

  group('Packet Radio vom Audioeingang', () {
    test('Aussendung aus Dauersignal herausgeschnitten und dekodiert', () {
      final segments = <Int16List>[];
      final receiver = PacketAudioReceiver(onSegment: segments.add);
      final messages = <String>[];
      final burst = PacketRadioModem.modulate(
        from: 'DH9YAP-2',
        to: 'CQ',
        text: 'RX ueber Soundkarte',
      );
      final audio = _soundcard(
        [
          ...burst,
          ...List<int>.filled(8000 * 2, 0),
          ...PacketRadioModem.modulate(
            from: 'DB0XYZ',
            to: 'DH9YAP',
            text: 'Antwort',
          ),
        ],
        ppm: 120,
        gain: 0.5,
        noise: 400,
        leadSeconds: 2,
      );
      _feed(audio, receiver.add);
      // Ende nach 150 ms Stille
      _feed(List<int>.filled(4000, 0), receiver.add);
      for (final segment in segments) {
        final message = PacketRadioModem.decodePcmNormalized(segment);
        if (message != null) {
          messages.add('${message.from}>${message.to}: ${message.text}');
        }
      }
      expect(segments, hasLength(2));
      expect(messages, [
        'DH9YAP-2>CQ: RX ueber Soundkarte',
        'DB0XYZ>DH9YAP: Antwort',
      ]);
    });

    test('Ungleich laute Töne (Funkgerät-Deemphasis) werden ausgeglichen', () {
      final burst = PacketRadioModem.modulate(
        from: 'DH9YAP',
        to: 'CQ',
        text: 'Twist-Test mit gedaempftem 2200-Hz-Ton',
      );
      // 2200 Hz um ca. 9 dB leiser (einfacher Tiefpass)
      final twisted = Int16List(burst.length);
      var y = 0.0;
      for (var i = 0; i < burst.length; i++) {
        y += 0.42 * (burst[i] - y);
        twisted[i] = y.round();
      }
      expect(
        PacketRadioModem.decodePcmNormalized(twisted)?.text,
        'Twist-Test mit gedaempftem 2200-Hz-Ton',
      );
    });

    test('Rauschen und Sprache-ähnliche Töne erzeugen keine Abschnitte', () {
      final segments = <Int16List>[];
      final receiver = PacketAudioReceiver(onSegment: segments.add);
      final random = math.Random(9);
      _feed(
        List<int>.generate(8000 * 5, (_) => random.nextInt(6000) - 3000),
        receiver.add,
      );
      _feed(
        List<int>.generate(
          8000 * 2,
          (i) => (math.sin(2 * math.pi * 440 * i / 8000) * 8000).round(),
        ),
        receiver.add,
      );
      expect(segments, isEmpty);
    });
  });
}

/// Soundkarten-Simulation: Vorlauf-Stille, Taktabweichung (lineare
/// Interpolation), Pegel, Rauschen, Nachlauf.
List<int> _soundcard(
  List<int> clean, {
  double ppm = 0,
  double gain = 1,
  double noise = 0,
  double leadSeconds = 1,
}) {
  final random = math.Random(11);
  final step = 1 + ppm / 1e6;
  final out = <int>[];
  final lead = (leadSeconds * 8000).round();
  for (var i = 0; i < lead; i++) {
    out.add(((random.nextDouble() * 2 - 1) * noise).round());
  }
  for (var t = 0.0; t < clean.length - 1; t += step) {
    final i = t.floor();
    final f = t - i;
    final x = clean[i] * (1 - f) + clean[i + 1] * f;
    out.add(
      (x * gain + (random.nextDouble() * 2 - 1) * noise).round().clamp(
        -32768,
        32767,
      ),
    );
  }
  for (var i = 0; i < 8000; i++) {
    out.add(((random.nextDouble() * 2 - 1) * noise).round());
  }
  return out;
}

/// Wie die Soundkarte: Bloecke zu 50 ms
void _feed(List<int> audio, void Function(Int16List) add) {
  for (var o = 0; o < audio.length; o += 400) {
    add(Int16List.fromList(audio.sublist(o, math.min(o + 400, audio.length))));
  }
}

Uint8List _pattern(int height) {
  final pixels = Uint8List(320 * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < 320; x++) {
      final o = (y * 320 + x) * 4;
      pixels[o] = 40 + x * 180 ~/ 319;
      pixels[o + 1] = 40 + y * 180 ~/ (height - 1);
      pixels[o + 2] = ((x ~/ 32 + y ~/ 32) % 2) * 150 + 50;
      pixels[o + 3] = 255;
    }
  }
  return pixels;
}

double _meanError(Uint8List a, Uint8List b) {
  var sum = 0.0;
  var n = 0;
  for (var i = 0; i < a.length; i++) {
    if (i % 4 == 3) continue;
    sum += (a[i] - b[i]).abs();
    n++;
  }
  return sum / n;
}

Future<Uint8List> _png(Uint8List pixels, int height) async {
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
