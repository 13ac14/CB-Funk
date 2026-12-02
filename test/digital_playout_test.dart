import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/audio/audio_engine.dart';
import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/config/app_config.dart';
import 'package:cb_funk/models/enums.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/packet_radio_modem.dart';
import 'package:cb_funk/services/sstv_modem.dart';
import 'package:cb_funk/state/radio_controller.dart';

/// Lueckenlose Digital-Ausgabe (SSTV/Packet): Die echte AudioEngine wird mit
/// simuliertem Senden (Uhr-Takt, zu lange Wartezeiten wie unter Windows),
/// Netzlaufzeit-Schwankungen und 20-ms-Wiedergabetakt betrieben. Geprueft
/// wird das tatsaechlich ausgegebene Audio - das, was eine externe SSTV-App
/// oder Direwolf am Lautsprecher bzw. Funkgeraet hoert.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
  });

  test('Sende-Takt folgt der Uhr: zu lange Wartezeiten holen sich auf', () {
    // 50 Frames, jede Wartezeit 15 ms zu lang
    var elapsed = Duration.zero;
    var sent = 0;
    for (var i = 0; i < 50; i++) {
      sent += AppConfig.frameSamples;
      final wait = RadioController.digitalSendDelay(sent, elapsed);
      if (wait > Duration.zero) {
        elapsed += wait + const Duration(milliseconds: 15);
      }
    }
    // 1 s Signal ist nach gut 1 s raus (nicht nach 50 * 35 ms = 1,75 s)
    expect(elapsed.inMilliseconds, lessThan(1000));
  });

  for (final mode in [SstvMode.martin1, SstvMode.robot36]) {
    test('SSTV ${mode.label} über das Netz: Wiedergabe ohne Lücken', () async {
      final frames = await SstvModem.encodeImage(
        await _png(SstvModem.imageHeight(mode)),
        mode,
      ).toList();
      final result = await simulate(
        frames: frames,
        channel: 25,
        modulation: AudioPacket.sstvLinearPcmModulation,
      );
      expect(result.gaps, 0, reason: 'eingefügte Stille');
      final played = Int16List.fromList(result.played);
      final lossless = SstvModem.decode(_join(frames), mode)!;
      final decoded = SstvModem.decode(played, mode);
      expect(decoded, isNotNull);
      expect(decoded!.rgba, lossless.rgba);
    });
  }

  for (final text in ['Hallo', 'Testnachricht ' * 16]) {
    test(
      'Packet Radio (${text.length} Zeichen) über das Netz: gültiger Rahmen',
      () async {
        final pcm = PacketRadioModem.modulate(
          from: 'DH9YAP',
          to: 'CQ',
          text: text,
        );
        final result = await simulate(
          frames: _chunks(pcm),
          channel: 24,
          modulation: AudioPacket.packetRadioLinearPcmModulation,
        );
        expect(result.gaps, 0, reason: 'eingefügte Stille');
        final message = PacketRadioModem.decodePcm(
          Int16List.fromList(result.played),
        );
        expect(message?.text, text);
        expect(message?.from, 'DH9YAP');
      },
    );
  }

  test('Gateway: SSTV geht lückenlos aufs Funkgerät', () async {
    final frames = await SstvModem.encodeImage(
      await _png(SstvModem.imageHeight(SstvMode.robot36)),
      SstvMode.robot36,
    ).toList();
    final result = await simulate(
      frames: frames,
      channel: 25,
      modulation: AudioPacket.sstvLinearPcmModulation,
      gateway: true,
    );
    expect(result.gaps, 0, reason: 'eingefügte Stille');
    final decoded = SstvModem.decode(
      Int16List.fromList(result.played),
      SstvMode.robot36,
    );
    expect(decoded, isNotNull);
  });
}

class SimulationResult {
  SimulationResult(this.played, this.gaps);

  /// Ausgegebenes Audio ab dem ersten Signal-Sample
  final List<int> played;

  /// Abweichende Samples gegenueber dem Original (eingefuegte Stille)
  final int gaps;
}

