import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:typed_data/typed_data.dart' show Uint8Buffer;

import 'mesh_connection.dart';
import 'mesh_crypto.dart';
import 'mesh_proto.dart';

/// Portnummern (meshtastic/portnums.proto)
const int meshPortNodeInfo = 4;

/// Standard-Hop-Zahl der Firmware fuer eigene Pakete
const int meshDefaultHopLimit = 3;

// ---------------------------------------------------------------------------
// Einstellungen
// ---------------------------------------------------------------------------

/// Ein Kanal fuer MQTT: Name wie im Thema (z. B. "LongFast") und PSK (Base64)
class MeshMqttChannel {
  const MeshMqttChannel({required this.name, required this.psk});

  factory MeshMqttChannel.fromJson(Map<String, dynamic> j) => MeshMqttChannel(
    name: (j['name'] as String? ?? '').trim(),
    psk: (j['psk'] as String? ?? '').trim(),
  );

  final String name;
  final String psk;

  Map<String, Object> toJson() => {'name': name, 'psk': psk};

  /// Fehlerbeschreibung oder null, wenn der Kanal nutzbar ist
  String? get problem {
    if (name.isEmpty) return 'Kanal ohne Namen';
    if (name.contains('/') || name.contains('+') || name.contains('#')) {
      return 'Kanalname „$name“ enthält unzulässige Zeichen';
    }
    try {
      MeshChannelKey.fromBase64(psk);
    } on FormatException catch (e) {
      return 'Schlüssel von „$name“: ${e.message}';
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is MeshMqttChannel && other.name == name && other.psk == psk;

  @override
  int get hashCode => Object.hash(name, psk);
}

/// Zugang zum MQTT-Broker und eigene Kennung im Mesh
class MeshMqttSettings {
  const MeshMqttSettings({
    this.host = defaultHost,
    this.port = 1883,
    this.username = '',
    this.password = '',
    this.root = defaultRoot,
    this.tls = false,
    this.channels = defaultChannels,
    this.longName = '',
    this.shortName = '',
  });

  /// Broker von Funknetz Deutschland (oeffentlich bekannt)
  static const String defaultHost = 'funknetzdeutschland.ddnsking.com';
  static const String defaultRoot = 'msh/2';

  /// Nur der oeffentliche Standardkanal; private Kanalschluessel gehoeren
  /// nicht in den Quellcode (Uebernahme von der Node oder Eingabe)
  static const List<MeshMqttChannel> defaultChannels = [
    MeshMqttChannel(name: 'LongFast', psk: 'AQ=='),
  ];

  final String host;
  final int port;
  final String username;
  final String password;

  /// Hauptthema wie in der Node (Firmware haengt "/2/e/<Kanal>/..." an)
  final String root;
  final bool tls;
  final List<MeshMqttChannel> channels;

  /// Eigener Name im Mesh (leer = aus dem Rufzeichen)
  final String longName;
  final String shortName;

  MeshMqttSettings copyWith({
    String? host,
    int? port,
    String? username,
    String? password,
    String? root,
    bool? tls,
    List<MeshMqttChannel>? channels,
    String? longName,
    String? shortName,
  }) => MeshMqttSettings(
    host: host ?? this.host,
    port: port ?? this.port,
    username: username ?? this.username,
    password: password ?? this.password,
    root: root ?? this.root,
    tls: tls ?? this.tls,
    channels: channels ?? this.channels,
    longName: longName ?? this.longName,
    shortName: shortName ?? this.shortName,
  );

  /// Hauptthema ohne fuehrende/abschliessende Schraegstriche
  String get cleanRoot {
    var r = root.trim();
    while (r.startsWith('/')) {
      r = r.substring(1);
    }
    while (r.endsWith('/')) {
      r = r.substring(0, r.length - 1);
    }
    return r;
  }

  /// Fehlerbeschreibung oder null
  String? get problem {
    if (host.trim().isEmpty) return 'Kein Broker eingetragen';
    if (port <= 0 || port > 65535) return 'Port ungültig';
    if (cleanRoot.isEmpty) return 'Kein Hauptthema eingetragen';
    if (cleanRoot.contains('+') || cleanRoot.contains('#')) {
      return 'Hauptthema enthält + oder #';
    }
    if (channels.isEmpty) return 'Kein Kanal eingetragen';
    final names = <String>{};
    for (final c in channels) {
      final p = c.problem;
      if (p != null) return p;
      if (!names.add(c.name)) return 'Kanal „${c.name}“ doppelt';
    }
    return null;
  }

  /// Fuer die Ablage; [protect] verschluesselt Passwort und Schluessel
  /// (null = nicht speicherbar, dann leer ablegen)
  Map<String, Object> toJson(String? Function(String plain) protect) => {
    'host': host.trim(),
    'port': port,
    'user': username,
    'pass': protect(password) ?? '',
    'root': root.trim(),
    'tls': tls,
    'long': longName,
    'short': shortName,
    'channels': [
      for (final c in channels) {'name': c.name, 'psk': protect(c.psk) ?? ''},
    ],
  };

  factory MeshMqttSettings.fromJson(
    Map<String, dynamic> j,
    String Function(String stored) unprotect,
  ) {
    final channels = <MeshMqttChannel>[];
    for (final c in (j['channels'] as List<dynamic>? ?? const [])) {
      if (c is! Map) continue;
      channels.add(
        MeshMqttChannel(
          name: (c['name'] as String? ?? '').trim(),
          psk: unprotect(c['psk'] as String? ?? ''),
        ),
      );
    }
    return MeshMqttSettings(
      host: (j['host'] as String? ?? defaultHost).trim(),
      port: (j['port'] as num?)?.toInt() ?? 1883,
      username: j['user'] as String? ?? '',
      password: unprotect(j['pass'] as String? ?? ''),
      root: (j['root'] as String? ?? defaultRoot).trim(),
      tls: j['tls'] == true,
      channels: channels,
      longName: j['long'] as String? ?? '',
      shortName: j['short'] as String? ?? '',
    );
  }
}

// ---------------------------------------------------------------------------
// Paketformat (ServiceEnvelope / MeshPacket / Data)
// ---------------------------------------------------------------------------

/// Ein ueber MQTT empfangenes, lesbares Meshtastic-Paket
class MeshMqttPacket {
  const MeshMqttPacket({
    required this.channelId,
    required this.gatewayId,
    required this.from,
    required this.to,
    required this.id,
    required this.portnum,
    required this.payload,
    this.hopLimit = 0,
    this.hopStart = 0,
    this.wantAck = false,
    this.wantResponse = false,
    this.requestId = 0,
    this.encrypted = false,
  });

  final String channelId;
  final String gatewayId;
  final int from;
  final int to;
  final int id;
  final int portnum;
  final Uint8List payload;
  final int hopLimit;
  final int hopStart;
  final bool wantAck;
  final bool wantResponse;
  final int requestId;

  /// War verschluesselt (sonst vom Gateway unverschluesselt eingestellt)
  final bool encrypted;

  /// Hops bis zum Gateway (null, wenn unbekannt)
  int? get hopsAway =>
      hopStart > 0 && hopStart >= hopLimit ? hopStart - hopLimit : null;
}

class MeshMqttCodec {
  MeshMqttCodec._();

  /// Thema zum Senden: <root>/2/e/<Kanal>/<eigene Node-ID>
  static String publishTopic(String root, String channel, String gatewayId) =>
      '$root/2/e/$channel/$gatewayId';

  /// Abo fuer alle Gateways eines Kanals
  static String subscribeTopic(String root, String channel) =>
      '$root/2/e/$channel/+';

  /// Liest einen ServiceEnvelope. [keys]: Kanalname -> Schluessel.
  /// null, wenn unbrauchbar (fremder Kanal, falscher Schluessel, PKI ...).
  static MeshMqttPacket? decode(
    Uint8List bytes,
    Map<String, MeshChannelKey> keys,
  ) {
    try {
      final env = readProto(bytes);
      ProtoField? f(List<ProtoField> l, int n) {
        for (final x in l) {
          if (x.number == n) return x;
        }
        return null;
      }

      final packetField = f(env, 1);
      if (packetField == null) return null;
      final channelId = f(env, 2)?.text ?? '';
      final gatewayId = f(env, 3)?.text ?? '';
      final p = packetField.fields;
      final from = f(p, 1)?.value ?? 0;
      final id = f(p, 6)?.value ?? 0;
      if ((f(p, 17)?.value ?? 0) == 1) return null; // PKI: nicht lesbar
      List<ProtoField> data;
      var encrypted = false;
      final decoded = f(p, 4);
      final cipher = f(p, 5);
      if (decoded != null) {
        data = decoded.fields;
      } else if (cipher?.data != null) {
        final key = keys[channelId];
        if (key == null) return null;
        final hash = f(p, 3)?.value;
        if (hash != null && hash != key.hashFor(channelId)) return null;
        final plain = key.crypt(from: from, packetId: id, data: cipher!.data!);
        data = readProto(plain);
        encrypted = true;
      } else {
        return null;
      }
      final portnum = f(data, 1)?.value ?? 0;
      if (portnum <= 0) return null; // falscher Schluessel liefert Unsinn
      return MeshMqttPacket(
        channelId: channelId,
        gatewayId: gatewayId,
        from: from,
        to: f(p, 2)?.value ?? 0,
        id: id,
        portnum: portnum,
        payload: f(data, 2)?.data ?? Uint8List(0),
        hopLimit: f(p, 9)?.value ?? 0,
        hopStart: f(p, 15)?.value ?? 0,
        wantAck: (f(p, 10)?.value ?? 0) == 1,
        wantResponse: (f(data, 3)?.value ?? 0) == 1,
        requestId: f(data, 6)?.value ?? 0,
        encrypted: encrypted,
      );
    } on FormatException {
      return null;
    } on RangeError {
      return null;
    }
  }

  /// Baut einen verschluesselten ServiceEnvelope (wie ein Gateway mit
  /// eingeschalteter MQTT-Verschluesselung; das nimmt jede Node an).
  static Uint8List encode({
    required String channelName,
    required MeshChannelKey key,
    required String gatewayId,
    required int from,
    required int to,
    required int id,
    required int portnum,
    required List<int> payload,
    bool wantAck = false,
    bool wantResponse = false,
    int requestId = 0,
    int hopLimit = meshDefaultHopLimit,
  }) {
    final data = ProtoWriter()
      ..uint(1, portnum)
      ..bytes(2, payload);
    if (wantResponse) data.boolean(3, true);
    if (requestId != 0) data.fixed32(6, requestId);
    data.uint(9, 1); // bitfield: ok_to_mqtt
    final cipher = key.crypt(from: from, packetId: id, data: data.toBytes());
    final packet = ProtoWriter()
      ..fixed32(1, from)
      ..fixed32(2, to)
      ..uint(3, key.hashFor(channelName))
      ..bytes(5, cipher)
      ..fixed32(6, id)
      ..uint(9, hopLimit);
    if (wantAck) packet.boolean(10, true);
    packet.uint(15, hopLimit); // hop_start
    return (ProtoWriter()
          ..message(1, packet)
          ..string(2, channelName)
          ..string(3, gatewayId))
        .toBytes();
  }

  /// User-Nachricht (NodeInfo)
  static Uint8List user({
    required int nodeNum,
    required String longName,
    required String shortName,
  }) =>
      (ProtoWriter()
            ..string(1, meshNodeId(nodeNum))
            ..string(2, longName)
            ..string(3, shortName))
          .toBytes();
}

// ---------------------------------------------------------------------------
// Verbindung
// ---------------------------------------------------------------------------

/// Meshtastic ueber einen MQTT-Broker: eigene virtuelle Node, liest und
/// sendet auf den eingetragenen Kanaelen. Genau eine Broker-Verbindung.
class MeshMqttLink implements MeshLink {
  MeshMqttLink({
    required this.settings,
    required this.nodeNum,
    required this.longName,
    required this.shortName,
    this.connectTimeout = const Duration(seconds: 8),
    this.announce = true,
    this.announceInterval = const Duration(hours: 3),
    this.log,
  });

  final MeshMqttSettings settings;

  /// Eigene (virtuelle) Node-Nummer
  final int nodeNum;
  final String longName;
  final String shortName;
  final Duration connectTimeout;

  /// Eigenen Namen im Mesh bekannt geben (NodeInfo beim Verbinden und alle
  /// [announceInterval]); fuer reine Lesetests abschaltbar
  final bool announce;
  final Duration announceInterval;
  final void Function(String message)? log;

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _sub;
  final StreamController<MeshEvent> _events =
      StreamController<MeshEvent>.broadcast();
  final _closed = Completer<MeshFailure?>();
  final math.Random _random = math.Random();
  Timer? _announceTimer;
  bool _closing = false;
  bool _open = false;

  late final String _root = settings.cleanRoot;
  late final String _gatewayId = meshNodeId(nodeNum);
  late final Map<String, MeshChannelKey> _keys = {
    for (final c in settings.channels) c.name: MeshChannelKey.fromBase64(c.psk),
  };
  late final Map<String, int> _index = {
    for (var i = 0; i < settings.channels.length; i++)
      settings.channels[i].name: i,
  };

  /// Bereits gesehene Pakete (Absender:ID) - dasselbe Paket kommt ueber
  /// mehrere Gateways
  final LinkedHashSet<String> _seen = LinkedHashSet<String>();
  static const int _seenLimit = 5000;

  /// Eigene Nachrichten, deren Rueckspiegelung durch den Broker aussteht
  final LinkedHashSet<int> _pendingEcho = LinkedHashSet<int>();

  /// Thema-Praefix fuer verschluesselte Pakete
  String get _prefix => '$_root/2/e/';

  @override
  Stream<MeshEvent> get events => _events.stream;

  @override
  Future<MeshFailure?> get done => _closed.future;

  @override
  bool get isOpen => _open && !_closing;

  @override
  String? get remoteAddress => null;

  String get clientId =>
      'cbfunk_${_gatewayId.substring(1)}_'
      '${_random.nextInt(0xffff).toRadixString(16).padLeft(4, '0')}';

  @override
  Future<List<MeshEvent>> open() async {
    final problem = settings.problem;
    if (problem != null) {
      throw MeshConnectException(MeshFailure.invalidConfig, problem);
    }
    final client =
        MqttServerClient.withPort(
            settings.host.trim(),
            clientId,
            settings.port,
            // Ein Versuch je Verbindungsaufbau; Wiederholungen regelt der
            // Chat-Dienst (sonst 3 Anmeldeversuche direkt hintereinander)
            maxConnectionAttempts: 1,
          )
          ..logging(on: false)
          ..keepAlivePeriod = 60
          ..connectTimeoutPeriod = connectTimeout.inMilliseconds
          ..autoReconnect = false
          ..secure = settings.tls
          ..onDisconnected = _onDisconnected;
    client.setProtocolV311();
    _client = client;
    MqttClientConnectionStatus? status;
    try {
      status = await client.connect(
        settings.username.isEmpty ? null : settings.username,
        settings.password.isEmpty ? null : settings.password,
      );
    } on SocketException catch (e) {
      _drop();
      throw MeshConnectException(_classify(e), e.message);
    } on NoConnectionException catch (e) {
      final code = client.connectionStatus?.returnCode;
      _drop();
      throw MeshConnectException(
        _rejected(code) ? MeshFailure.rejected : MeshFailure.unreachable,
        '$e',
      );
    } on HandshakeException catch (e) {
      _drop();
      throw MeshConnectException(MeshFailure.unreachable, 'TLS: $e');
    } catch (e) {
      _drop();
      throw MeshConnectException(MeshFailure.unreachable, '$e');
    }
    if (status?.state != MqttConnectionState.connected) {
      final code = status?.returnCode;
      _drop();
      throw MeshConnectException(
        _rejected(code) ? MeshFailure.rejected : MeshFailure.unreachable,
        'Broker antwortet: $code',
      );
    }
    _open = true;
    _sub = client.updates?.listen(_onMessages);
    for (final c in settings.channels) {
      client.subscribe(
        MeshMqttCodec.subscribeTopic(_root, c.name),
        MqttQos.atMostOnce,
      );
    }
    log?.call(
      'MQTT verbunden mit ${settings.host}:${settings.port} als $_gatewayId '
      '(${settings.channels.map((c) => c.name).join(', ')})',
    );
    if (announce) {
      _announce();
      _announceTimer = Timer.periodic(announceInterval, (_) => _announce());
    }
    return [
      MeshMyInfo(nodeNum),
      MeshNodeInfo(
        num: nodeNum,
        userId: _gatewayId,
        longName: longName,
        shortName: shortName,
        hopsAway: 0,
      ),
      for (var i = 0; i < settings.channels.length; i++)
        MeshChannelInfo(
          index: i,
          name: settings.channels[i].name,
          role: i == 0 ? 1 : 2,
        ),
    ];
  }

  static bool _rejected(MqttConnectReturnCode? code) =>
      code == MqttConnectReturnCode.badUsernameOrPassword ||
      code == MqttConnectReturnCode.notAuthorized ||
      code == MqttConnectReturnCode.identifierRejected;

  static MeshFailure _classify(SocketException e) {
    final code = e.osError?.errorCode;
    final message = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
    if (code == 11001 ||
        code == 11004 ||
        message.contains('host lookup') ||
        message.contains('no such host')) {
      return MeshFailure.unknownHost;
    }
    if (code == 10061 ||
        code == 1225 ||
        code == 111 ||
        code == 61 ||
        message.contains('refused') ||
        message.contains('abgelehnt')) {
      return MeshFailure.refused;
    }
    return MeshFailure.unreachable;
  }

  void _drop() {
    final client = _client;
    _client = null;
    if (client == null) return;
    client.onDisconnected = null;
    try {
      client.disconnect();
    } catch (_) {}
  }

  void _onDisconnected() {
    _open = false;
    _announceTimer?.cancel();
    if (!_closed.isCompleted) {
      _closed.complete(_closing ? null : MeshFailure.lost);
    }
    unawaited(_sub?.cancel());
    if (!_events.isClosed) unawaited(_events.close());
  }

  // ---------------------------------------------------------------- Empfang

  void _onMessages(List<MqttReceivedMessage<MqttMessage>> messages) {
    for (final m in messages) {
      final payload = m.payload;
      if (payload is! MqttPublishMessage) continue;
      if (!m.topic.startsWith(_prefix)) continue;
      try {
        _onPacket(Uint8List.fromList(payload.payload.message.toList()));
      } catch (e) {
        log?.call('MQTT-Paket übersprungen ($e)');
      }
    }
  }

  void _onPacket(Uint8List bytes) {
    final p = MeshMqttCodec.decode(bytes, _keys);
    if (p == null) return;
    final channel = _index[p.channelId];
    if (channel == null) return;
    if (p.from == nodeNum) {
      // Eigene Nachricht vom Broker zurueck = beim Server angekommen
      if (_pendingEcho.remove(p.id)) {
        _emit(
          MeshRouting(requestId: p.id, error: 0, from: nodeNum, viaMqtt: true),
        );
      }
      return;
    }
    if (!_firstTime(p.from, p.id)) return;
    final toMe = p.to == nodeNum;
    switch (p.portnum) {
      case meshPortText:
        _emit(
          MeshTextPacket(
            from: p.from,
            to: p.to,
            channel: channel,
            id: p.id,
            text: utf8.decode(p.payload, allowMalformed: true),
          ),
        );
        if (toMe && p.wantAck) _sendAck(p, channel);
      case meshPortNodeInfo:
        final user = _userFields(p.payload);
        if (user == null) return;
        _emit(
          MeshNodeInfo(
            num: p.from,
            userId: user.$1,
            longName: user.$2,
            shortName: user.$3,
            hopsAway: p.hopsAway,
            lastHeard: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ),
        );
        if (toMe && p.wantResponse) _sendNodeInfo(to: p.from, replyTo: p.id);
      case meshPortRouting:
        if (!toMe || p.requestId == 0) return;
        final routing = readProto(p.payload);
        var error = 0;
        for (final f in routing) {
          if (f.number == 3) error = f.value;
        }
        _emit(MeshRouting(requestId: p.requestId, error: error, from: p.from));
      default:
        _emit(MeshOtherPacket(p.portnum));
    }
  }

  static (String, String, String)? _userFields(Uint8List payload) {
    String id = '', long = '', short = '';
    for (final f in readProto(payload)) {
      switch (f.number) {
        case 1:
          id = f.text;
        case 2:
          long = f.text.trim();
        case 3:
          short = f.text.trim();
      }
    }
    if (long.isEmpty && short.isEmpty) return null;
    return (id, long, short);
  }

  bool _firstTime(int from, int id) {
    final key = '$from:$id';
    if (_seen.contains(key)) return false;
    _seen.add(key);
    if (_seen.length > _seenLimit) _seen.remove(_seen.first);
    return true;
  }

  void _emit(MeshEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  // ---------------------------------------------------------------- Senden

  int _newId() => 1 + _random.nextInt(0x7ffffffe);

  void _publish({
    required int channel,
    required int to,
    required int id,
    required int portnum,
    required List<int> payload,
    bool wantAck = false,
    bool wantResponse = false,
    int requestId = 0,
  }) {
    final client = _client;
    if (client == null || !isOpen) {
      throw StateError('Keine Verbindung zum Broker');
    }
    final c = settings.channels[channel];
    final bytes = MeshMqttCodec.encode(
      channelName: c.name,
      key: _keys[c.name]!,
      gatewayId: _gatewayId,
      from: nodeNum,
      to: to,
      id: id,
      portnum: portnum,
      payload: payload,
      wantAck: wantAck,
      wantResponse: wantResponse,
      requestId: requestId,
    );
    client.publishMessage(
      MeshMqttCodec.publishTopic(_root, c.name, _gatewayId),
      MqttQos.atMostOnce,
      Uint8Buffer()..addAll(bytes),
    );
  }

  @override
  void sendText({
    required String text,
    required int to,
    required int channel,
    required int id,
  }) {
    final payload = utf8.encode(text);
    if (payload.length > meshMaxTextBytes) {
      throw ArgumentError('Nachricht zu lang (${payload.length} Bytes)');
    }
    if (channel < 0 || channel >= settings.channels.length) {
      throw ArgumentError('Kanal $channel nicht eingetragen');
    }
    _pendingEcho.add(id);
    if (_pendingEcho.length > 200) _pendingEcho.remove(_pendingEcho.first);
    _publish(
      channel: channel,
      to: to,
      id: id,
      portnum: meshPortText,
      payload: payload,
      wantAck: to != meshBroadcast,
    );
  }

  /// Quittung fuer eine an uns gerichtete Direktnachricht
  void _sendAck(MeshMqttPacket p, int channel) {
    try {
      _publish(
        channel: channel,
        to: p.from,
        id: _newId(),
        portnum: meshPortRouting,
        payload: (ProtoWriter()..uint(3, 0)).toBytes(),
        requestId: p.id,
      );
    } catch (e) {
      log?.call('Quittung nicht gesendet ($e)');
    }
  }

  void _sendNodeInfo({int to = meshBroadcast, int replyTo = 0}) {
    try {
      _publish(
        channel: 0,
        to: to,
        id: _newId(),
        portnum: meshPortNodeInfo,
        payload: MeshMqttCodec.user(
          nodeNum: nodeNum,
          longName: longName,
          shortName: shortName,
        ),
        requestId: replyTo,
      );
    } catch (e) {
      log?.call('Eigener Name nicht gesendet ($e)');
    }
  }

  void _announce() => _sendNodeInfo();

  // ---------------------------------------------------------------- Ende

  @override
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    _open = false;
    _announceTimer?.cancel();
    final client = _client;
    _client = null;
    await _sub?.cancel();
    _sub = null;
    if (client != null) {
      client.onDisconnected = null;
      try {
        client.disconnect();
      } catch (_) {}
    }
    if (!_events.isClosed) await _events.close();
    if (!_closed.isCompleted) _closed.complete(null);
  }
}
