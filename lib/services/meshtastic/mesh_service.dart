import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../platform/win_secret.dart';
import '../app_logger.dart';
import 'mesh_connection.dart';
import 'mesh_history.dart';
import 'mesh_mqtt.dart';
import 'mesh_proto.dart';
import 'mesh_scanner.dart';

enum MeshState { off, connecting, connected, failed }

/// Weg ins Mesh: Node im Heimnetz (WLAN/TCP) oder MQTT-Broker (unterwegs)
enum MeshMode { wlan, mqtt }

/// Stand einer selbst gesendeten Nachricht (nur fuer diese Sitzung)
enum MeshDeliveryState {
  /// an die Node geschickt, noch keine Rueckmeldung
  sending,

  /// Node hat sie in die Sendewarteschlange uebernommen
  queued,

  /// Quittung aus dem Mesh erhalten
  delivered,

  /// Node oder Mesh meldet einen Fehler
  failed,
}

class MeshDelivery {
  const MeshDelivery(this.state, [this.text = '']);
  final MeshDeliveryState state;

  /// Anzeigetext, z. B. "✓ im Mesh weitergesendet"
  final String text;
}

class MeshNode {
  const MeshNode({
    required this.num,
    required this.longName,
    required this.shortName,
    this.hopsAway,
  });
  final int num;
  final String longName;
  final String shortName;
  final int? hopsAway;

  String get label {
    if (longName.isNotEmpty) return longName;
    if (shortName.isNotEmpty) return shortName;
    return meshNodeId(num);
  }
}

class MeshChannel {
  const MeshChannel({
    required this.index,
    required this.name,
    required this.primary,
  });
  final int index;
  final String name;
  final bool primary;
}

/// Unterhaltung: ein Kanal oder Direktnachrichten mit einer Station
@immutable
class MeshConversation {
  const MeshConversation.channel(int index) : channel = index, peer = null;
  const MeshConversation.direct(int node) : peer = node, channel = null;

  final int? channel;
  final int? peer;

  bool get isDirect => peer != null;

  String get key => isDirect ? 'dm:$peer' : 'ch:$channel';

  @override
  bool operator ==(Object other) =>
      other is MeshConversation && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// Meshtastic-Chat ueber die Node im Heimnetz (TCP 4403) oder ueber einen
/// MQTT-Broker (unterwegs). Immer nur eine Verbindung gleichzeitig.
class MeshService extends ChangeNotifier {
  MeshService({
    MeshHistory? history,
    MeshScanner? scanner,
    MeshNodeCache? nodeCache,
    this.port = 4403,
    this.connectTimeout = const Duration(seconds: 6),
    this.configTimeout = const Duration(seconds: 15),
    this.mqttConnectTimeout = const Duration(seconds: 8),
    this.mqttAnnounce = true,
    this.retryDelays = const [
      Duration(seconds: 10),
      Duration(seconds: 30),
      Duration(seconds: 60),
    ],
    String? Function(String plain)? protectSecret,
    String Function(String stored)? unprotectSecret,
  }) : _history = history ?? MeshHistory(),
       scanner = scanner ?? MeshScanner(),
       _nodeCache = nodeCache ?? MeshNodeCache(directory: history?.directory),
       _protect = protectSecret ?? WinSecret.protect,
       _unprotect = unprotectSecret ?? WinSecret.unprotect;

  static const String _hostKey = 'meshNodeHost';
  static const String _autoKey = 'meshAutoConnect';
  static const String _modeKey = 'meshMode';
  static const String _mqttKey = 'meshMqtt';
  static const String _mqttNodeKey = 'meshMqttNode';

  final MeshNodeCache _nodeCache;
  final String? Function(String plain) _protect;
  final String Function(String stored) _unprotect;

  final Duration mqttConnectTimeout;

  /// Eigenen Namen per MQTT im Mesh bekannt geben (fuer Lesetests aus)
  final bool mqttAnnounce;

