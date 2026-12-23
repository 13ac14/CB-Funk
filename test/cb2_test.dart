import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/audio/mulaw.dart';
import 'package:cb_funk/platform/win_secret.dart';
import 'package:cb_funk/services/cb2/cb2_protocol.dart';
import 'package:cb_funk/services/cb2/cb2_settings.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/zello/opus_codec.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_mqtt_ws_broker.dart';

final String _opusDll =
    '${Directory.current.path}\\build\\windows\\x64\\runner\\Release\\opus.dll';

Uint8List _voice(
  MqttService m,
  int channel,
  int n, {
  int mod = 0,
  double amp = 9000,
}) {
  final payload = Uint8List(160);
  for (var i = 0; i < 160; i++) {
    final t = (n * 160 + i) / 8000;
    payload[i] = MuLaw.encode((math.sin(2 * math.pi * 700 * t) * amp).round());
  }
  return AudioPacket(
    sender: m.senderId,
    channel: channel,
    modulation: mod,
    antennaDb: 0,
    seq: n,
    payload: payload,
  ).toBytes();
}

/// Frequenz ueber Nulldurchgaenge
double _pitch(List<int> pcm) {
  var crossings = 0;
  for (var i = 1; i < pcm.length; i++) {
    if (pcm[i - 1] < 0 && pcm[i] >= 0) crossings++;
  }
  return crossings * 8000 / pcm.length;
}

