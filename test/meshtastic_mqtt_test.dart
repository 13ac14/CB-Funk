import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/services/meshtastic/mesh_connection.dart';
import 'package:cb_funk/services/meshtastic/mesh_crypto.dart';
import 'package:cb_funk/services/meshtastic/mesh_history.dart';
import 'package:cb_funk/services/meshtastic/mesh_mqtt.dart';
import 'package:cb_funk/services/meshtastic/mesh_proto.dart';
import 'package:cb_funk/services/meshtastic/mesh_service.dart';

const int _me = 0x1a2b3c4d;
const int _juergen = 0x0ac9e374;
const int _lengerich = 0x6c7411c0;

/// Nur zum Testen: privater Kanal mit eigenem 32-Byte-Schluessel
final String _privatePsk = base64.encode(List<int>.generate(32, (i) => i * 7));

MeshMqttSettings _settings(int port, {String user = '', String pass = ''}) =>
    MeshMqttSettings(
      host: '127.0.0.1',
      port: port,
      username: user,
      password: pass,
      root: 'msh/2',
      channels: [
        const MeshMqttChannel(name: 'LongFast', psk: 'AQ=='),
        MeshMqttChannel(name: 'Funknetz-d', psk: _privatePsk),
      ],
    );

final Map<String, MeshChannelKey> _keys = {
  'LongFast': MeshChannelKey.fromBase64('AQ=='),
  'Funknetz-d': MeshChannelKey.fromBase64(_privatePsk),
};