/// Simuliert Senden, Netz und Wiedergabe. [oldPacing]: frueherer Takt
/// (Summe einzelner 20-ms-Wartezeiten) zum Vergleich.
Future<SimulationResult> simulate({
  required List<Int16List> frames,
  required int channel,
  required int modulation,
  bool gateway = false,
  bool oldPacing = false,
  double maxOvershootMs = 16,
  double maxJitterMs = 120,
  int seed = 7,
}) async {
  final random = math.Random(seed);
  final state = _State(channel: channel, gateway: gateway);
  final mqtt = MqttService();
  final engine = AudioEngine(mqtt, state);
  final output = <int>[];
  engine.debugOutput = output.addAll;

  // Sender: Sendezeitpunkte nach Uhr-Takt mit zu langen Wartezeiten
  final arrivals = <double>[];
  var sendMs = 0.0;
  var sent = 0;
  var lastArrival = 0.0;
  for (final frame in frames) {
    // Netz: Reihenfolge bleibt erhalten (TCP), Laufzeit schwankt
    final arrival = gateway
        ? sendMs
        : math.max(lastArrival, sendMs + random.nextDouble() * maxJitterMs);
    arrivals.add(arrival);
    lastArrival = arrival;
    sent += frame.length;
    final overshoot = random.nextDouble() * maxOvershootMs;
    if (oldPacing) {
      sendMs += frame.length * 1000 / AppConfig.audioRate + overshoot;
    } else {
      final wait = RadioController.digitalSendDelay(
        sent,
        Duration(microseconds: (sendMs * 1000).round()),
      );
      if (wait > Duration.zero) {
        sendMs += wait.inMicroseconds / 1000 + overshoot;
      }
    }
  }

  // Wiedergabe im 20-ms-Takt
  final totalSamples = frames.fold<int>(0, (n, f) => n + f.length);
  var next = 0;
  var seq = 0;
  for (var tick = 0; ; tick++) {
    final now = tick * 20.0;
    while (next < frames.length && arrivals[next] <= now) {
      if (gateway) {
        engine.queueDigitalTxSamples(
          channel: channel,
          modulation: modulation,
          samples: frames[next],
        );
      } else {
        engine.debugReceive(
          AudioPacket(
            sender: 0x1234,
            channel: channel,
            modulation: modulation,
            antennaDb: 0,
            seq: seq++ & 0xffff,
            payload: AudioPacket.encodeLinearPcm(frames[next]),
          ).toBytes(),
        );
      }
      next++;
      // Kurze Sendung ganz angekommen: Sendepause real vergehen lassen
      if (next == frames.length) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    engine.debugTick();
    final start = output.indexWhere((s) => s != 0);
    if (next == frames.length &&
        start >= 0 &&
        output.length - start >= totalSamples + 1600) {
      break;
    }
    if (tick > 40 * 60 * 50) fail('Simulation läuft nicht zu Ende');
  }
  final original = <int>[for (final f in frames) ...f];
  final start = output.indexWhere((s) => s != 0);
  final firstSignal = original.indexWhere((s) => s != 0);
  final played = output.sublist(start - firstSignal);
  var gaps = 0;
  for (var i = 0; i < original.length; i++) {
    // Gateway skaliert mit 32767/32768: +-1
    if ((played[i] - original[i]).abs() > 1) gaps++;
  }
  return SimulationResult(played.sublist(0, original.length), gaps);
}

List<Int16List> _chunks(Int16List pcm) => [
  for (var o = 0; o < pcm.length; o += AppConfig.frameSamples)
    Int16List.sublistView(
      pcm,
      o,
      math.min(o + AppConfig.frameSamples, pcm.length),
    ),
];

Int16List _join(List<Int16List> frames) =>
    Int16List.fromList([for (final f in frames) ...f]);

Future<Uint8List> _png(int height) async {
  final pixels = Uint8List(320 * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < 320; x++) {
      final o = (y * 320 + x) * 4;
      pixels[o] = x * 255 ~/ 319;
      pixels[o + 1] = y * 255 ~/ (height - 1);
      pixels[o + 2] = ((x ~/ 16 + y ~/ 16) % 2) * 200;
      pixels[o + 3] = 255;
    }
  }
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

class _State implements RadioAudioState {
  _State({required this.channel, required this.gateway});

  @override
  final int channel;
  final bool gateway;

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
  bool get gatewayEnabled => gateway;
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