Future<void> _until(bool Function() ok, {int seconds = 8}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('Zeit abgelaufen');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _ms(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    OpusLibrary.path = _opusDll;
    MqttService.cb2OpusPath = _opusDll;
  });

  group('Format', () {
    test('Mitgelesener Kopf wird richtig zerlegt und gleich gebaut', () {
      // Kopf einer Web-App-Sendung: FM, Nummer 0x0069, Wert 01 00
      final raw = Uint8List.fromList([1, 0, 0, 0x69, 1, 0, 0x08, 0xB2]);
      final p = Cb2Packet.parse(raw)!;
      expect((p.end, p.modulation, p.seq), (false, 0, 0x69));
      expect(p.opus, [0x08, 0xB2]);
      expect(p.toBytes(), raw);
    });

    test('Ende-Paket hat nur den Kopf', () {
      final p = Cb2Packet.parse(
        Uint8List.fromList([2, 1, 0xC3, 0x3F, 3, 0x12]),
      )!;
      expect((p.end, p.modulation, p.seq), (true, 1, 0xC33F));
      expect(p.toBytes().length, 6);
    });

    test('Muell wird verworfen', () {
      expect(Cb2Packet.parse(Uint8List(0)), isNull);
      expect(Cb2Packet.parse(Uint8List.fromList([1, 0, 0, 0, 0, 0])), isNull);
      expect(
        Cb2Packet.parse(Uint8List.fromList([9, 0, 0, 0, 0, 0, 8])),
        isNull,
      );
      expect(Cb2Presence.parse(utf8.encode('{"ch":81}')), isNull);
      expect(Cb2Presence.parse(utf8.encode('kein json')), isNull);
      expect(Cb2Topics.parseVoice('chwi/k/abc/a/80/x'), isNull);
      expect(Cb2Topics.parseVoice('chwi/a/81/x'), isNull);
    });

    test('Platzhalter "Station" gilt nicht als Rufzeichen', () {
      final p = Cb2Presence.parse(
        utf8.encode('{"ch":31,"name":"Station","tx":true,"ant":6.4}'),
      )!;
      expect((p.channel, p.name, p.transmitting), (31, '', true));
    });

    test('Eigene Anwesenheit verraet nie den Standort', () {
      final json =
          jsonDecode(
                utf8.decode(
                  const Cb2Presence(
                    channel: 5,
                    name: '13CB1',
                    transmitting: false,
                  ).toBytes(),
                ),
              )
              as Map;
      expect(json['lat'], isNull);
      expect(json['lon'], isNull);
      expect((json['ch'], json['name'], json['tx']), (5, '13CB1', false));
    });
  });

  group('Zugangsdaten', () {
    test('eigene Daten werden verschluesselt gespeichert', () async {
      const server = Cb2Server(
        url: 'wss://beispiel.invalid/mqtt',
        user: 'nutzer',
        password: 'streng-geheim',
      );
      expect(await Cb2Settings.save(server, 7), isTrue);
      final p = await SharedPreferences.getInstance();
      final stored = p.getString('cb2Override')!;
      expect(stored, startsWith('dpapi:'));
      expect(stored, isNot(contains('streng-geheim')));
      expect(await Cb2Settings.load(7), server);
      expect(await Cb2Settings.load(8), isNull, reason: 'Neueres gilt');
      expect(await Cb2Settings.load(7), isNull, reason: 'verfallen');
    });

    test(
      'Daten aus den Testversionen 1.4.41 bis 1.4.43 stoeren nicht',
      () async {
        SharedPreferences.setMockInitialValues({
          'cb2Server': 'dpapi:alt',
          'cb2Override': WinSecret.protect('{"url":"wss://alt","basis":{}}')!,
        });
        expect(await Cb2Settings.load(0), isNull);
        final p = await SharedPreferences.getInstance();
        expect(p.getKeys(), isEmpty);
      },
    );

    test('Adresse wird geprueft', () {
      expect(Cb2Server.urlProblem('wss://mqtt.example/x'), isNull);
      expect(Cb2Server.urlProblem('https://mqtt.example'), isNotNull);
      expect(Cb2Server.urlProblem(''), isNotNull);
    });
  });

  group('Verbindung (nachgebauter Server)', () {
    late FakeMqttWsBroker broker;
    late MqttService a, b;

    Cb2Server server([String password = 'geheim']) =>
        Cb2Server(url: broker.url, user: 'test', password: password);

    Future<void> join(MqttService m, int channel) async {
      m.joinChannel(channel);
      await m.switchNetwork(FunkNet.cb2, server: server());
      await _until(() => m.state == LinkState.online);
    }

    setUp(() async {
      broker = await FakeMqttWsBroker.start();
      a = MqttService()..localCallSign = '13CBA';
      b = MqttService()..localCallSign = '13CBB';
    });

    tearDown(() async {
      a.dispose();
      b.dispose();
      await broker.stop();
    });

    /// [a] spricht [packets] Pakete, Rueckgabe: was [b] gehoert hat
    Future<List<AudioPacket>> talk(
      int channel,
      int packets, {
      int mod = 0,
    }) async {
      final heard = <AudioPacket>[];
      final sub = b.audioStream.listen((d) => heard.add(AudioPacket.parse(d)!));
      final ended = b.ctlStream.firstWhere((m) => m['ptt'] == false);
      a.publishPtt(channel, true, 0);
      for (var n = 0; n < packets; n++) {
        a.publishAudio(_voice(a, channel, n, mod: mod));
      }
      a.publishPtt(channel, false, 0);
      await ended.timeout(const Duration(seconds: 5));
      await _ms(20);
      await sub.cancel();
      return heard;
    }

    test('Senden und Empfangen: gleiche Dauer, gleiche Tonhoehe', () async {
      await join(a, 11);
      await join(b, 11);
      await _ms(100);
      final heard = await talk(11, 100, mod: 1);
      expect(heard.length, 100);
      expect(heard.every((p) => p.payload.length == 160), isTrue);
      expect(heard.every((p) => p.channel == 11 && p.modulation == 1), isTrue);
      final pcm = [
        for (final p in heard.skip(20)) ...p.payload.map(MuLaw.decode),
      ];
      expect(_pitch(pcm), closeTo(700, 15));
      final rms = math.sqrt(
        pcm.fold<double>(0, (s, x) => s + x * x) / pcm.length,
      );
      expect(rms, closeTo(9000 / math.sqrt2, 1500));

      // Auf der Leitung: Kopf wie die Web-App, Opus 20 ms mono, dann Ende
      final wire = broker.published
          .where((m) => m.$1.startsWith('chwi/a/11/'))
          .toList();
      expect(wire.length, 101);
      expect(wire.every((m) => !m.$3), isTrue);
      for (final m in wire.take(100)) {
        expect([m.$2[0], m.$2[1], m.$2[4], m.$2[5]], [1, 1, 1, 0]);
        expect(m.$2[6], 0x08, reason: 'Opus: Sprache, 20 ms, mono');
      }
      expect(wire.last.$2.length, 6);
      expect(wire.last.$2[0], 2);
      final first = Cb2Packet.parse(wire.first.$2)!.seq;
      expect([
        for (final m in wire) (Cb2Packet.parse(m.$2)!.seq - first) & 0xFFFF,
      ], List.generate(101, (i) => i));
    });

    test('Alle Kanaele 1-80 schalten in beide Richtungen sauber', () async {
      await join(a, 1);
      await join(b, 1);
      for (var ch = 1; ch <= 80; ch++) {
        a.joinChannel(ch);
        b.joinChannel(ch);
        final topic = 'chwi/a/$ch/+';
        await _until(
          () => broker.clients.every(
            (c) =>
                c.filters.where((f) => f.startsWith('chwi/a/')).join() == topic,
          ),
        );
        final heard = await talk(ch, 12);
        expect(heard.length, 12, reason: 'Kanal $ch');
        expect(heard.every((p) => p.channel == ch), isTrue);
      }
      final topics = broker.published
          .where((m) => m.$1.startsWith('chwi/a/'))
          .map((m) => m.$1.split('/')[2])
          .toSet();
      expect(topics.length, 80);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('Fremder Kanal bleibt stumm, Suchlauf hoert alle', () async {
      await join(b, 5);
      final heard = <AudioPacket>[];
      b.audioStream.listen((d) => heard.add(AudioPacket.parse(d)!));
      await join(a, 6);
      Future<void> speak() async {
        a.publishPtt(6, true, 0);
        for (var n = 0; n < 15; n++) {
          a.publishAudio(_voice(a, 6, n));
        }
        a.publishPtt(6, false, 0);
        await _ms(500);
      }

      await speak();
      expect(heard, isEmpty);
      b.setScan(true);
      await _ms(100);
      await speak();
      expect(heard.length, 15);
      expect(heard.first.channel, 6);
    });

    test('Kurze Stoerimpulse und Stille bleiben stumm (Entprellung)', () async {
      await join(a, 11);
      await join(b, 11);
      await _ms(100);
      final heard = <AudioPacket>[];
      final talking = <Map<String, dynamic>>[];
      b.audioStream.listen((d) => heard.add(AudioPacket.parse(d)!));
      b.ctlStream.where((m) => m['ptt'] == true).listen(talking.add);

      Future<void> burst(int packets, {double amp = 9000}) async {
        a.publishPtt(11, true, 0);
        for (var n = 0; n < packets; n++) {
          a.publishAudio(_voice(a, 11, n, amp: amp));
        }
        a.publishPtt(11, false, 0);
        await _ms(700);
      }

      // Kurzer Impuls (100 ms) und laengere Stille: weder Ton noch Anzeige
      await burst(5);
      await burst(30, amp: 0);
      expect(heard, isEmpty);
      expect(talking, isEmpty);
      expect(b.activeTalkerCallSign, isNull);
      expect(b.spectrumLevels[10], lessThan(0.01));

      // Echter Durchgang: vollstaendig hoerbar und angezeigt
      await burst(20);
      expect(heard.length, 20);
      expect(talking, isNotEmpty);
    });

    test('Kurzes Flackern in der Anwesenheit schlaegt nicht an', () async {
      await join(a, 11);
      var peak = 0.0;
      broker.publish(
        'chwi/p/bruecke',
        utf8.encode('{"ch":11,"name":"Bruecke","tx":false}'),
        retain: true,
      );
      await _until(() => a.stationCallSigns('13CBA').contains('BRUECKE'));
      broker.publish(
        'chwi/p/bruecke',
        utf8.encode('{"ch":11,"name":"Bruecke","tx":true}'),
        retain: true,
      );
      for (var i = 0; i < 20; i++) {
        peak = math.max(peak, a.spectrumLevels[10]);
        await _ms(10);
      }
      broker.publish(
        'chwi/p/bruecke',
        utf8.encode('{"ch":11,"name":"Bruecke","tx":false}'),
        retain: true,
      );
      for (var i = 0; i < 100; i++) {
        peak = math.max(peak, a.spectrumLevels[10]);
        if (a.activeTalkerCallSign != null) fail('Sprecher angezeigt');
        await _ms(10);
      }
      expect(peak, lessThan(0.01));
    });

    test('Stationsliste, Spektrum und Abmeldung', () async {
      broker.publish(
        'chwi/p/fremd1',
        utf8.encode('{"ch":11,"name":"Nordlicht","tx":false}'),
        retain: true,
      );
      await join(a, 11);
      await _until(() => a.stationCallSigns('13CBA').contains('NORDLICHT'));
      broker.publish(
        'chwi/p/fremd2',
        utf8.encode('{"ch":40,"name":"Station","tx":true}'),
        retain: true,
      );
      await _until(() => a.spectrumLevels[39] > 0.5);
      broker.publish(
        'chwi/p/fremd2',
        utf8.encode('{"ch":40,"name":"Station","tx":false}'),
        retain: true,
      );
      await _until(() => a.spectrumLevels[39] < 0.01);
      final own = broker.retained.keys.where((t) => !t.contains('fremd'));
      expect(own.length, 1);
      await a.switchNetwork(FunkNet.cb2, server: server('falsch'));
      await _until(() => broker.online == 0);
      await _until(
        () => broker.retained.keys.where((t) => !t.contains('fremd')).isEmpty,
      );
    });

    test('Falsches Passwort: offline statt Dauerfeuer', () async {
      a.joinChannel(1);
      await a.switchNetwork(FunkNet.cb2, server: server('falsch'));
      await _ms(1500);
      expect(a.state, isNot(LinkState.online));
      await _until(() => a.state == LinkState.offline, seconds: 20);
      final tries = broker.logins.length;
      for (var i = 0; i < 10; i++) {
        await a.reconnectIfDisconnected();
        await _ms(50);
      }
      expect(broker.logins.length, tries);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('Nur Sprache der eigenen Station geht hinaus', () async {
      await join(a, 25);
      a.publishPtt(25, true, 0);
      final data = AudioPacket.parse(_voice(a, 25, 0))!;
      AudioPacket copy({int? sender, int? modulation, int? channel}) =>
          AudioPacket(
            sender: sender ?? data.sender,
            channel: channel ?? 25,
            modulation: modulation ?? 0,
            antennaDb: 0,
            seq: 0,
            payload: data.payload,
          );
      a.publishAudio(copy(sender: 4711).toBytes()); // Bruecke
      a.publishAudio(copy(modulation: 6).toBytes()); // SSTV
      a.publishAudio(copy(channel: 24).toBytes()); // alter Kanal
      a.publishPtt(25, false, 0);
      await _ms(500);
      final wire = broker.published.where((m) => m.$1.startsWith('chwi/a/'));
      expect(wire.length, 1);
      expect(wire.single.$2[0], 2); // nur das Ende-Paket
    });

    test('Roger-Piep nach dem Loslassen kommt vor dem Ende-Paket', () async {
      await join(a, 11);
      a.publishPtt(11, true, 0);
      a.publishAudio(_voice(a, 11, 0));
      a.publishPtt(11, false, 0);
      for (var n = 1; n <= 10; n++) {
        await _ms(20);
        a.publishAudio(_voice(a, 11, n));
      }
      await _ms(500);
      final wire = broker.published
          .where((m) => m.$1.startsWith('chwi/a/'))
          .toList();
      expect(wire.length, 12);
      expect(wire.last.$2[0], 2);
    });

    test(
      'Umschalten: altes Netz verstummt sofort, nichts laeuft nach',
      () async {
        await join(a, 11);
        final heard = <Uint8List>[];
        a.audioStream.listen(heard.add);
        a.publishPtt(11, true, 0);
        final second = await FakeMqttWsBroker.start();
        addTearDown(second.stop);
        final done = a.switchNetwork(
          FunkNet.cb2,
          server: Cb2Server(url: second.url, user: 'x', password: 'geheim'),
        );
        await done;
        await _until(() => a.state == LinkState.online);
        // Nachlauf der alten Sendung darf nicht ins neue Netz
        a.publishAudio(_voice(a, 11, 1));
        broker.publish('chwi/a/11/fremd', [1, 0, 0, 1, 1, 0, 8, 0]);
        await _ms(300);
        expect(heard, isEmpty);
        expect(broker.online, 0);
        expect(second.online, 1);
        expect(
          second.published.where((m) => m.$1.startsWith('chwi/a/')),
          isEmpty,
        );
      },
    );

    test('Ohne Serverdaten bleibt CB 1 aktiv', () async {
      await expectLater(
        a.switchNetwork(FunkNet.cb2, connect: false),
        throwsStateError,
      );
      expect(a.network, FunkNet.cb1);
    });
  });
}