void main() {
  group('Schlüssel und Verschlüsselung', () {
    test('PSK-Ableitung wie in der Firmware, Kanal-Hash', () {
      final longFast = MeshChannelKey.fromBase64('AQ==');
      expect(longFast.key, MeshChannelKey.defaultKey);
      // Bekannter Meshtastic-Wert: LongFast mit Standardschluessel = 8
      expect(longFast.hashFor('LongFast'), 8);
      expect(MeshChannelKey.fromBase64('Ag==').key!.last, 0x02);
      expect(MeshChannelKey.fromBase64('').encrypted, isFalse);
      expect(MeshChannelKey.fromBase64('AA==').encrypted, isFalse);
      expect(MeshChannelKey.fromBase64(_privatePsk).key, hasLength(32));
      // Kurze Schluessel werden auf 16 Byte aufgefuellt
      expect(MeshChannelKey.fromPsk([1, 2, 3]).key, hasLength(16));
      expect(
        () => MeshChannelKey.fromBase64('kein base64!'),
        throwsFormatException,
      );
      expect(
        () => MeshChannelKey.fromPsk(List<int>.filled(33, 1)),
        throwsFormatException,
      );
    });

    test('AES-CTR stimmt mit unabhängiger .NET-Rechnung überein', () {
      // Erzeugt mit System.Security.Cryptography.Aes (ECB-Schluesselstrom,
      // 128-Bit-Zaehler), Nonce = ID (u64 LE) + Absender (u32 LE) + 0
      final plain = utf8.encode('Moin aus CB-Funk über MQTT – Test 1234567890');
      const expected = [
        0xd5, 0x80, 0x51, 0x52, 0xe5, 0x17, 0x3e, 0x60, 0xe5, 0x71, 0xe4, //
        0xea, 0xd4, 0xca, 0x77, 0xa5, 0x5d, 0xd6, 0x64, 0x4e, 0x3c, 0xff,
        0x05, 0xa0, 0x74, 0x96, 0xa8, 0xee, 0x51, 0xe4, 0x77, 0xcd, 0x66,
        0x80, 0x3a, 0x2e, 0x65, 0x53, 0x05, 0x96, 0xfc, 0x21, 0x1d, 0xb1,
        0x91, 0x4d, 0xc8,
      ];
      final key = MeshChannelKey.fromBase64('AQ==');
      final cipher = key.crypt(
        from: 0x12345678,
        packetId: 0x0a0b0c0d,
        data: plain,
      );
      expect(cipher.toList(), expected);
      expect(
        key.crypt(from: 0x12345678, packetId: 0x0a0b0c0d, data: cipher),
        plain,
      );
    });
  });

  group('Paketformat', () {
    test('Senden → Empfangen (verschlüsselt), falscher Schlüssel/Kanal', () {
      final bytes = MeshMqttCodec.encode(
        channelName: 'Funknetz-d',
        key: _keys['Funknetz-d']!,
        gatewayId: meshNodeId(_me),
        from: _me,
        to: _juergen,
        id: 4711,
        portnum: meshPortText,
        payload: utf8.encode('Hallo Jürgen'),
        wantAck: true,
      );
      final p = MeshMqttCodec.decode(bytes, _keys)!;
      expect(p.channelId, 'Funknetz-d');
      expect(p.gatewayId, '!1a2b3c4d');
      expect((p.from, p.to, p.id, p.portnum), (_me, _juergen, 4711, 1));
      expect(utf8.decode(p.payload), 'Hallo Jürgen');
      expect(
        (p.hopLimit, p.hopStart, p.wantAck, p.encrypted),
        (3, 3, true, true),
      );
      // Rohformat: verschluesselt, Kanal-Hash gesetzt, kein Klartext
      final packet = readProto(bytes).firstWhere((f) => f.number == 1).fields;
      expect(packet.any((f) => f.number == 4), isFalse);
      expect(
        packet.firstWhere((f) => f.number == 3).value,
        _keys['Funknetz-d']!.hashFor('Funknetz-d'),
      );
      // Ohne passenden Schluessel nicht lesbar
      expect(
        MeshMqttCodec.decode(bytes, {'LongFast': _keys['LongFast']!}),
        isNull,
      );
      expect(
        MeshMqttCodec.decode(bytes, {
          'Funknetz-d': MeshChannelKey.fromBase64('Ag=='),
        }),
        isNull,
      );
    });

    test('Unverschlüsselt vom Gateway (wie am echten Broker beobachtet)', () {
      final bytes = _gatewayPacket(
        from: _juergen,
        id: 77,
        text: 'Moin aus Lengerich',
        gateway: _lengerich,
      );
      final p = MeshMqttCodec.decode(bytes, _keys)!;
      expect(utf8.decode(p.payload), 'Moin aus Lengerich');
      expect((p.encrypted, p.hopsAway), (false, 2));
    });

    test('Einstellungen: Prüfung und geschützte Ablage', () {
      expect(_settings(1883).problem, isNull);
      expect(
        _settings(1883).copyWith(channels: const []).problem,
        'Kein Kanal eingetragen',
      );
      expect(
        _settings(1883)
            .copyWith(
              channels: const [MeshMqttChannel(name: 'X', psk: 'kaputt!')],
            )
            .problem,
        contains('Base64'),
      );
      expect(
        _settings(1883)
            .copyWith(
              channels: const [
                MeshMqttChannel(name: 'A', psk: 'AQ=='),
                MeshMqttChannel(name: 'A', psk: 'AQ=='),
              ],
            )
            .problem,
        contains('doppelt'),
      );
      expect(_settings(1883).copyWith(root: 'msh/#').problem, isNotNull);
      expect(_settings(1883).copyWith(root: '/msh/2/').cleanRoot, 'msh/2');
      String protect(String s) =>
          'X${String.fromCharCodes(s.runes.toList().reversed)}';
      String unprotect(String s) => s.isEmpty
          ? ''
          : String.fromCharCodes(s.substring(1).runes.toList().reversed);
      final stored = jsonEncode(
        _settings(1883, pass: 'geheim').toJson(protect),
      );
      expect(stored, isNot(contains(_privatePsk)));
      expect(stored, isNot(contains('geheim')));
      final back = MeshMqttSettings.fromJson(
        jsonDecode(stored) as Map<String, dynamic>,
        unprotect,
      );
      expect(back.channels, _settings(1883).channels);
      expect(back.password, 'geheim');
      expect(back.root, 'msh/2');
    });
  });

  group('Verbindung (nachgebauter Broker)', () {
    late _FakeBroker broker;
    setUp(() async => broker = await _FakeBroker.start());
    tearDown(() => broker.stop());

    MeshMqttLink link({bool announce = true, MeshMqttSettings? settings}) =>
        MeshMqttLink(
          settings: settings ?? _settings(broker.port),
          nodeNum: _me,
          longName: 'DO1ABC CB-Funk',
          shortName: 'DO1A',
          announce: announce,
          connectTimeout: const Duration(seconds: 3),
        );

    test('Anmelden, Kanäle abonnieren, Namen bekannt geben', () async {
      final l = link();
      final setup = await l.open();
      expect(setup.whereType<MeshMyInfo>().single.nodeNum, _me);
      expect(
        setup.whereType<MeshChannelInfo>().map(
          (c) => (c.index, c.name, c.role),
        ),
        [(0, 'LongFast', 1), (1, 'Funknetz-d', 2)],
      );
      await _until(() => broker.subscriptions.length == 2);
      expect(broker.subscriptions, {
        'msh/2/2/e/LongFast/+',
        'msh/2/2/e/Funknetz-d/+',
      });
      expect(broker.clientIds.single, startsWith('cbfunk_1a2b3c4d_'));
      expect(broker.lastUser, isNull); // ohne Anmeldung
      // NodeInfo auf dem Hauptkanal, verschluesselt, mit Rufzeichen-Namen
      await _until(() => broker.published.isNotEmpty);
      final (topic, bytes) = broker.published.first;
      expect(topic, 'msh/2/2/e/LongFast/!1a2b3c4d');
      final p = MeshMqttCodec.decode(bytes, _keys)!;
      expect((p.portnum, p.to, p.encrypted), (4, meshBroadcast, true));
      final user = readProto(p.payload);
      expect(user.firstWhere((f) => f.number == 2).text, 'DO1ABC CB-Funk');
      expect(user.firstWhere((f) => f.number == 3).text, 'DO1A');
      await l.close();
      await _until(() => broker.disconnects == 1);
      expect(await l.done, isNull);
    });

    test('Empfang: doppelt über zwei Gateways nur einmal, privater Kanal, '
        'DM mit Quittung, NodeInfo', () async {
      final l = link(announce: false);
      await l.open();
      final events = <MeshEvent>[];
      l.events.listen(events.add);
      await _until(() => broker.subscriptions.length == 2);

      for (final gw in [0x2ba44630, _lengerich]) {
        broker.inject(
          'msh/2/2/e/LongFast/${meshNodeId(gw)}',
          _gatewayPacket(
            from: _juergen,
            id: 11,
            text: 'CQ LongFast',
            gateway: gw,
          ),
        );
      }
      broker.inject(
        'msh/2/2/e/Funknetz-d/!6c7411c0',
        MeshMqttCodec.encode(
          channelName: 'Funknetz-d',
          key: _keys['Funknetz-d']!,
          gatewayId: '!6c7411c0',
          from: _juergen,
          to: meshBroadcast,
          id: 12,
          portnum: meshPortText,
          payload: utf8.encode('Auf Funknetz-d'),
        ),
      );
      broker.inject(
        'msh/2/2/e/LongFast/!6c7411c0',
        MeshMqttCodec.encode(
          channelName: 'LongFast',
          key: _keys['LongFast']!,
          gatewayId: '!6c7411c0',
          from: _juergen,
          to: _me,
          id: 13,
          portnum: meshPortText,
          payload: utf8.encode('Nur für dich'),
          wantAck: true,
        ),
      );
      broker.inject(
        'msh/2/2/e/LongFast/!6c7411c0',
        MeshMqttCodec.encode(
          channelName: 'LongFast',
          key: _keys['LongFast']!,
          gatewayId: '!6c7411c0',
          from: _juergen,
          to: meshBroadcast,
          id: 14,
          portnum: meshPortNodeInfo,
          payload: MeshMqttCodec.user(
            nodeNum: _juergen,
            longName: 'Jürgen Fürstenau',
            shortName: 'JÜR',
          ),
          hopLimit: 1,
        ),
      );
      await _until(() => events.length >= 4);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final texts = events.whereType<MeshTextPacket>().toList();
      expect(texts.map((t) => (t.text, t.channel, t.to)), [
        ('CQ LongFast', 0, meshBroadcast),
        ('Auf Funknetz-d', 1, meshBroadcast),
        ('Nur für dich', 0, _me),
      ]);
      final info = events.whereType<MeshNodeInfo>().single;
      expect(
        (info.num, info.longName, info.shortName),
        (_juergen, 'Jürgen Fürstenau', 'JÜR'),
      );
      // Quittung an Juergen fuer die Direktnachricht (request_id = 13)
      await _until(() => broker.published.isNotEmpty);
      final ack = MeshMqttCodec.decode(broker.published.last.$2, _keys)!;
      expect(broker.published.last.$1, 'msh/2/2/e/LongFast/!1a2b3c4d');
      expect(
        (ack.portnum, ack.to, ack.requestId),
        (meshPortRouting, _juergen, 13),
      );
      await l.close();
    });

    test('Senden: verschlüsselt ins richtige Thema, Rückspiegelung = '
        'Server-Bestätigung, Quittung vom Empfänger', () async {
      final l = link(announce: false);
      await l.open();
      final events = <MeshEvent>[];
      l.events.listen(events.add);
      await _until(() => broker.subscriptions.length == 2);

      l.sendText(text: 'Moin Funknetz', to: meshBroadcast, channel: 1, id: 501);
      await _until(() => broker.published.isNotEmpty);
      final (topic, bytes) = broker.published.single;
      expect(topic, 'msh/2/2/e/Funknetz-d/!1a2b3c4d');
      final p = MeshMqttCodec.decode(bytes, _keys)!;
      expect(
        (p.from, p.to, p.id, p.wantAck, p.hopLimit),
        (_me, meshBroadcast, 501, false, 3),
      );
      expect(utf8.decode(p.payload), 'Moin Funknetz');
      // Broker spiegelt (wir haben das Thema abonniert) -> Bestaetigung
      await _until(() => events.whereType<MeshRouting>().isNotEmpty);
      final echo = events.whereType<MeshRouting>().single;
      expect((echo.requestId, echo.error, echo.viaMqtt), (501, 0, true));
      expect(events.whereType<MeshTextPacket>(), isEmpty); // nicht als Empfang

      l.sendText(text: 'Direkt', to: _juergen, channel: 0, id: 502);
      await _until(() => broker.published.length == 2);
      expect(
        MeshMqttCodec.decode(broker.published.last.$2, _keys)!.wantAck,
        isTrue,
      );
      // Juergens Node quittiert ueber ein Gateway
      broker.inject(
        'msh/2/2/e/LongFast/!6c7411c0',
        MeshMqttCodec.encode(
          channelName: 'LongFast',
          key: _keys['LongFast']!,
          gatewayId: '!6c7411c0',
          from: _juergen,
          to: _me,
          id: 900,
          portnum: meshPortRouting,
          payload: (ProtoWriter()..uint(3, 0)).toBytes(),
          requestId: 502,
        ),
      );
      await _until(
        () => events.whereType<MeshRouting>().any((r) => r.from == _juergen),
      );
      expect(events.whereType<MeshRouting>().last.requestId, 502);
      expect(
        () => l.sendText(text: 'x', to: meshBroadcast, channel: 5, id: 1),
        throwsArgumentError,
      );
      await l.close();
      expect(
        () => l.sendText(text: 'x', to: meshBroadcast, channel: 0, id: 2),
        throwsStateError,
      );
    });

    test(
      'Fehler: Anmeldung abgelehnt, kein Broker, Einstellungen, Abbruch',
      () async {
        broker.connackCode = 5; // nicht autorisiert
        await expectLater(
          link(
            settings: _settings(broker.port, user: 'u', pass: 'falsch'),
          ).open(),
          throwsA(
            isA<MeshConnectException>().having(
              (e) => e.failure,
              'failure',
              MeshFailure.rejected,
            ),
          ),
        );
        expect(broker.lastUser, 'u');
        broker.connackCode = 0;

        final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final freePort = closed.port;
        await closed.close();
        await expectLater(
          link(settings: _settings(freePort)).open(),
          throwsA(
            isA<MeshConnectException>().having(
              (e) => e.failure,
              'failure',
              anyOf(MeshFailure.refused, MeshFailure.unreachable),
            ),
          ),
        );
        await expectLater(
          link(
            settings: _settings(broker.port).copyWith(channels: const []),
          ).open(),
          throwsA(
            isA<MeshConnectException>().having(
              (e) => e.failure,
              'failure',
              MeshFailure.invalidConfig,
            ),
          ),
        );

        final l = link(announce: false);
        await l.open();
        broker.dropAll();
        expect(
          await l.done.timeout(const Duration(seconds: 5)),
          MeshFailure.lost,
        );
        expect(l.isOpen, isFalse);
      },
    );
  });

  group('Chat-Dienst im MQTT-Modus', () {
    late _FakeBroker broker;
    late Directory dir;
    setUp(() async {
      broker = await _FakeBroker.start();
      dir = await Directory.systemTemp.createTemp('cbfunk_mesh_mqtt_');
      SharedPreferences.setMockInitialValues({'callSign': 'do1abc'});
    });
    tearDown(() async {
      await broker.stop();
      await dir.delete(recursive: true);
    });

    MeshService service() => MeshService(
      history: MeshHistory(directory: dir),
      retryDelays: const [Duration(milliseconds: 200)],
      mqttConnectTimeout: const Duration(seconds: 3),
      protectSecret: (s) => 'enc:${base64.encode(utf8.encode(s))}',
      unprotectSecret: (s) => s.startsWith('enc:')
          ? utf8.decode(base64.decode(s.substring(4)))
          : '',
    );

    test(
      'Umschalten, Einstellungen bleiben (geschützt), feste Kennung',
      () async {
        final mesh = service();
        await mesh.load();
        expect(mesh.mode, MeshMode.wlan);
        expect(mesh.mqtt.host, MeshMqttSettings.defaultHost);
        expect(mesh.mqtt.channels.single.name, 'LongFast');
        expect(mesh.mqttLongName, 'DO1ABC CB-Funk');
        expect(mesh.mqttShortName, 'DO1A');
        final node = mesh.mqttNodeNum;
        expect(node, isNot(0));
        await mesh.setMode(MeshMode.mqtt);
        mesh.setMqtt(_settings(broker.port));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('meshMode'), 'mqtt');
        expect(prefs.getString('meshMqtt'), isNot(contains(_privatePsk)));
        mesh.dispose();

        final again = service();
        await again.load();
        expect(again.mode, MeshMode.mqtt);
        expect(again.mqtt.channels, _settings(broker.port).channels);
        expect(again.mqttNodeNum, node);
        again.dispose();
      },
    );

    test(
      'Verbinden, Empfang, Senden mit Bestätigung, Teilnehmer bleiben',
      () async {
        final mesh = service();
        await mesh.load();
        await mesh.setMode(MeshMode.mqtt);
        mesh.setMqtt(_settings(broker.port));
        await mesh.connect();
        expect(mesh.state, MeshState.connected);
        expect(mesh.status, 'Über MQTT verbunden mit 127.0.0.1');
        expect(mesh.channels.map((c) => mesh.channelLabel(c.index)), [
          'LongFast',
          'Funknetz-d',
        ]);
        expect(mesh.myNode!.label, 'DO1ABC CB-Funk');
        await _until(() => broker.subscriptions.length == 2);
        // NodeInfo beim Verbinden
        await _until(() => broker.published.isNotEmpty);

        broker.inject(
          'msh/2/2/e/LongFast/!6c7411c0',
          MeshMqttCodec.encode(
            channelName: 'LongFast',
            key: _keys['LongFast']!,
            gatewayId: '!6c7411c0',
            from: _juergen,
            to: meshBroadcast,
            id: 21,
            portnum: meshPortNodeInfo,
            payload: MeshMqttCodec.user(
              nodeNum: _juergen,
              longName: 'Jürgen Fürstenau',
              shortName: 'JÜR',
            ),
          ),
        );
        broker.inject(
          'msh/2/2/e/LongFast/!6c7411c0',
          _gatewayPacket(
            from: _juergen,
            id: 22,
            text: 'CQ über MQTT',
            gateway: _lengerich,
          ),
        );
        await _until(() => mesh.messages.isNotEmpty);
        expect(mesh.messages.single.text, 'CQ über MQTT');
        expect(mesh.nameOf(_juergen), 'Jürgen Fürstenau');

        mesh
          ..select(const MeshConversation.channel(1))
          ..send('Moin auf Funknetz-d');
        final id = mesh.messages.last.id;
        await _until(
          () => mesh.delivery[id]?.text == '✓ über MQTT-Server bestätigt',
        );
        final sent = broker.published.last;
        expect(sent.$1, 'msh/2/2/e/Funknetz-d/${meshNodeId(mesh.mqttNodeNum)}');

        // Scan gibt es im MQTT-Betrieb nicht
        await mesh.scan();
        expect(mesh.scanResults, isEmpty);

        await mesh.disconnect();
        expect(mesh.state, MeshState.off);
        await _until(() => broker.disconnects >= 1);
        mesh.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 200));

        // Neustart: Teilnehmer aus dem MQTT-Betrieb sind wieder bekannt
        final again = service();
        await again.load();
        await again.connect();
        expect(again.nodes[_juergen]?.label, 'Jürgen Fürstenau');
        expect(again.messages.map((m) => m.text), [
          'CQ über MQTT',
          'Moin auf Funknetz-d',
        ]);
        await again.disconnect();
        again.dispose();
      },
    );

    test('Fehlertexte, Neuverbinden, Umschalten trennt sauber', () async {
      final mesh = service();
      await mesh.load();
      await mesh.setMode(MeshMode.mqtt);
      mesh.setMqtt(_settings(broker.port).copyWith(channels: const []));
      expect(mesh.status, 'Kein Kanal eingetragen');
      await mesh.connect();
      expect(mesh.state, MeshState.failed);

      broker.connackCode = 4;
      mesh.setMqtt(_settings(broker.port, user: 'x', pass: 'y'));
      await mesh.connect();
      expect(
        mesh.status,
        'Broker lehnt die Anmeldung ab – Benutzername/Passwort prüfen',
      );
      broker.connackCode = 0;

      await mesh.connect();
      expect(mesh.state, MeshState.connected);
      broker.dropAll();
      await _until(() => mesh.state == MeshState.failed);
      expect(mesh.status, startsWith('Verbindung zum Broker verloren'));
      await _until(() => mesh.state == MeshState.connected);
      expect(broker.connections, greaterThanOrEqualTo(3));

      await mesh.setMode(MeshMode.wlan);
      expect(mesh.state, MeshState.off);
      await _until(() => broker.disconnects >= 1);
      expect(mesh.status, 'Noch keine Node-IP eingetragen');
      mesh.dispose();
    });
  });
}

