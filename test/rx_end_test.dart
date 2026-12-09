
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/audio/audio_engine.dart';
import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/config/app_config.dart';
import 'package:cb_funk/models/enums.dart';
import 'package:cb_funk/services/mqtt_service.dart';

/// Empfangsende (z. B. SVXLink-Bruecke auf Kanal 11): S-Meter und
/// Spektrum-Balken muessen nach dem Durchgang von selbst zuruecklaufen.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
  });

  Uint8List packet(int sender, int samples, {int seq = 0}) => AudioPacket(
    sender: sender,
    channel: 11,
    modulation: Modulation.fm.index,
    antennaDb: 0,
    seq: seq,
    payload: Uint8List(samples)..fillRange(0, samples, 0x55),
  ).toBytes();

  Future<void> runTicks(AudioEngine engine, int n) async {
    for (var i = 0; i < n; i++) {
      engine.debugTick();
    }
  }

  for (final gateway in [false, true]) {
    final label = gateway ? 'Gateway' : 'Funkbetrieb';
    test(
      '$label: kurzer Rest am Durchgangsende hält den Empfang nicht fest',
      () async {
        final engine = AudioEngine(MqttService(), _State(gateway: gateway));
        var level = 0.0;
        engine.onLevel = (v) => level = v;
        engine.debugOutput = (_) {};
        // normaler Durchgang: 0,4 s Sprache
        for (var i = 0; i < 20; i++) {
          engine.debugReceive(packet(0x1111, AppConfig.frameSamples, seq: i));
        }
        await runTicks(engine, 5);
        expect(engine.rxActive, isTrue);
        await runTicks(engine, 30);
        await Future<void>.delayed(const Duration(milliseconds: 350));
        await runTicks(engine, 40);
        expect(engine.rxActive, isFalse);
        // danach ein einzelner kurzer Schnipsel unter dem Vorpuffer (60 ms),
        // z. B. Ausklingen/Quittung der Bruecke - dann nichts mehr
        engine.debugReceive(packet(0x2222, AppConfig.frameSamples ~/ 2));
        await runTicks(engine, 2);
        expect(engine.rxActive, isTrue);
        // keine Pakete mehr: nach > 300 ms muss der Empfang enden
        await Future<void>.delayed(const Duration(milliseconds: 350));
        await runTicks(engine, 40);
        expect(engine.rxActive, isFalse, reason: 'Sprecher bleibt hängen');
        if (!gateway) expect(level, 0, reason: 'S-Meter bleibt oben');
      },
    );
  }

  test(
    'Leerpakete ohne Ton zählen nicht als Empfang (Parser verwirft sie)',
    () async {
      final engine = AudioEngine(MqttService(), _State());
      engine.debugOutput = (_) {};
      engine.debugReceive(packet(0x3333, 0));
      expect(engine.rxActive, isFalse);
    },
  );

  test('Normaler Durchgang wird weiterhin vollständig abgespielt', () async {
    final engine = AudioEngine(MqttService(), _State());
    final out = <int>[];
    engine.debugOutput = out.addAll;
    for (var i = 0; i < 10; i++) {
      engine.debugReceive(packet(0x1111, AppConfig.frameSamples, seq: i));
    }
    await runTicks(engine, 12);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await runTicks(engine, 3);
    expect(engine.rxActive, isFalse);
    // 10 Frames Sprache kamen an und wurden ausgegeben
    final voiced = out.where((s) => s != 0).length;
    expect(voiced, greaterThan(AppConfig.frameSamples * 9));
  });
}

class _State implements RadioAudioState {
  _State({this.gateway = false});

  @override
  int channel = 11;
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
