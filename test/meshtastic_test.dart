import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/services/meshtastic/mesh_connection.dart';
import 'package:cb_funk/services/meshtastic/mesh_history.dart';
import 'package:cb_funk/services/meshtastic/mesh_proto.dart';
import 'package:cb_funk/services/meshtastic/mesh_scanner.dart';
import 'package:cb_funk/services/meshtastic/mesh_service.dart';

const int _me = 0x2ba44630;
const int _juergen = 0x0ac9e374;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Protokoll', () {
    test('Rahmen: Zerlegung, Debug-Bytes dazwischen, zu große Länge', () {
      final decoder = MeshFrameDecoder();
      final a = meshFrame(Uint8List.fromList([1, 2, 3]));
      final b = meshFrame(Uint8List.fromList([4]));
      final noisy = <int>[...'Debug-Ausgabe\r\n'.codeUnits, ...a.sublist(0, 3)];
      expect(decoder.add(noisy), isEmpty);
      final frames = decoder.add([
        ...a.sublist(3),
        0x94, 0xc3, 0x09, 0x99, // Laenge 2457 > 512: verworfen
        ...b,
      ]);
      expect(frames.map((f) => f.toList()), [
        [1, 2, 3],
        [4],
      ]);
    });

    test('Textnachricht: Ziel, Kanal, Portnum, ID, Ack', () {
      final bytes = MeshToRadio.text(
        text: 'Hallo Jürgen',
        to: _juergen,
        channel: 1,
        id: 0x1234,
        wantAck: true,
      );
      final packet = readProto(bytes).single;
      expect(packet.number, 1);
      final p = packet.fields;
      expect(p.firstWhere((f) => f.number == 2).value, _juergen);
      expect(p.firstWhere((f) => f.number == 2).wireType, 5);
      expect(p.firstWhere((f) => f.number == 3).value, 1);
      expect(p.firstWhere((f) => f.number == 6).value, 0x1234);
      expect(p.firstWhere((f) => f.number == 10).value, 1);
      final data = p.firstWhere((f) => f.number == 4).fields;
      expect(data.firstWhere((f) => f.number == 1).value, meshPortText);
      expect(data.firstWhere((f) => f.number == 2).text, 'Hallo Jürgen');
      expect(
        () => MeshToRadio.text(text: 'x' * 234, to: 1, channel: 0, id: 1),
        throwsArgumentError,
      );
    });

    test('FromRadio: Node, Teilnehmer, Kanäle, Preset, Text, Abschluss', () {
      expect((MeshFromRadio.decode(_myInfo(_me)) as MeshMyInfo).nodeNum, _me);
      final node =
          MeshFromRadio.decode(
                _nodeInfo(_juergen, 'Jürgen Fürstenau', 'JÜR', 4),
              )
              as MeshNodeInfo;
      expect(node.longName, 'Jürgen Fürstenau');
      expect(node.shortName, 'JÜR');
      expect(node.hopsAway, 4);
      final channel =
          MeshFromRadio.decode(_channel(1, 'Funknetz-d', 2)) as MeshChannelInfo;
      expect((channel.index, channel.name, channel.role), (1, 'Funknetz-d', 2));
      final preset = MeshFromRadio.decode(_lora(0)) as MeshLoraPreset;
      expect(meshPresetName(preset.preset), 'LongFast');
      final text =
          MeshFromRadio.decode(_text(_juergen, meshBroadcast, 0, 77, 'Moin'))
              as MeshTextPacket;
      expect(
        (text.from, text.to, text.channel, text.text),
        (_juergen, meshBroadcast, 0, 'Moin'),
      );
      expect(
        (MeshFromRadio.decode(_complete(42)) as MeshConfigComplete).nonce,
        42,
      );
      // Andere Pakete (Telemetrie) und unbekannte Felder stoeren nicht
      expect(MeshFromRadio.decode(_otherPacket(67)), isA<MeshOtherPacket>());
      // Rueckmeldungen: Warteschlange und Routing-Quittung
      final queue =
          MeshFromRadio.decode(_queueStatus(0, 0x1234)) as MeshQueueStatus;
      expect((queue.result, queue.free, queue.packetId), (0, 15, 0x1234));
      final ack = MeshFromRadio.decode(_routing(0x1234, 0, _me)) as MeshRouting;
      expect((ack.requestId, ack.error, ack.from), (0x1234, 0, _me));
      expect(ack.viaMqtt, isFalse);
      final mqtt =
          MeshFromRadio.decode(_routing(0x1234, 0, _me, viaMqtt: true))
              as MeshRouting;
      expect(mqtt.viaMqtt, isTrue);
      final nak = MeshFromRadio.decode(_routing(0x99, 5, _me)) as MeshRouting;
      expect(nak.error, 5);
      expect(
        meshRoutingErrorText(nak.error),
        'keine Bestätigung nach Wiederholungen',
      );
      expect(
        MeshFromRadio.decode((ProtoWriter()..bytes(99, [1, 2, 3])).toBytes()),
        isNull,
      );
    });
  });

  group('Verbindung (nachgebaute Node)', () {
    late _FakeNode node;
    setUp(() async => node = await _FakeNode.start());
    tearDown(() async => node.stop());

    test('Aufbau, laufender Empfang, sauberes Abmelden', () async {
      final connection = MeshConnection(host: '127.0.0.1', port: node.port);
      final setup = await connection.open();
      expect(setup.whereType<MeshMyInfo>().single.nodeNum, _me);
      expect(setup.whereType<MeshNodeInfo>(), hasLength(2));
      expect(setup.whereType<MeshChannelInfo>(), hasLength(3));
      final received = <MeshEvent>[];
      connection.events.listen(received.add);
      node.push(_text(_juergen, meshBroadcast, 0, 5, 'Hallo Runde'));
      await _until(() => received.isNotEmpty);
      expect((received.single as MeshTextPacket).text, 'Hallo Runde');

      await connection.close();
      await _until(() => node.clientClosed);
      // Letzte Nachricht an die Node: Abmelden (ToRadio.disconnect)
      expect(node.received.last.first.number, 4);
      expect(await connection.done, isNull);
    });

    test('Node antwortet nicht: „belegt“', () async {
      node.silent = true;
      final connection = MeshConnection(
        host: '127.0.0.1',
        port: node.port,
        configTimeout: const Duration(milliseconds: 500),
      );
      await expectLater(
        connection.open(),
        throwsA(
          isA<MeshConnectException>().having(
            (e) => e.failure,
            'failure',
            MeshFailure.busy,
          ),
        ),
      );
      await _until(() => node.clientClosed);
    });

    test('Port zu: „abgelehnt“', () async {
      final port = node.port;
      await node.stop();
      final connection = MeshConnection(host: '127.0.0.1', port: port);
      await expectLater(
        connection.open(),
        throwsA(
          isA<MeshConnectException>().having(
            (e) => e.failure,
            'failure',
            MeshFailure.refused,
          ),
        ),
      );
    });
  });

  group('Chat-Dienst', () {
    late _FakeNode node;
    late Directory folder;
    setUp(() async {
      node = await _FakeNode.start();
      folder = await Directory.systemTemp.createTemp('cbfunk_mesh_');
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });
    tearDown(() async {
      await node.stop();
      await folder.delete(recursive: true);
    });

    MeshService service() => MeshService(
      history: MeshHistory(directory: folder),
      port: node.port,
      configTimeout: const Duration(milliseconds: 800),
      retryDelays: const [Duration(milliseconds: 200)],
    );

    test('MQTT-Zugang und Kanalschlüssel von der Node übernehmen', () async {
      final mesh = service();
      await mesh.load();
      expect(mesh.canImportFromNode, isFalse);
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      expect(mesh.canImportFromNode, isTrue);
      final summary = mesh.importFromNode();
      expect(mesh.mqtt.host, 'broker.example');
      expect(mesh.mqtt.port, 1884);
      expect(mesh.mqtt.root, 'msh/2');
      expect(mesh.mqtt.username, isEmpty);
      expect(mesh.mqtt.tls, isFalse);
      // Hauptkanal ohne Namen heisst im Thema wie das Preset (LongFast)
      expect(mesh.mqtt.channels.map((c) => (c.name, c.psk)), [
        ('LongFast', 'AQ=='),
        ('Funknetz-d', base64.encode(_funknetzPsk)),
      ]);
      expect(summary, contains('LongFast, Funknetz-d'));
      expect(mesh.mode, MeshMode.wlan); // Modus bleibt, bis man umschaltet
      await mesh.disconnect();
      expect(mesh.canImportFromNode, isFalse);
      mesh.dispose();
    });

    test('Ohne IP: klarer Hinweis, kein Verbindungsversuch', () async {
      final mesh = service();
      await mesh.load();
      expect(mesh.status, 'Noch keine Node-IP eingetragen');
      await mesh.connect();
      expect(mesh.state, MeshState.failed);
      expect(node.connections, 0);
      mesh.dispose();
    });

    test('Verbinden, Kanäle (Hauptkanal vorausgewählt), Teilnehmer', () async {
      final mesh = service();
      await mesh.load();
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      expect(mesh.state, MeshState.connected);
      expect(mesh.status, 'Verbunden mit LEN1VH');
      expect(mesh.channels.map((c) => mesh.channelLabel(c.index)), [
        'LongFast',
        'Funknetz-d',
      ]);
      expect(mesh.selected, const MeshConversation.channel(0));
      expect(mesh.nameOf(_juergen), 'Jürgen Fürstenau');
      expect(node.connections, 1);
      await mesh.disconnect();
      expect(mesh.state, MeshState.off);
      await _until(() => node.clientClosed);
      mesh.dispose();
    });

    test('Rückmeldung: Node lehnt ab bzw. Mesh bestätigt nicht', () async {
      final mesh = service();
      await mesh.load();
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      node.routingError = 5; // MAX_RETRANSMIT
      mesh.send('Hört mich wer?');
      final id = mesh.messages.last.id;
      expect(mesh.delivery[id]!.state, MeshDeliveryState.sending);
      await _until(() => mesh.delivery[id]?.state == MeshDeliveryState.failed);
      expect(
        mesh.delivery[id]!.text,
        '✗ keine Bestätigung nach Wiederholungen',
      );
      node.queueResult = 3; // Node nimmt nicht an
      mesh.send('Noch einmal');
      final id2 = mesh.messages.last.id;
      await _until(() => mesh.delivery[id2]?.state == MeshDeliveryState.failed);
      expect(mesh.delivery[id2]!.text, '✗ Node nimmt nicht an (Code 3)');
      // MQTT-Quittung (wie an der echten Node mit MQTT-Anbindung)
      node
        ..queueResult = 0
        ..routingError = 0
        ..routingViaMqtt = true;
      mesh.send('Über den Server');
      final id3 = mesh.messages.last.id;
      await _until(
        () => mesh.delivery[id3]?.state == MeshDeliveryState.delivered,
      );
      expect(mesh.delivery[id3]!.text, '✓ über MQTT-Server bestätigt');
      // DM: MQTT-Quittung zuerst, dann Bestaetigung vom Empfaenger
      mesh
        ..select(const MeshConversation.direct(_juergen))
        ..send('Direkt über Server');
      final id4 = mesh.messages.last.id;
      await _until(() => mesh.delivery[id4]?.text == '✓ zugestellt');
      node.push(_routing(id4, 0, _me, viaMqtt: true));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(mesh.delivery[id4]!.text, '✓ zugestellt');
      // Fremde Quittungen (unbekannte ID) aendern nichts
      node.push(_routing(0x4711, 0, _me));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(mesh.delivery.containsKey(0x4711), isFalse);
      await mesh.disconnect();
      mesh.dispose();
    });

    test(
      'Empfang Kanal und direkt, ungelesen, Senden, Verlauf bleibt',
      () async {
        final mesh = service();
        await mesh.load();
        mesh.setHost('127.0.0.1');
        await mesh.connect();

        node.push(_text(_juergen, meshBroadcast, 0, 11, 'CQ LongFast'));
        node.push(_text(_juergen, meshBroadcast, 1, 12, 'Auf Funknetz-d'));
        node.push(_text(_juergen, _me, 0, 13, 'Nur für dich'));
        node.push(_text(_juergen, 0x11111111, 0, 14, 'Fremde DM'));
        node.push(_text(_juergen, meshBroadcast, 0, 11, 'CQ LongFast'));
        await _until(() => mesh.messages.length >= 3);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(mesh.messages, hasLength(3)); // Duplikat und fremde DM nicht
        const longFast = MeshConversation.channel(0);
        const funknetz = MeshConversation.channel(1);
        const juergen = MeshConversation.direct(_juergen);
        expect(mesh.messagesFor(longFast).single.text, 'CQ LongFast');
        expect(mesh.messagesFor(funknetz).single.text, 'Auf Funknetz-d');
        expect(mesh.messagesFor(juergen).single.text, 'Nur für dich');
        expect(mesh.unread[funknetz], 1);
        expect(mesh.unread[juergen], 1);
        expect(mesh.unread[longFast], isNull); // gerade ausgewaehlt
        expect(mesh.directPeers, [_juergen]);

        // Senden in den Kanal (an die nachgebaute Node, nicht ins echte Mesh)
        mesh
          ..select(funknetz)
          ..send('Moin aus CB-Funk');
        mesh
          ..select(juergen)
          ..send('Direkt zurück');
        await _until(() => node.sentTexts.length == 2);
        // Auch Kanalnachrichten mit want_ack (sonst hop_limit 0 = nur
        // direkte Nachbarn, keine Quittung)
        expect(node.sentTexts[0], ('Moin aus CB-Funk', meshBroadcast, 1, true));
        expect(node.sentTexts[1], ('Direkt zurück', _juergen, 0, true));
        // Rueckmeldung der Node: angenommen, dann Quittung aus dem Mesh
        final ids = [
          for (final m in mesh.messages)
            if (m.outgoing) m.id,
        ];
        await _until(
          () => ids.every(
            (id) => mesh.delivery[id]?.state == MeshDeliveryState.delivered,
          ),
        );
        expect(mesh.delivery[ids[0]]!.text, '✓ im Mesh weitergesendet');
        expect(mesh.delivery[ids[1]]!.text, '✓ zugestellt');
        expect(mesh.messagesFor(juergen).map((m) => m.text), [
          'Nur für dich',
          'Direkt zurück',
        ]);
        expect(() => mesh.send('ä' * 120), throwsArgumentError); // 240 Bytes

        await mesh.disconnect();
        mesh.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        // Neustart: Verlauf ist wieder da, auch ohne Verbindung
        final again = service();
        await again.load();
        expect(again.messages.map((m) => m.text), [
          'CQ LongFast',
          'Auf Funknetz-d',
          'Nur für dich',
          'Moin aus CB-Funk',
          'Direkt zurück',
        ]);
        expect(again.nameOf(_juergen), 'Jürgen Fürstenau');
        again.dispose();
      },
    );

    test('Node belegt: Hinweis und erneuter Versuch', () async {
      node.silent = true;
      final mesh = service();
      await mesh.load();
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      expect(mesh.state, MeshState.failed);
      expect(
        mesh.status,
        startsWith('Node belegt – ist ein anderes Programm verbunden?'),
      );
      node.silent = false;
      await _until(() => mesh.state == MeshState.connected, ms: 5000);
      expect(mesh.state, MeshState.connected);
      await mesh.disconnect();
      mesh.dispose();
    });

    test('Verbindung bricht ab: automatisch neu verbinden', () async {
      final mesh = service();
      await mesh.load();
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      node.dropClient();
      await _until(() => mesh.state == MeshState.failed);
      expect(mesh.status, contains('Verbindung zur Node verloren'));
      await _until(() => mesh.state == MeshState.connected, ms: 5000);
      expect(node.connections, 2);
      await mesh.disconnect();
      mesh.dispose();
    });

    test('Automatisch verbinden beim Start (gespeichert)', () async {
      final first = service();
      await first.load();
      first
        ..setHost('127.0.0.1')
        ..setAutoConnect(true);
      first.dispose();
      await Future<void>.delayed(Duration.zero);
      final second = service();
      await second.load();
      await _until(() => second.state == MeshState.connected);
      expect(second.host, '127.0.0.1');
      await second.disconnect();
      second.dispose();
    });

    test('Scan lässt die verbundene Node aus', () async {
      final probed = <String>[];
      final mesh = MeshService(
        history: MeshHistory(directory: folder),
        port: node.port,
        scanner: MeshScanner(
          localAddresses: () async => ['127.0.0.5'],
          probe: (host, port, timeout) async {
            probed.add(host);
            return host == '127.0.0.1' || host == '127.0.0.7';
          },
        ),
      );
      await mesh.load();
      mesh.setHost('127.0.0.1');
      await mesh.connect();
      await mesh.scan();
      expect(probed, isNot(contains('127.0.0.1'))); // verbundene Node
      expect(probed, isNot(contains('127.0.0.5'))); // eigener PC
      expect(probed, hasLength(252));
      expect(mesh.scanResults, ['127.0.0.7']);
      expect(node.connections, 1); // Node wurde nicht erneut angesprochen
      await mesh.disconnect();
      mesh.dispose();
    });
  });

  test('Scanner: nur private Netze, /24 je Adresse', () async {
    expect(MeshScanner.isPrivateIpv4('192.168.178.20'), isTrue);
    expect(MeshScanner.isPrivateIpv4('10.1.2.3'), isTrue);
    expect(MeshScanner.isPrivateIpv4('172.20.0.1'), isTrue);
    expect(MeshScanner.isPrivateIpv4('8.8.8.8'), isFalse);
    expect(MeshScanner.isPrivateIpv4('169.254.1.1'), isFalse);
    final scanner = MeshScanner(
      localAddresses: () async => ['192.168.178.20'],
      probe: (h, p, t) async => h == '192.168.178.135',
    );
    final candidates = await scanner.candidates(exclude: {'192.168.178.1'});
    expect(candidates, hasLength(252));
    expect(candidates, contains('192.168.178.135'));
    expect(await scanner.scan(), ['192.168.178.135']);
  });
}