// ---------------------------------------------------------------- Hilfen

Future<void> _until(bool Function() check, {int ms = 5000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!check()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('Bedingung');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Paket so, wie es die Gateways am echten Broker einstellen:
/// unverschluesselt (decoded), ohne Kanalfeld, mit Hop-Angaben
Uint8List _gatewayPacket({
  required int from,
  required int id,
  required String text,
  required int gateway,
}) {
  final data = ProtoWriter()
    ..uint(1, meshPortText)
    ..bytes(2, utf8.encode(text))
    ..uint(9, 1);
  final packet = ProtoWriter()
    ..fixed32(1, from)
    ..fixed32(2, meshBroadcast)
    ..message(4, data)
    ..fixed32(6, id)
    ..uint(9, 3)
    ..uint(15, 5)
    ..uint(21, 1);
  return (ProtoWriter()
        ..message(1, packet)
        ..string(2, 'LongFast')
        ..string(3, meshNodeId(gateway)))
      .toBytes();
}

/// Nachgebauter MQTT-3.1.1-Broker (QoS 0/1): leitet Veroeffentlichungen an
/// alle passenden Abos weiter - auch an den Absender, wie der echte Broker.
class _FakeBroker {
  _FakeBroker._(this._server);

  static Future<_FakeBroker> start() async {
    final b = _FakeBroker._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    b._server.listen(b._accept);
    return b;
  }

  final ServerSocket _server;
  final List<_BrokerClient> _clients = [];
  int connackCode = 0;
  int connections = 0;
  int disconnects = 0;
  String? lastUser;
  final List<String> clientIds = [];
  final Set<String> subscriptions = {};
  final List<(String, Uint8List)> published = [];

  int get port => _server.port;

  void _accept(Socket s) {
    final c = _BrokerClient(s);
    _clients.add(c);
    s.listen(
      (data) {
        c.buffer.addAll(data);
        _drain(c);
      },
      onDone: () {
        _clients.remove(c);
        s.destroy();
      },
      onError: (Object _) => _clients.remove(c),
    );
  }

  void _drain(_BrokerClient c) {
    while (c.buffer.length >= 2) {
      var mult = 1, len = 0, i = 1;
      int b;
      do {
        if (i >= c.buffer.length) return;
        b = c.buffer[i++];
        len += (b & 0x7f) * mult;
        mult *= 128;
      } while (b & 0x80 != 0);
      if (c.buffer.length < i + len) return;
      final type = c.buffer[0];
      final body = Uint8List.fromList(c.buffer.sublist(i, i + len));
      c.buffer.removeRange(0, i + len);
      _handle(c, type, body);
    }
  }

  static String _str(Uint8List b, int at) =>
      utf8.decode(b.sublist(at + 2, at + 2 + (b[at] << 8 | b[at + 1])));

  void _handle(_BrokerClient c, int type, Uint8List body) {
    switch (type >> 4) {
      case 1: // CONNECT
        connections++;
        var at = 2 + (body[0] << 8 | body[1]); // Protokollname
        at += 1; // Level
        final flags = body[at++];
        at += 2; // Keepalive
        final id = _str(body, at);
        clientIds.add(id);
        at += 2 + utf8.encode(id).length;
        lastUser = null;
        if (flags & 0x80 != 0) {
          lastUser = _str(body, at);
        }
        c.socket.add([0x20, 0x02, 0x00, connackCode]);
        if (connackCode != 0) {
          unawaited(c.socket.flush().then((_) => c.socket.destroy()));
        }
      case 8: // SUBSCRIBE
        final pid = [body[0], body[1]];
        var at = 2;
        final granted = <int>[];
        while (at < body.length) {
          final filter = _str(body, at);
          at += 2 + utf8.encode(filter).length + 1;
          c.filters.add(filter);
          subscriptions.add(filter);
          granted.add(0);
        }
        c.socket.add([0x90, 2 + granted.length, ...pid, ...granted]);
      case 3: // PUBLISH
        final qos = (type >> 1) & 3;
        final topic = _str(body, 0);
        var at = 2 + utf8.encode(topic).length;
        if (qos > 0) {
          c.socket.add([0x40, 0x02, body[at], body[at + 1]]);
          at += 2;
        }
        final payload = Uint8List.fromList(body.sublist(at));
        published.add((topic, payload));
        _deliver(topic, payload);
      case 12: // PINGREQ
        c.socket.add([0xd0, 0x00]);
      case 10: // UNSUBSCRIBE
        c.socket.add([0xb0, 0x02, body[0], body[1]]);
      case 14: // DISCONNECT
        disconnects++;
        c.socket.destroy();
        _clients.remove(c);
    }
  }

  static bool _matches(String filter, String topic) {
    final f = filter.split('/');
    final t = topic.split('/');
    for (var i = 0; i < f.length; i++) {
      if (f[i] == '#') return true;
      if (i >= t.length) return false;
      if (f[i] != '+' && f[i] != t[i]) return false;
    }
    return f.length == t.length;
  }

  void _deliver(String topic, Uint8List payload) {
    final t = utf8.encode(topic);
    final remaining = 2 + t.length + payload.length;
    final header = <int>[0x30];
    var x = remaining;
    do {
      var digit = x % 128;
      x ~/= 128;
      if (x > 0) digit |= 0x80;
      header.add(digit);
    } while (x > 0);
    final frame = [...header, t.length >> 8, t.length & 0xff, ...t, ...payload];
    for (final c in List<_BrokerClient>.of(_clients)) {
      if (c.filters.any((f) => _matches(f, topic))) c.socket.add(frame);
    }
  }

  /// Nachricht eines anderen Teilnehmers (Gateway) einspielen
  void inject(String topic, Uint8List payload) => _deliver(topic, payload);

  /// Verbindungen hart trennen (Netz weg)
  void dropAll() {
    for (final c in List<_BrokerClient>.of(_clients)) {
      c.socket.destroy();
    }
    _clients.clear();
  }

  Future<void> stop() async {
    dropAll();
    await _server.close();
  }
}

class _BrokerClient {
  _BrokerClient(this.socket);
  final Socket socket;
  final List<int> buffer = [];
  final List<String> filters = [];
}