  final MeshHistory _history;
  final MeshScanner scanner;
  final int port;
  final Duration connectTimeout;
  final Duration configTimeout;

  /// Wartezeiten fuer automatisches Wiederverbinden (letzte wiederholt)
  final List<Duration> retryDelays;

  // ---- Einstellungen ----
  MeshMode mode = MeshMode.wlan;
  String host = '';
  bool autoConnect = false;
  MeshMqttSettings mqtt = const MeshMqttSettings();

  /// Eigene (virtuelle) Node-Nummer im MQTT-Betrieb (pro Installation)
  int mqttNodeNum = 0;

  /// Rufzeichen aus den Funk-Einstellungen (Vorgabe fuer den Mesh-Namen)
  String callSign = '';

  /// Von der Node im Heimnetz gemeldet (fuer "Von Node uebernehmen")
  MeshMqttConfig? nodeMqttConfig;
  List<MeshChannelInfo> nodeChannels = const <MeshChannelInfo>[];

  // ---- Zustand ----
  MeshState state = MeshState.off;
  String status = 'Nicht verbunden';
  MeshNode? myNode;
  String presetName = '';
  final Map<int, MeshNode> nodes = <int, MeshNode>{};
  List<MeshChannel> channels = const <MeshChannel>[];
  final List<MeshMessage> messages = <MeshMessage>[];
  MeshConversation selected = const MeshConversation.channel(0);
  final Map<MeshConversation, int> unread = <MeshConversation, int>{};

  /// Rueckmeldungen zu eigenen Nachrichten (Paket-ID -> Stand)
  final Map<int, MeshDelivery> delivery = <int, MeshDelivery>{};

  // ---- Scan ----
  bool scanning = false;
  double scanProgress = 0;
  List<String> scanResults = const <String>[];

  MeshLink? _connection;
  String? _connectedAddress;
  Timer? _nodeCacheSave;
  final Map<int, int> _lastHeard = <int, int>{};
  bool _wanted = false;
  int _attempt = 0;
  Timer? _retry;
  bool _disposed = false;
  bool _loaded = false;
  final math.Random _random = math.Random();

  int? get myNodeNum => myNode?.num;
  bool get connected => state == MeshState.connected;
  bool get isMqtt => mode == MeshMode.mqtt;

  /// Eigener Name im Mesh (MQTT): Eintrag, sonst Rufzeichen
  String get mqttLongName {
    final custom = mqtt.longName.trim();
    if (custom.isNotEmpty) return _limitBytes(custom, 39);
    if (callSign.isNotEmpty) return _limitBytes('$callSign CB-Funk', 39);
    return 'CB-Funk ${meshNodeId(mqttNodeNum).substring(5)}';
  }

  String get mqttShortName {
    final custom = mqtt.shortName.trim();
    final base = custom.isNotEmpty
        ? custom
        : callSign.isNotEmpty
        ? callSign
        : 'CBF';
    return String.fromCharCodes(base.runes.take(4));
  }

  static String _limitBytes(String text, int max) {
    var out = '';
    for (final r in text.runes) {
      final next = out + String.fromCharCode(r);
      if (utf8.encode(next).length > max) break;
      out = next;
    }
    return out;
  }