Future<void> _until(bool Function() done, {int ms = 3000}) async {
  for (var i = 0; i < ms ~/ 10 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

// ------------------------------------------------- FromRadio-Bausteine

Uint8List _from(void Function(ProtoWriter w) build) {
  final w = ProtoWriter()..uint(1, 1);
  build(w);
  return w.toBytes();
}

Uint8List _myInfo(int num) =>
    _from((w) => w.message(3, ProtoWriter()..uint(1, num)));

Uint8List _nodeInfo(int num, String longName, String shortName, int hops) =>
    _from(
      (w) => w.message(
        4,
        ProtoWriter()
          ..uint(1, num)
          ..message(
            2,
            ProtoWriter()
              ..bytes(1, meshNodeId(num).codeUnits)
              ..bytes(2, _utf8(longName))
              ..bytes(3, _utf8(shortName)),
          )
          ..uint(9, hops),
      ),
    );

Uint8List _channel(
  int index,
  String name,
  int role, {
  List<int> psk = const [],
  bool mqtt = false,
}) => _from(
  (w) => w.message(
    10,
    ProtoWriter()
      ..uint(1, index)
      ..message(
        2,
        ProtoWriter()
          ..bytes(2, psk)
          ..bytes(3, _utf8(name))
          ..boolean(5, mqtt)
          ..boolean(6, mqtt),
      )
      ..uint(3, role),
  ),
);

/// Privater Testschluessel (32 Byte) fuer den Zweitkanal der Testnode
final List<int> _funknetzPsk = List<int>.generate(32, (i) => 255 - i);

/// ModuleConfig.mqtt wie in der echten Node (ohne Anmeldung, kein TLS)
Uint8List _moduleMqtt() => _from(
  (w) => w.message(
    9,
    ProtoWriter()..message(
      1,
      ProtoWriter()
        ..boolean(1, true)
        ..string(2, 'broker.example:1884')
        ..string(8, 'msh/2'),
    ),
  ),
);

Uint8List _lora(int preset) => _from(
  (w) => w.message(
    5,
    ProtoWriter()..message(
      6,
      ProtoWriter()
        ..uint(1, 1)
        ..uint(2, preset),
    ),
  ),
);

Uint8List _complete(int nonce) => _from((w) => w.uint(7, nonce));

Uint8List _text(int from, int to, int channel, int id, String text) => _from(
  (w) => w.message(
    2,
    ProtoWriter()
      ..fixed32(1, from)
      ..fixed32(2, to)
      ..uint(3, channel)
      ..message(
        4,
        ProtoWriter()
          ..uint(1, meshPortText)
          ..bytes(2, _utf8(text)),
      )
      ..fixed32(6, id),
  ),
);

Uint8List _queueStatus(int result, int packetId) => _from(
  (w) => w.message(
    11,
    ProtoWriter()
      ..uint(1, result)
      ..uint(2, 15)
      ..uint(3, 16)
      ..uint(4, packetId),
  ),
);

/// Routing-Quittung wie von der Firmware (from/to = eigene Node bzw.
/// Empfaenger, Data.request_id = ID der gesendeten Nachricht)
Uint8List _routing(
  int requestId,
  int error,
  int from, {
  bool viaMqtt = false,
}) => _from(
  (w) => w.message(
    2,
    ProtoWriter()
      ..fixed32(1, from)
      ..fixed32(2, _me)
      ..message(
        4,
        ProtoWriter()
          ..uint(1, meshPortRouting)
          ..message(2, ProtoWriter()..uint(3, error))
          ..fixed32(6, requestId),
      )
      ..fixed32(6, 1 + requestId % 1000)
      ..uint(21, viaMqtt ? meshTransportMqtt : 0),
  ),
);

Uint8List _otherPacket(int portnum) => _from(
  (w) =>
      w.message(2, ProtoWriter()..message(4, ProtoWriter()..uint(1, portnum))),
);

List<int> _utf8(String s) => utf8.encode(s);

/// Nachgebaute Meshtastic-Node: ein Client gleichzeitig, liefert nach
/// want_config die Konfiguration wie die echte Node (LEN1VH, 2 Kanaele).
class _FakeNode {
  _FakeNode._(this._server);

  static Future<_FakeNode> start() async {
    final node = _FakeNode._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    node._server.listen(node._accept);
    return node;
  }

  final ServerSocket _server;
  Socket? _client;
  int connections = 0;
  bool clientClosed = false;
  bool silent = false;

  /// Antwort auf gesendete Texte: Warteschlange (0 = angenommen) und
  /// Routing-Fehler (0 = Quittung)
  int queueResult = 0;
  int routingError = 0;
  bool routingViaMqtt = false;
  final List<List<ProtoField>> received = <List<ProtoField>>[];
  final List<(String, int, int, bool)> sentTexts = [];

  int get port => _server.port;

  void _accept(Socket socket) {
    if (_client != null) {
      // Nur ein Client gleichzeitig
      socket.destroy();
      return;
    }
    connections++;
    clientClosed = false;
    _client = socket;
    final decoder = MeshFrameDecoder();
    socket.listen(
      (data) {
        for (final frame in decoder.add(data)) {
          final fields = readProto(frame);
          received.add(fields);
          if (silent) continue;
          for (final f in fields) {
            if (f.number == 3) _sendConfig(f.value);
            if (f.number == 1) _recordText(f.fields);
          }
        }
      },
      onDone: () {
        clientClosed = true;
        _client = null;
        socket.destroy();
      },
      onError: (Object _) {
        clientClosed = true;
        _client = null;
      },
    );
  }

  void _sendConfig(int nonce) {
    for (final msg in [
      _myInfo(_me),
      _nodeInfo(_me, 'LEN1VH', 'LEN1', 0),
      _nodeInfo(_juergen, 'Jürgen Fürstenau', 'JÜR', 4),
      _channel(0, '', 1, psk: [1], mqtt: true),
      _channel(1, 'Funknetz-d', 2, psk: _funknetzPsk, mqtt: true),
      _channel(2, '', 0),
      _lora(0),
      _moduleMqtt(),
      _complete(nonce),
    ]) {
      push(msg);
    }
  }

  void _recordText(List<ProtoField> p) {
    int value(int n) => p.firstWhere((f) => f.number == n).value;
    final data = p.firstWhere((f) => f.number == 4).fields;
    final wantAck = p.any((f) => f.number == 10 && f.value == 1);
    sentTexts.add((
      data.firstWhere((f) => f.number == 2).text,
      value(2),
      value(3),
      wantAck,
    ));
    final id = value(6);
    final to = value(2);
    push(_queueStatus(queueResult, id));
    if (queueResult != 0) return;
    // Kanal: implizite Quittung (eigene Node), direkt: vom Empfaenger.
    // Mit MQTT kommt zusaetzlich (zuerst) die Server-Quittung der Node.
    if (routingViaMqtt) push(_routing(id, routingError, _me, viaMqtt: true));
    if (routingViaMqtt && to == meshBroadcast) return;
    push(_routing(id, routingError, to == meshBroadcast ? _me : to));
  }

  void push(Uint8List fromRadio) => _client?.add(meshFrame(fromRadio));

  void dropClient() {
    _client?.destroy();
    _client = null;
  }

  Future<void> stop() async {
    _client?.destroy();
    _client = null;
    await _server.close();
  }
}
