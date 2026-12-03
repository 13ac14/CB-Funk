import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/audio/audio_engine.dart';
import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/audio/mulaw.dart';
import 'package:cb_funk/gateway/gateway_pause_guard.dart';
import 'package:cb_funk/models/enums.dart';
import 'package:cb_funk/services/mqtt_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
  });

  group('Sprechpausen-Wächter', () {
    late DateTime now;
    late GatewayPauseGuard guard;
    setUp(() {
      now = DateTime(2026, 12, 3, 12);
      guard = GatewayPauseGuard(clock: () => now);
    });

    void pass({required double seconds, required double pauseAfter}) {
      guard.start();
      now = now.add(Duration(milliseconds: (seconds * 1000).round()));
      guard.end();
      now = now.add(Duration(milliseconds: (pauseAfter * 1000).round()));
    }

    test('Mit Sprechpausen von 3 s und mehr: keine Ansage', () {
      for (var i = 0; i < 10; i++) {
        pass(seconds: 8, pauseAfter: 3.5);
      }
      expect(guard.pending, isFalse);
    });

    test('Drei Durchgänge ohne Pause: Ansage einmalig fällig', () {
      pass(seconds: 5, pauseAfter: 0.8);
      pass(seconds: 5, pauseAfter: 0.8);
      expect(guard.pending, isFalse);
      pass(seconds: 5, pauseAfter: 0);
      expect(guard.pending, isTrue);
      // Erst ansagen, wenn der Kanal kurz frei ist
      expect(guard.shouldAnnounce, isFalse);
      now = now.add(const Duration(milliseconds: 400));
      expect(guard.shouldAnnounce, isTrue);
      guard.announced();
      expect(guard.pending, isFalse);
      // Danach 10 Minuten Ruhe, auch wenn es so weitergeht
      for (var i = 0; i < 20; i++) {
        pass(seconds: 5, pauseAfter: 0.5);
      }
      expect(guard.pending, isFalse);
      now = now.add(const Duration(minutes: 9));
      for (var i = 0; i < 3; i++) {
        pass(seconds: 5, pauseAfter: 0.5);
      }
      expect(guard.pending, isTrue);
    });

    test('Eine echte Pause dazwischen setzt die Zählung zurück', () {
      pass(seconds: 5, pauseAfter: 0.5);
      pass(seconds: 5, pauseAfter: 4);
      pass(seconds: 5, pauseAfter: 0.5);
      pass(seconds: 5, pauseAfter: 0.5);
      expect(guard.pending, isFalse);
    });

    test('Während eines Durchgangs wird nie angesagt', () {
      for (var i = 0; i < 3; i++) {
        pass(seconds: 2, pauseAfter: 0.2);
      }
      guard.start();
      now = now.add(const Duration(seconds: 5));
      expect(guard.shouldAnnounce, isFalse);
    });
  });

  test('Ansage-WAV: 8 kHz, 16 Bit, mono, kurz und gut hörbar', () {
    final bytes = File('assets/audio/gateway_pause.wav').readAsBytesSync();
    final samples = parseWavPcm16Mono8k(bytes)!;
    final seconds = samples.length / 8000;
    expect(seconds, inInclusiveRange(3.0, 7.0));
    final peak = samples.map((s) => s.abs()).reduce(math.max);
    expect(peak, greaterThan(16000));
    expect(peak, lessThan(32767));
    // Anderes Format wird abgelehnt
    expect(parseWavPcm16Mono8k(List<int>.filled(60, 0)), isNull);
  });

  test('Gateway: drei Durchgänge ohne Pause → Ansage aufs Funkgerät', () async {
    final state = _State(channel: 11);
    final engine = AudioEngine(MqttService(), state);
    expect(
      engine.loadPauseAnnouncement(
        File('assets/audio/gateway_pause.wav').readAsBytesSync(),
      ),
      isTrue,
    );
    final clip = parseWavPcm16Mono8k(
      File('assets/audio/gateway_pause.wav').readAsBytesSync(),
    )!;
    final output = <int>[];
    engine.debugOutput = output.addAll;

    Future<int> run({
      required bool pauseGuard,
      required int talkers,
      required int pauseMs,
    }) async {
      engine.gwPauseGuard = pauseGuard;
      output.clear();
      var seq = 0;
      // Jeder Sprecher 0,6 s, danach [pauseMs] bis zum naechsten
      for (var t = 0; t < talkers; t++) {
        for (var f = 0; f < 30; f++) {
          engine.debugReceive(
            AudioPacket(
              sender: 1000 + t,
              channel: 11,
              modulation: 0,
              antennaDb: 0,
              seq: seq++,
              payload: Uint8List.fromList([
                for (var i = 0; i < 160; i++)
                  MuLaw.encode(
                    (math.sin(2 * math.pi * 700 * i / 8000) * 6000).round(),
                  ),
              ]),
            ).toBytes(),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          engine.debugTick();
        }
        for (var w = 0; w < pauseMs ~/ 20; w++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          engine.debugTick();
        }
      }
      // Nachlauf, Platz fuer die Ansage
      for (var w = 0; w < (clip.length ~/ 160) + 80; w++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        engine.debugTick();
      }
      // Ansage im Ausgang wiederfinden (Ausgangspegel 1.0)
      return _find(output, clip.sublist(4000, 4400));
    }

    // Haken aus: keine Ansage
    expect(await run(pauseGuard: false, talkers: 3, pauseMs: 400), -1);
    // Haken an, aber mit Pausen: keine Ansage
    expect(await run(pauseGuard: true, talkers: 2, pauseMs: 3500), -1);
    // Haken an, drei Durchgaenge ohne Pause: Ansage folgt
    expect(
      await run(pauseGuard: true, talkers: 3, pauseMs: 400),
      greaterThan(0),
    );
    // Kanal 25 (SSTV): nie
    state.channel = 25;
    expect(await run(pauseGuard: true, talkers: 3, pauseMs: 400), -1);
    await engine.stopGateway();
  }, timeout: const Timeout(Duration(minutes: 3)));
}

int _find(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if ((haystack[i + j] - needle[j]).abs() > 1) continue outer;
    }
    return i;
  }
  return -1;
}

class _State implements RadioAudioState {
  _State({required this.channel});

  @override
  int channel;

  @override
  bool get power => true;
  @override
  Modulation get modulation => Modulation.fm;
  @override
  double get volume => 1.0;
  @override
  double get micSensitivity => 1.0;
  @override
  double get squelch => 0.3;
  @override
  double get rfGain => 0.8;
  @override
  bool get realisticRange => false;
  @override
  int get antennaDb => 0;
  @override
  bool get transmitting => false;
  @override
  bool get scanning => false;
  @override
  bool get parrot => false;
  @override
  bool get echo => false;
  @override
  int get beepMode => 0;
  @override
  bool get noiseBlanker => false;
  @override
  double get clarifier => 0.5;
  @override
  bool get clarifierActive => false;
  @override
  bool get gatewayEnabled => true;
  @override
  GatewayMode get gatewayMode => GatewayMode.voxRadio;
  @override
  String get gwOutputId => '';
  @override
  double get gwVoxThreshold => 0.35;
  @override
  int get gwHangMs => 700;
  @override
  double get gwInGain => 1.0;
  @override
  double get gwOutGain => 1.0;
  @override
  int get gwPreMs => 0;
  @override
  int get gwPostMs => 300;
}