  /// Einstellungen und Verlauf laden, ggf. automatisch verbinden
  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      host = p.getString(_hostKey) ?? '';
      autoConnect = p.getBool(_autoKey) ?? false;
      mode = p.getString(_modeKey) == 'mqtt' ? MeshMode.mqtt : MeshMode.wlan;
      callSign = (p.getString('callSign') ?? '').trim().toUpperCase();
      final stored = p.getString(_mqttKey);
      if (stored != null && stored.isNotEmpty) {
        try {
          mqtt = MeshMqttSettings.fromJson(
            jsonDecode(stored) as Map<String, dynamic>,
            _unprotect,
          );
        } catch (e) {
          AppLogger.warn('MESH', 'MQTT-Einstellungen nicht lesbar', e);
        }
      }
      mqttNodeNum = p.getInt(_mqttNodeKey) ?? 0;
      if (mqttNodeNum == 0) {
        mqttNodeNum = _newNodeNum();
        await p.setInt(_mqttNodeKey, mqttNodeNum);
      }
    } catch (_) {
      if (mqttNodeNum == 0) mqttNodeNum = _newNodeNum();
    }
    try {
      messages
        ..clear()
        ..addAll(await _history.load());
    } catch (e) {
      AppLogger.warn('MESH', 'Verlauf nicht lesbar', e);
    }
    _loaded = true;
    status = _idleStatus;
    if (autoConnect && _ready) unawaited(connect());
    _notify();
  }

  /// Zufaellige Node-Nummer (nicht 0..3, nicht Broadcast)
  int _newNodeNum() => 0x10000000 + math.Random.secure().nextInt(0xE0000000);

  bool get _ready => isMqtt ? mqtt.problem == null : host.isNotEmpty;

  String get _idleStatus {
    if (isMqtt) return mqtt.problem ?? 'Nicht verbunden';
    return host.isEmpty ? 'Noch keine Node-IP eingetragen' : 'Nicht verbunden';
  }

  /// Zwischen Heimnetz-Node und MQTT umschalten (trennt eine bestehende
  /// Verbindung sauber)
  Future<void> setMode(MeshMode next) async {
    if (next == mode) return;
    if (state == MeshState.connected || state == MeshState.connecting) {
      await disconnect();
    }
    _retry?.cancel();
    mode = next;
    _persist((p) => p.setString(_modeKey, next.name));
    state = MeshState.off;
    status = _idleStatus;
    scanResults = const <String>[];
    AppLogger.info(
      'MESH',
      'Modus: ${next == MeshMode.mqtt ? 'MQTT' : 'Heimnetz-Node'}',
    );
    _notify();
  }

  /// MQTT-Zugang aendern (nur ohne bestehende MQTT-Verbindung wirksam)
  void setMqtt(MeshMqttSettings next) {
    mqtt = next;
    _persist((p) => p.setString(_mqttKey, jsonEncode(next.toJson(_protect))));
    if (isMqtt && (state == MeshState.off || state == MeshState.failed)) {
      status = _idleStatus;
    }
    _notify();
  }

  /// Hat die Node im Heimnetz MQTT-Daten/Kanalschluessel geliefert?
  bool get canImportFromNode =>
      mode == MeshMode.wlan && connected && nodeChannels.isNotEmpty;

  /// MQTT-Zugang und Kanaele von der verbundenen Node uebernehmen.
  /// Liefert eine kurze Zusammenfassung.
  String importFromNode() {
    if (!canImportFromNode) {
      throw StateError('Erst im Heimnetz mit der Node verbinden');
    }
    final config = nodeMqttConfig;
    var next = mqtt;
    if (config != null && config.address.isNotEmpty) {
      var address = config.address;
      var port = config.tls ? 8883 : 1883;
      final colon = address.lastIndexOf(':');
      if (colon > 0) {
        final parsed = int.tryParse(address.substring(colon + 1));
        if (parsed != null) {
          port = parsed;
          address = address.substring(0, colon);
        }
      }
      next = next.copyWith(
        host: address,
        port: port,
        username: config.username,
        password: config.password,
        root: config.root.isEmpty ? null : config.root,
        tls: config.tls,
      );
    }
    final usable = nodeChannels.where((c) => c.role != 0).toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    final linked = usable.where((c) => c.uplink || c.downlink).toList();
    final chosen = linked.isEmpty ? usable : linked;
    final channelsOut = <MeshMqttChannel>[
      for (final c in chosen)
        MeshMqttChannel(
          name: c.name.isNotEmpty
              ? c.name
              : (presetName.isNotEmpty ? presetName : 'LongFast'),
          psk: base64.encode(c.psk),
        ),
    ];
    if (channelsOut.isNotEmpty) next = next.copyWith(channels: channelsOut);
    setMqtt(next);
    final summary =
        'Übernommen: ${next.host}:${next.port}, Thema ${next.cleanRoot}, '
        'Kanäle ${next.channels.map((c) => c.name).join(', ')}';
    AppLogger.info('MESH', summary);
    return summary;
  }

  void setHost(String value) {
    final next = value.trim();
    if (next == host) return;
    host = next;
    _persist((p) => p.setString(_hostKey, next));
    if (!isMqtt && (state == MeshState.off || state == MeshState.failed)) {
      status = _idleStatus;
    }
    _notify();
  }

  void setAutoConnect(bool value) {
    autoConnect = value;
    _persist((p) => p.setBool(_autoKey, value));
    _notify();
  }

  void _persist(Future<bool> Function(SharedPreferences p) write) {
    unawaited(
      SharedPreferences.getInstance()
          .then(write)
          .catchError((Object _) => false),
    );
  }

  // ------------------------------------------------------------ Verbindung

  /// Mit der Node bzw. dem Broker verbinden (genau eine Verbindung)
  Future<void> connect() async {
    if (!_loaded || !_ready) {
      status = _loaded ? _idleStatus : 'Noch keine Node-IP eingetragen';
      state = MeshState.failed;
      _notify();
      return;
    }
    if (state == MeshState.connecting || state == MeshState.connected) return;
    _wanted = true;
    _retry?.cancel();
    final viaMqtt = isMqtt;
    final target = viaMqtt ? mqtt.host.trim() : host;
    state = MeshState.connecting;
    status = viaMqtt
        ? 'Verbinde mit Broker $target …'
        : 'Verbinde mit $target …';
    _notify();
    final MeshLink connection = viaMqtt
        ? MeshMqttLink(
            settings: mqtt,
            nodeNum: mqttNodeNum,
            longName: mqttLongName,
            shortName: mqttShortName,
            connectTimeout: mqttConnectTimeout,
            announce: mqttAnnounce,
            log: (m) => AppLogger.info('MESH', m),
          )
        : MeshConnection(
            host: target,
            port: port,
            connectTimeout: connectTimeout,
            configTimeout: configTimeout,
            log: (m) => AppLogger.info('MESH', m),
          );
    List<MeshEvent> setup;
    try {
      setup = await connection.open();
    } on MeshConnectException catch (e) {
      AppLogger.warn(
        'MESH',
        'Verbindung zu $target fehlgeschlagen: ${e.failure}'
            '${e.detail == null ? '' : ' (${e.detail})'}',
      );
      _failed(
        _failureText(e.failure, target, e.detail),
        retry:
            e.failure != MeshFailure.invalidConfig &&
            e.failure != MeshFailure.rejected,
      );
      return;
    } catch (e) {
      AppLogger.warn('MESH', 'Verbindung zu $target fehlgeschlagen', e);
      _failed('Verbindung fehlgeschlagen: $e', retry: true);
      return;
    }
    if (!_wanted ||
        _disposed ||
        mode != (viaMqtt ? MeshMode.mqtt : MeshMode.wlan)) {
      await connection.close();
      return;
    }
    _connection = connection;
    _connectedAddress = connection.remoteAddress;
    _attempt = 0;
    nodes.clear();
    presetName = '';
    if (!viaMqtt) {
      nodeMqttConfig = null;
      nodeChannels = const <MeshChannelInfo>[];
    } else {
      await _loadNodeCache();
    }
    final channelList = <MeshChannel>[];
    for (final event in setup) {
      _applySetup(event, channelList);
    }
    channelList.sort((a, b) => a.index.compareTo(b.index));
    channels = channelList;
    if (selected.channel != null &&
        !channels.any((c) => c.index == selected.channel)) {
      selected = MeshConversation.channel(
        channels.isEmpty ? 0 : channels.first.index,
      );
    }
    state = MeshState.connected;
    status = viaMqtt
        ? 'Über MQTT verbunden mit $target'
        : 'Verbunden mit ${myNode?.label ?? target}';
    AppLogger.info(
      'MESH',
      '${viaMqtt ? 'MQTT: verbunden mit Broker' : 'Verbunden mit'} $target · '
          '${nodes.length} Teilnehmer · ${channels.length} Kanäle',
    );
    connection.events.listen(_onEvent);
    unawaited(
      connection.done.then((failure) {
        if (!identical(_connection, connection)) return;
        _connection = null;
        _connectedAddress = null;
        if (failure == null) return;
        final what = viaMqtt ? 'zum Broker' : 'zur Node';
        AppLogger.warn('MESH', 'Verbindung $what verloren');
        _failed('Verbindung $what verloren – verbinde neu …', retry: true);
      }),
    );
    _notify();
  }

  /// Verbindung trennen (ohne automatisches Neuverbinden)
  Future<void> disconnect() async {
    _wanted = false;
    _retry?.cancel();
    final connection = _connection;
    _connection = null;
    _connectedAddress = null;
    if (connection != null) await connection.close();
    state = MeshState.off;
    status = _ready ? 'Getrennt' : _idleStatus;
    AppLogger.info('MESH', 'Verbindung getrennt');
    _notify();
  }

  void _failed(String text, {required bool retry}) {
    state = MeshState.failed;
    status = text;
    if (retry && _wanted && !_disposed) {
      final delay = retryDelays[math.min(_attempt, retryDelays.length - 1)];
      _attempt++;
      status = '$text · neuer Versuch in ${delay.inSeconds} s';
      _retry?.cancel();
      _retry = Timer(delay, () {
        if (_wanted && !_disposed) unawaited(connect());
      });
    }
    _notify();
  }

  String _failureText(MeshFailure failure, String target, [String? detail]) {
    if (isMqtt) {
      return switch (failure) {
        MeshFailure.unreachable =>
          'Broker $target nicht erreichbar – Internetverbindung prüfen',
        MeshFailure.refused =>
          'Broker $target lehnt die Verbindung ab – Port ${mqtt.port} prüfen',
        MeshFailure.unknownHost =>
          'Broker „$target“ nicht gefunden – Adresse oder Internet prüfen',
        MeshFailure.rejected =>
          'Broker lehnt die Anmeldung ab – Benutzername/Passwort prüfen',
        MeshFailure.invalidConfig => detail ?? 'MQTT-Einstellungen prüfen',
        MeshFailure.lost => 'Verbindung zum Broker verloren',
        MeshFailure.busy ||
        MeshFailure.lockdown => 'Broker $target antwortet nicht',
      };
    }
    return switch (failure) {
      MeshFailure.busy => 'Node belegt – ist ein anderes Programm verbunden?',
      MeshFailure.unreachable =>
        'Node $target nicht erreichbar – IP prüfen, gleiches WLAN?',
      MeshFailure.refused =>
        'Node $target lehnt ab – ist dort Meshtastic mit WLAN aktiv?',
      MeshFailure.unknownHost => 'Name „$target“ nicht gefunden',
      MeshFailure.lockdown =>
        'Node ist gesperrt – erst in der Meshtastic-App freischalten',
      MeshFailure.lost => 'Verbindung zur Node verloren',
      MeshFailure.rejected ||
      MeshFailure.invalidConfig => 'Verbindung zu $target fehlgeschlagen',
    };
  }

  void _applySetup(MeshEvent event, List<MeshChannel> channelList) {
    switch (event) {
      case MeshMyInfo(:final nodeNum):
        myNode = MeshNode(num: nodeNum, longName: '', shortName: '');
      case MeshNodeInfo():
        _addNode(event);
      case MeshChannelInfo(:final index, :final name, :final role):
        if (role != 0) {
          channelList.add(
            MeshChannel(index: index, name: name, primary: role == 1),
          );
        }
      case MeshLoraPreset(:final usePreset, :final preset):
        presetName = usePreset ? meshPresetName(preset) : 'Eigene Funkwerte';
      case MeshMqttConfig():
        nodeMqttConfig = event;
      default:
        break;
    }
    if (event is MeshChannelInfo && !isMqtt) {
      nodeChannels = [...nodeChannels, event];
    }
  }

  void _addNode(MeshNodeInfo info) {
    final node = MeshNode(
      num: info.num,
      longName: info.longName,
      shortName: info.shortName,
      hopsAway: info.hopsAway,
    );
    nodes[info.num] = node;
    if (info.num == myNode?.num) myNode = node;
  }

  // ------------------------------------------------- Teilnehmer (MQTT)

  Future<void> _loadNodeCache() async {
    try {
      for (final n in await _nodeCache.load()) {
        if (n.nodeNum == mqttNodeNum) continue;
        nodes[n.nodeNum] = MeshNode(
          num: n.nodeNum,
          longName: n.longName,
          shortName: n.shortName,
        );
        _lastHeard[n.nodeNum] = n.lastHeard;
      }
    } catch (e) {
      AppLogger.warn('MESH', 'Teilnehmerliste nicht lesbar', e);
    }
  }

  /// Gesammelt speichern (nicht bei jedem NodeInfo-Paket)
  void _rememberNode(MeshNodeInfo info) {
    if (info.num == mqttNodeNum) return;
    _lastHeard[info.num] =
        info.lastHeard ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _nodeCacheSave ??= Timer(const Duration(seconds: 5), _saveNodeCache);
  }

  void _saveNodeCache() {
    _nodeCacheSave = null;
    final snapshot = [
      for (final n in nodes.values)
        if (n.num != mqttNodeNum && _lastHeard.containsKey(n.num))
          MeshKnownNode(
            nodeNum: n.num,
            longName: n.longName,
            shortName: n.shortName,
            lastHeard: _lastHeard[n.num]!,
          ),
    ];
    unawaited(
      _nodeCache.save(snapshot).catchError((Object e) {
        AppLogger.warn('MESH', 'Teilnehmerliste nicht speicherbar', e);
      }),
    );
  }

  void _onEvent(MeshEvent event) {
    switch (event) {
      case MeshTextPacket():
        _onText(event);
      case MeshNodeInfo():
        _addNode(event);
        if (isMqtt) _rememberNode(event);
        _notify();
      case MeshRebooted():
        AppLogger.info('MESH', 'Node wurde neu gestartet');
      case MeshQueueStatus():
        _onQueueStatus(event);
      case MeshRouting():
        _onRouting(event);
      default:
        break;
    }
  }

  static const String _deliveredByRecipient = '✓ zugestellt';

  MeshMessage? _outgoing(int id) {
    for (final m in messages.reversed) {
      if (m.outgoing && m.id == id) return m;
    }
    return null;
  }

  void _onQueueStatus(MeshQueueStatus q) {
    final current = delivery[q.packetId];
    if (current == null) return; // nicht von uns
    if (q.result != 0) {
      delivery[q.packetId] = MeshDelivery(
        MeshDeliveryState.failed,
        '✗ Node nimmt nicht an (Code ${q.result})',
      );
      AppLogger.warn(
        'MESH',
        'Node hat Nachricht ${meshNodeId(q.packetId)} nicht angenommen '
            '(Code ${q.result})',
      );
    } else if (current.state == MeshDeliveryState.sending) {
      delivery[q.packetId] = const MeshDelivery(
        MeshDeliveryState.queued,
        'an Node übergeben …',
      );
      AppLogger.info(
        'MESH',
        'Node hat Nachricht ${meshNodeId(q.packetId)} angenommen '
            '(Warteschlange ${q.free}/${q.maxLength} frei)',
      );
    }
    _notify();
  }

  void _onRouting(MeshRouting r) {
    final message = _outgoing(r.requestId);
    if (message == null || !delivery.containsKey(r.requestId)) return;
    final MeshDelivery result;
    final direct = message.to != meshBroadcast;
    final confirmedByRecipient = direct && r.from == message.to;
    if (r.error == 0) {
      result = MeshDelivery(
        MeshDeliveryState.delivered,
        confirmedByRecipient
            ? _deliveredByRecipient
            : r.viaMqtt
            ? '✓ über MQTT-Server bestätigt'
            : direct
            ? '✓ weitergeleitet'
            : '✓ im Mesh weitergesendet',
      );
    } else {
      result = MeshDelivery(
        MeshDeliveryState.failed,
        '✗ ${meshRoutingErrorText(r.error)}',
      );
    }
    // Spaete Fehlermeldung ueberschreibt keine erhaltene Quittung, und
    // "zugestellt" (vom Empfaenger) bleibt stehen
    final current = delivery[r.requestId];
    if (current?.state == MeshDeliveryState.delivered &&
        (result.state == MeshDeliveryState.failed ||
            current!.text == _deliveredByRecipient)) {
      return;
    }
    delivery[r.requestId] = result;
    AppLogger.info(
      'MESH',
      'Rückmeldung zu Nachricht ${meshNodeId(r.requestId)}: '
          '${meshRoutingErrorText(r.error)} (von ${nameOf(r.from)}'
          '${r.viaMqtt ? ', über MQTT' : ''})',
    );
    _notify();
  }

  void _onText(MeshTextPacket p) {
    final me = myNodeNum;
    final MeshConversation conversation;
    if (p.to == meshBroadcast) {
      conversation = MeshConversation.channel(p.channel);
    } else if (p.to == me) {
      conversation = MeshConversation.direct(p.from);
    } else {
      return; // nicht fuer uns
    }
    final message = MeshMessage(
      time: DateTime.now(),
      from: p.from,
      to: p.to,
      channel: p.channel,
      text: p.text,
      outgoing: false,
      fromName: nodes[p.from]?.label ?? meshNodeId(p.from),
      id: p.id,
    );
    // Doppelt empfangene Pakete (gleiche ID, gleicher Absender) ignorieren
    if (p.id != 0 &&
        messages.any((m) => m.id == p.id && m.from == p.from && !m.outgoing)) {
      return;
    }
    _addMessage(message);
    if (conversation != selected) {
      unread[conversation] = (unread[conversation] ?? 0) + 1;
    }
    AppLogger.info(
      'MESH',
      'Nachricht von ${message.fromName} '
          '(${conversation.isDirect ? 'direkt' : 'Kanal ${p.channel}'})',
    );
    _notify();
  }

  void _addMessage(MeshMessage message) {
    messages.add(message);
    if (messages.length > _history.limit) {
      messages.removeRange(0, messages.length - _history.limit);
    }
    unawaited(
      _history.append(message).catchError((Object e) {
        AppLogger.warn('MESH', 'Verlauf nicht speicherbar', e);
      }),
    );
  }

  // ------------------------------------------------------------ Unterhaltung

  void select(MeshConversation conversation) {
    selected = conversation;
    unread.remove(conversation);
    _notify();
  }

  /// Nachrichten der Unterhaltung (aelteste zuerst)
  List<MeshMessage> messagesFor(MeshConversation c) {
    final me = myNodeNum;
    return [
      for (final m in messages)
        if (c.isDirect
            ? (m.to != meshBroadcast &&
                  ((m.outgoing && m.to == c.peer) ||
                      (!m.outgoing &&
                          m.from == c.peer &&
                          (me == null || m.to == me))))
            : (m.to == meshBroadcast && m.channel == c.channel))
          m,
    ];
  }

  /// Stationen, mit denen es Direktnachrichten gibt
  List<int> get directPeers {
    final peers = <int>{};
    for (final m in messages) {
      if (m.to == meshBroadcast) continue;
      peers.add(m.outgoing ? m.to : m.from);
    }
    if (selected.isDirect) peers.add(selected.peer!);
    return peers.toList();
  }

  String nameOf(int node) => nodes[node]?.label ?? _nameFromHistory(node);

  String _nameFromHistory(int node) {
    for (final m in messages.reversed) {
      if (m.from == node && m.fromName.isNotEmpty) return m.fromName;
    }
    return meshNodeId(node);
  }

  String channelLabel(int index) {
    for (final c in channels) {
      if (c.index == index) {
        if (c.name.isNotEmpty) return c.name;
        return c.primary && presetName.isNotEmpty ? presetName : 'Kanal $index';
      }
    }
    return index == 0 ? 'Hauptkanal' : 'Kanal $index';
  }

  /// Bytes eines Textes (Grenze [meshMaxTextBytes])
  static int textBytes(String text) => utf8.encode(text).length;

  /// Nachricht in die gewaehlte Unterhaltung senden
  void send(String text) {
    final trimmed = text.trim();
    final connection = _connection;
    if (trimmed.isEmpty) return;
    if (connection == null || !connected) {
      throw StateError('Keine Verbindung zur Node');
    }
    if (textBytes(trimmed) > meshMaxTextBytes) {
      throw ArgumentError(
        'Nachricht zu lang (höchstens $meshMaxTextBytes Bytes)',
      );
    }
    final c = selected;
    final to = c.isDirect ? c.peer! : meshBroadcast;
    final channel = c.isDirect ? 0 : c.channel!;
    final id = MeshToRadio.newPacketId(_random);
    delivery[id] = const MeshDelivery(
      MeshDeliveryState.sending,
      'wird gesendet …',
    );
    connection.sendText(text: trimmed, to: to, channel: channel, id: id);
    _addMessage(
      MeshMessage(
        time: DateTime.now(),
        from: myNodeNum ?? 0,
        to: to,
        channel: channel,
        text: trimmed,
        outgoing: true,
        fromName: myNode?.label ?? 'Ich',
        id: id,
      ),
    );
    AppLogger.info(
      'MESH',
      'Nachricht gesendet (${c.isDirect ? 'direkt an ${nameOf(to)}' : 'Kanal $channel'})',
    );
    _notify();
  }

  // ------------------------------------------------------------------ Scan

  /// Heimnetz nach Nodes durchsuchen (die verbundene Node wird ausgelassen)
  Future<void> scan() async {
    if (scanning || isMqtt) return;
    scanning = true;
    scanProgress = 0;
    scanResults = const <String>[];
    _notify();
    final exclude = <String>{
      if (_connectedAddress != null) _connectedAddress!,
      if (connected && host.isNotEmpty) host,
    };
    try {
      final found = await scanner.scan(
        exclude: exclude,
        onProgress: (done, total) {
          scanProgress = total == 0 ? 1 : done / total;
          _notify();
        },
      );
      scanResults = found;
      AppLogger.info(
        'MESH',
        'Netz-Scan: ${found.length} Node(s) gefunden'
            '${exclude.isEmpty ? '' : ' (verbundene Node ausgelassen)'}',
      );
    } catch (e) {
      AppLogger.warn('MESH', 'Netz-Scan fehlgeschlagen', e);
    } finally {
      scanning = false;
      scanProgress = 1;
      _notify();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _wanted = false;
    _retry?.cancel();
    if (_nodeCacheSave != null) {
      _nodeCacheSave!.cancel();
      _saveNodeCache();
    }
    final connection = _connection;
    _connection = null;
    if (connection != null) unawaited(connection.close());
    super.dispose();
  }
}
