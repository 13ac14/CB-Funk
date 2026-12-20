import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:typed_data/typed_buffers.dart';

import '../config/app_config.dart';
import '../platform/app_platform.dart';
import 'location_privacy.dart';
import 'app_logger.dart';
import 'cb2/cb2_config_message.dart';
import 'cb2/cb2_config_store.dart';
import 'cb2/cb2_settings.dart';
import 'cb2/cb2_worker.dart';
import 'map_station_registry.dart';
import 'moderation/moderation_service.dart';

enum LinkState { offline, connecting, online }

/// Funknetze: CB 1 = eigener Server, CB 2 = zweites Netz (nur Windows).
/// Es ist immer nur eines verbunden.
enum FunkNet { cb1, cb2 }

/// Eintrag der Stationsliste mit Kennung (fuer das Klickmenue)
class StationEntry {
  const StationEntry({
    required this.sid,
    required this.label,
    this.own = false,
  });
  final int sid;
  final String label;
  final bool own;
}

/// MQTT-Anbindung mit fest hinterlegtem Broker (siehe AppConfig).
/// Topics pro Kanal:
///   cbfunk/ch/<n>/audio  -> Audio-Pakete (QoS 0, siehe AudioPacket)
///   cbfunk/ch/<n>/ctl    -> JSON: PTT-Status und Heartbeat (QoS 1)
///   cbfunk/mod/list      -> unterschriebene Sperrliste (gespeichert)
///   cbfunk/cb2/config    -> Serverdaten fuer CB 2 (gespeichert,
///                           verschluesselt und unterschrieben)
class MqttService extends ChangeNotifier {
  MqttService({
    ModerationService? moderation,
    String? moderationTopic,
    Cb2ConfigStore Function(ModerationService)? cb2Config,
  }) : moderation = moderation ?? ModerationService(),
       moderationTopic =
           moderationTopic ?? '${AppConfig.topicPrefix}/mod/list' {
    this.moderation
      ..setOwn(call: '', sid: senderId)
      ..publisher = _publishModeration
      ..addListener(_onModerationChanged);
    this.cb2Config = (cb2Config ?? Cb2ConfigStore.new)(this.moderation)
      ..publisher = _publishCb2Config;
  }

  /// Serverdaten fuer CB 2, kommen ueber CB 1
  late final Cb2ConfigStore cb2Config;

  /// Sperrliste der Admins und lokal ignorierte Stationen. Gesperrte werden
  /// hier zentral ausgefiltert (Sprache, SSTV, Packet, Zello-Bruecke).
  final ModerationService moderation;
  final String moderationTopic;
  bool _blocked = false;
  late final ModerationGate _modGate = ModerationGate(moderation.publicKey);

  MqttServerClient? _client;
  LinkState state = LinkState.offline;
  int? _joined;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>?
  _updatesSubscription;
  bool _connectInProgress = false;
  // Android: eigener Netzwerk-Isolate wie unter Windows (noetig fuer CB 2)
  final bool _useNetworkIsolate = Platform.isWindows || AppPlatform.android;
  Isolate? _networkIsolate;
  ReceivePort? _networkReceivePort;
  SendPort? _networkSendPort;
  Completer<void>? _networkReady;
  bool _networkConnected = false;

  bool get transportConnected => _useNetworkIsolate
      ? _networkConnected
      : _client?.connectionStatus?.state == MqttConnectionState.connected;

  /// Zufaellige ID dieser App-Instanz (im Audio-Header und in ctl-Nachrichten)
  final int senderId = math.Random.secure().nextInt(0x7FFFFFFF);
  String get clientId => 'cbfunk_${senderId.toRadixString(16)}';

  final _audioCtl = StreamController<Uint8List>.broadcast();
  final _ctlCtl = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Uint8List> get audioStream => _audioCtl.stream;
  Stream<Map<String, dynamic>> get ctlStream => _ctlCtl.stream;

  // Anwesenheit auf dem Kanal: sid -> zuletzt gesehen
  final Map<int, DateTime> _stations = {};
  final Map<int, String> _stationCallSigns = {};
  final Map<int, DateTime> _talkingStations = {};
  final MapStationRegistry _mapStationRegistry = MapStationRegistry();
  final Map<int, Map<int, DateTime>> _spectrumTalkers = {};
  final Map<int, DateTime> _spectrumRecent = {};
  String _localCallSign = '';

  String get localCallSign => _localCallSign;

  /// Windows: Das Netzwerk-Isolate sendet die Heartbeats selbst und braucht
  /// das Rufzeichen, damit andere Stationen es auch ohne PTT sehen. Es wird
  /// mit dem naechsten Heartbeat (spaetestens 8 s) verschickt, nicht bei
  /// jedem Tastendruck im Eingabefeld.
  set localCallSign(String value) {
    if (value == _localCallSign) return;
    _localCallSign = value;
    moderation.setOwn(call: value, sid: senderId);
    _sendPresenceToIsolate();
  }

  void _sendPresenceToIsolate() {
    if (!_useNetworkIsolate) return;
    _networkSendPort?.send({
      'cmd': 'presence',
      'callsign': _localCallSign.trim().toUpperCase(),
      'uid': moderation.uid,
    });
    _networkSendPort?.send({'cmd': 'blocked', 'on': _blocked});
  }

  // ---- Netzwahl CB 1 / CB 2 ----
  FunkNet _network = FunkNet.cb1;
  FunkNet get network => _network;
  Cb2Server _cb2Server = Cb2Server.empty;
  bool _switching = false;

  /// Nach dem Umschalten bis zur naechsten PTT nichts Eigenes senden: Roger-
  /// Piep und Echo der letzten Sendung gehoeren noch ins andere Netz.
  bool _holdVoice = false;

  /// Nur fuer Pruefungen am echten Server: auf CB 2 nichts senden
  @visibleForTesting
  static bool cb2ListenOnly = false;

  /// Nur fuer Tests: anderer Server statt CB 1
  @visibleForTesting
  static (String, int)? cb1Address;

  /// Nur fuer Tests: Pfad der opus.dll
  @visibleForTesting
  static String? cb2OpusPath;

  /// Trennt das bisherige Netz vollstaendig und verbindet erst danach das
  /// andere. Kanal und Suchlauf bleiben, [connect] = false bei Power aus.
  Future<void> switchNetwork(
    FunkNet next, {
    Cb2Server? server,
    bool connect = true,
  }) async {
    if (!_useNetworkIsolate || _switching) return;
    final newServer = server ?? _cb2Server;
    if (next == _network && (next == FunkNet.cb1 || newServer == _cb2Server)) {
      return;
    }
    if (next == FunkNet.cb2 && !newServer.complete) {
      throw StateError('Für CB 2 fehlen die Serverdaten');
    }
    _switching = true;
    try {
      AppLogger.info(
        'MQTT',
        'Netz umschalten: ${_network.name} -> ${next.name}',
      );
      _network = next;
      _cb2Server = newServer;
      _holdVoice = true;
      _localPtt = false;
      while (_connectInProgress) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      _stopNetworkIsolate();
      _clearStationData();
      _spectrumTalkers.clear();
      _spectrumRecent.clear();
      state = LinkState.offline;
      notifyListeners();
    } finally {
      _switching = false;
    }
    if (connect) await this.connect();
  }

  /// Ab sofort kommt aus dem alten Netz nichts mehr an (Empfangsweg ist zu),
  /// auch wenn sein Isolate sich erst noch sauber abmeldet.
  void _stopNetworkIsolate() {
    final isolate = _networkIsolate;
    _networkSendPort?.send({'cmd': 'shutdown'});
    _networkReceivePort?.close();
    _networkReceivePort = null;
    _networkIsolate = null;
    _networkSendPort = null;
    _networkReady = null;
    _networkConnected = false;
    moderation.onDisconnected();
    cb2Config.onDisconnected();
    if (isolate != null) {
      Timer(const Duration(seconds: 2), () {
        isolate.kill(priority: Isolate.immediate);
      });
    }
  }

  // ---- Moderation ----
  bool _publishModeration(Uint8List message) {
    // Die Sperrliste gehoert nur auf den eigenen Server
    if (_network != FunkNet.cb1) return false;
    if (state != LinkState.online) return false;
    if (_useNetworkIsolate) {
      final port = _networkSendPort;
      if (port == null) return false;
      port.send({'cmd': 'publishMod', 'message': message});
      return true;
    }
    final c = _client;
    if (c == null) return false;
    c.publishMessage(
      moderationTopic,
      MqttQos.atLeastOnce,
      Uint8Buffer()..addAll(message),
      retain: true,
    );
    return true;
  }

  bool _publishCb2Config(Uint8List message) {
    final port = _networkSendPort;
    if (_network != FunkNet.cb1 || state != LinkState.online || port == null) {
      return false;
    }
    port.send({'cmd': 'publishCb2Config', 'message': message});
    return true;
  }

  /// Sprachpaket einer gesperrten Station verwerfen
  bool _audioAllowed(Uint8List packet) {
    if (_blocked) return false;
    if (packet.length < 10) return true;
    final sender = ByteData.sublistView(packet).getUint32(4);
    final sid = sender & 0x7FFFFFFF;
    if (sender != sid) moderation.noteGateway(sid);
    return sid == senderId || moderation.levelOf(sid) == ModerationLevel.none;
  }

  /// Statusmeldung nach der Sperrliste: gesperrt = weg (null), Mikrofon
  /// gesperrt = anwesend, aber nie sendend
  Map<String, dynamic>? _filterCtl(Map<String, dynamic> message) {
    moderation.observe(message);
    if (_blocked) return null;
    final sid = (message['sid'] as num?)?.toInt();
    if (sid == null || sid == senderId) return message;
    switch (moderation.levelOf(sid)) {
      case ModerationLevel.none:
        return message;
      case ModerationLevel.ban:
        return null;
      case ModerationLevel.mute:
        if (message['ptt'] != true && message['tx'] != true) return message;
        return {...message, 'tx': false}..remove('ptt');
    }
  }

  String _sentUid = '';

  void _onModerationChanged() {
    if (_sentUid != moderation.uid) {
      _sentUid = moderation.uid;
      _sendPresenceToIsolate();
    }
    // Laufende Sendungen und Anzeigen gesperrter Stationen sofort beenden
    final known = <int>{
      ..._stations.keys,
      for (final talkers in _spectrumTalkers.values) ...talkers.keys,
    };
    for (final sid in known) {
      if (sid == senderId) continue;
      final level = moderation.levelOf(sid);
      if (level == ModerationLevel.none) continue;
      _talkingStations.remove(sid);
      for (final talkers in _spectrumTalkers.values) {
        talkers.remove(sid);
      }
      final ch = _joined;
      if (ch != null) _ctlCtl.add({'sid': sid, 'ch': ch, 'ptt': false});
      if (level == ModerationLevel.ban) {
        _stationCallSigns.remove(sid);
        _stations.remove(sid);
        _mapStationRegistry.removeSender(sid);
      }
    }
    final blocked = moderation.banned;
    if (blocked != _blocked) {
      _blocked = blocked;
      AppLogger.info(
        'MODERATION',
        blocked ? 'Zugang gesperrt: Funk verlassen' : 'Zugang wieder frei',
      );
      if (blocked) {
        _localPtt = false;
        _clearStationData();
        _spectrumTalkers.clear();
      }
      _networkSendPort?.send({'cmd': 'blocked', 'on': blocked});
      if (!blocked) _sendCtl({'hb': true});
    }
    notifyListeners();
  }

  double? _locationLatitude;
  double? _locationLongitude;
  bool _locationSharingEnabled = false;
  bool _publishLocationCoordinates = false;
  bool _localPtt = false;
  Timer? _heartbeat;
  Timer? _stationRefresh;

  List<double> get spectrumLevels {
    final now = DateTime.now();
    return List<double>.generate(80, (index) {
      final channel = index + 1;
      final talkers = _spectrumTalkers[channel];
      talkers?.removeWhere(
        (_, seen) => now.difference(seen) > const Duration(seconds: 24),
      );
      if (talkers?.isEmpty ?? false) _spectrumTalkers.remove(channel);
      final active =
          talkers?.values.any(
            (seen) => now.difference(seen) <= const Duration(seconds: 24),
          ) ??
          false;
      if (active) {
        final pulse =
            math.sin(now.millisecondsSinceEpoch / 180 + channel) * 0.07;
        return 0.76 + pulse;
      }
      final recent = _spectrumRecent[channel];
      if (recent == null) return 0;
      final age = now.difference(recent).inMilliseconds;
      if (age >= 1400) return 0;
      return 0.68 * (1 - age / 1400);
    });
  }

  void _recordSpectrumActivity(Map<String, dynamic> message) {
    if (!_useNetworkIsolate) return;
    final channel = (message['ch'] as num?)?.toInt();
    final sender = (message['sid'] as num?)?.toInt();
    if (channel == null || channel < 1 || channel > 80 || sender == null) {
      return;
    }

    final now = DateTime.now();
    if (message['ptt'] == true) {
      (_spectrumTalkers[channel] ??= <int, DateTime>{})[sender] = now;
      _spectrumRecent[channel] = now;
    } else if (message['ptt'] == false) {
      _spectrumTalkers[channel]?.remove(sender);
      if (_spectrumTalkers[channel]?.isEmpty ?? false) {
        _spectrumTalkers.remove(channel);
      }
      _spectrumRecent[channel] = now;
    } else if (message['hb'] == true && message['tx'] == false) {
      final wasActive = _spectrumTalkers[channel]?.remove(sender) != null;
      if (_spectrumTalkers[channel]?.isEmpty ?? false) {
        _spectrumTalkers.remove(channel);
      }
      if (wasActive) _spectrumRecent[channel] = now;
    } else if (message['hb'] == true &&
        _spectrumTalkers[channel]?.containsKey(sender) == true) {
      _spectrumTalkers[channel]![sender] = now;
    }
  }

  int get stationCount {
    _pruneStationData();
    return state == LinkState.online ? math.max(1, _stations.length) : 0;
  }

  List<MapStation> get mapStations {
    final stations = _mapStationRegistry.stations().toList();
    if (state == LinkState.online &&
        _locationSharingEnabled &&
        _locationLatitude != null &&
        _locationLongitude != null &&
        _joined != null) {
      final ownKey = localCallSign.trim().toUpperCase();
      stations.removeWhere(
        (station) =>
            station.senderId == senderId ||
            (ownKey.isNotEmpty && station.callSign == ownKey),
      );
      stations.add(
        MapStation(
          senderId: senderId,
          channel: _joined!,
          callSign: ownKey.isEmpty ? 'Eigene Station' : ownKey,
          latitude: _locationLatitude!,
          longitude: _locationLongitude!,
          lastSeen: DateTime.now(),
          transmitting: _localPtt,
        ),
      );
    }
    return List<MapStation>.unmodifiable(stations);
  }

  /// Wie [stationCallSigns], zusaetzlich mit Kennung (gleiche Reihenfolge)
  List<StationEntry> stationEntries(String ownCallSign) {
    final labels = stationCallSigns(ownCallSign);
    if (_stations.isEmpty) {
      return [
        for (final label in labels)
          StationEntry(sid: senderId, label: label, own: true),
      ];
    }
    final sids = _stations.keys.toList();
    return [
      for (var i = 0; i < labels.length && i < sids.length; i++)
        StationEntry(sid: sids[i], label: labels[i], own: sids[i] == senderId),
    ];
  }

  List<String> stationCallSigns(String ownCallSign) {
    _pruneStationData();
    if (state != LinkState.online) return const [];
    final own = ownCallSign.trim().isEmpty
        ? 'Eigene Station'
        : ownCallSign.trim();
    final stations = _stations.keys.map((sid) {
      if (sid == senderId) return own;
      final callSign = _stationCallSigns[sid];
      return callSign?.isNotEmpty == true
          ? callSign!
          : 'Station ${sid.toRadixString(16).toUpperCase()}';
    }).toList();
    return stations.isEmpty ? [own] : stations;
  }

  String? get activeTalkerCallSign {
    _pruneStationData();
    final remoteTalkers = _talkingStations.keys
        .where((sid) => sid != senderId)
        .toList();
    if (remoteTalkers.isEmpty) return null;
    remoteTalkers.sort(
      (a, b) => _talkingStations[b]!.compareTo(_talkingStations[a]!),
    );
    final sid = remoteTalkers.first;
    return _stationCallSigns[sid] ??
        'Station ${sid.toRadixString(16).toUpperCase()}';
  }

  void _pruneStationData() {
    final now = DateTime.now();
    final expired = _stations.entries
        .where((entry) => now.difference(entry.value).inSeconds > 25)
        .map((entry) => entry.key)
        .toSet();
    _stations.removeWhere((sid, _) => expired.contains(sid));
    for (final sid in expired) {
      _stationCallSigns.remove(sid);
      _talkingStations.remove(sid);
    }
    _talkingStations.removeWhere(
      (sid, seen) =>
          !_stations.containsKey(sid) || now.difference(seen).inSeconds > 25,
    );
  }

  void _clearStationData({bool clearMap = true}) {
    _stations.clear();
    _stationCallSigns.clear();
    _talkingStations.clear();
    if (clearMap) _mapStationRegistry.clear();
  }

  String topic(int ch, String sub) => '${AppConfig.topicPrefix}/ch/$ch/$sub';

  Future<void> connect() async {
    if (_connectInProgress || _switching || transportConnected) return;
    AppLogger.info(
      'MQTT',
      _network == FunkNet.cb2
          ? 'Verbindungsaufbau gestartet (CB 2)'
          : 'Verbindungsaufbau gestartet (Host: ${AppConfig.mqttHost}:${AppConfig.mqttPort}, Isolate-Modus: $_useNetworkIsolate)',
    );
    if (_useNetworkIsolate) {
      _connectInProgress = true;
      state = LinkState.connecting;
      notifyListeners();
      try {
        await _ensureNetworkIsolate();
        _sendPresenceToIsolate();
        _networkSendPort?.send({
          'cmd': 'connect',
          'channel': _joined,
          'scan': _wild,
        });
      } catch (e, st) {
        AppLogger.error(
          'MQTT',
          'Fehler beim Starten des Netzwerk-Isolates',
          e,
          st,
        );
        state = LinkState.offline;
        notifyListeners();
      } finally {
        _connectInProgress = false;
      }
      return;
    }
    _connectInProgress = true;
    state = LinkState.connecting;
    notifyListeners();

    final c =
        MqttServerClient.withPort(
            AppConfig.mqttHost,
            clientId,
            AppConfig.mqttPort,
          )
          ..keepAlivePeriod = 20
          ..disconnectOnNoResponsePeriod = 30
          ..autoReconnect = true
          ..logging(on: false)
          ..onConnected = _onConnected
          ..onDisconnected = _onDisconnected
          ..onAutoReconnect = _onAutoReconnect
          ..onAutoReconnected = _onConnected;
    _client = c;

    try {
      if (AppConfig.mqttUser.isEmpty) {
        await c.connect().timeout(const Duration(seconds: 10));
      } else {
        await c
            .connect(AppConfig.mqttUser, AppConfig.mqttPassword)
            .timeout(const Duration(seconds: 10));
      }
      await _updatesSubscription?.cancel();
      _updatesSubscription = c.updates?.listen(
        _onMessages,
        onError: (Object e) {
          AppLogger.error('MQTT', 'Fehler im Hauptprozess-Updates-Stream', e);
        },
      );
    } catch (e, st) {
      AppLogger.error(
        'MQTT',
        'Verbindungsfehler im Hauptprozess (Timeout/Socket)',
        e,
        st,
      );
      try {
        c.disconnect();
      } catch (_) {}
      state = LinkState.offline;
      notifyListeners();
    } finally {
      _connectInProgress = false;
    }
  }

  Future<void> reconnectIfDisconnected({bool force = false}) async {
    if (_connectInProgress || _switching) return;
    if (!force && transportConnected && state == LinkState.online) return;

    AppLogger.info(
      'MQTT',
      'Wiederverbindung angefordert (force: $force, aktuell: $state, transportConnected: $transportConnected)',
    );

    if (_useNetworkIsolate) {
      await _ensureNetworkIsolate();
      _sendPresenceToIsolate();
      _networkSendPort?.send({'cmd': 'reconnect'});
      return;
    }

    _heartbeat?.cancel();
    await _updatesSubscription?.cancel();
    _updatesSubscription = null;
    final oldClient = _client;
    _client = null;
    oldClient?.onDisconnected = null;
    oldClient?.onAutoReconnected = null;
    try {
      oldClient?.disconnect();
    } catch (_) {}
    _localPtt = false;
    _clearStationData(clearMap: false);
    state = LinkState.offline;
    notifyListeners();
    await connect();
  }

  void _onMessages(List<MqttReceivedMessage<MqttMessage>> msgs) {
    for (final m in msgs) {
      final pm = m.payload;
      if (pm is! MqttPublishMessage) continue;
      final bytes = Uint8List.fromList(pm.payload.message);
      if (m.topic == moderationTopic) {
        final checked = _modGate.check(bytes);
        if (checked != null) moderation.onMessage(checked);
      } else if (m.topic.endsWith('/audio')) {
        if (_audioAllowed(bytes)) _audioCtl.add(bytes);
      } else if (m.topic.endsWith('/ctl')) {
        try {
          final j = _filterCtl(
            jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          );
          if (j == null) continue;
          _handleCtl(j);
          _ctlCtl.add(j);
        } catch (e) {
          AppLogger.warn(
            'MQTT',
            'Fehler beim Parsen der Steuerungsnachricht: $e',
          );
        }
      }
    }
  }

  Future<void> _ensureNetworkIsolate() async {
    if (_networkSendPort != null) return;
    final pending = _networkReady;
    if (pending != null) return pending.future;

    final ready = Completer<void>();
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    _networkReady = ready;
    _networkReceivePort = receivePort;
    receivePort.listen(_handleNetworkMessage);
    errorPort.listen((dynamic errorData) {
      if (errorData is List && errorData.length >= 2) {
        AppLogger.error(
          'MQTT',
          'Unbehandelter Fehler im Netzwerk-Isolate: ${errorData[0]}',
          errorData[0],
          StackTrace.fromString(errorData[1].toString()),
        );
      } else {
        AppLogger.error(
          'MQTT',
          'Fehler-Signal aus Netzwerk-Isolate: $errorData',
        );
      }
    });

    try {
      AppLogger.info('MQTT', 'Starte cbfunk-mqtt Isolate...');
      final cb2 = _network == FunkNet.cb2;
      _networkIsolate = await Isolate.spawn<Map<String, Object>>(
        cb2 ? cb2NetworkWorker : _mqttNetworkWorker,
        <String, Object>{
          'mainPort': receivePort.sendPort,
          if (cb2) ...{
            'url': _cb2Server.url,
            'username': _cb2Server.user,
            'password': _cb2Server.password,
            'listenOnly': cb2ListenOnly,
            'opusPath': ?cb2OpusPath,
          } else ...{
            'host': cb1Address?.$1 ?? AppConfig.mqttHost,
            'port': cb1Address?.$2 ?? AppConfig.mqttPort,
            'cb2Topic': cb2Config.topic,
            'username': AppConfig.mqttUser,
            'password': AppConfig.mqttPassword,
          },
          'topicPrefix': AppConfig.topicPrefix,
          'clientId': clientId,
          'senderId': senderId,
          'modTopic': moderationTopic,
          'modKey': moderation.publicKey,
          'logPath': AppLogger.logFilePath,
        },
        debugName: cb2 ? 'cbfunk-cb2' : 'cbfunk-mqtt',
        onExit: receivePort.sendPort,
        onError: errorPort.sendPort,
      );
      await ready.future.timeout(const Duration(seconds: 6));
      AppLogger.info('MQTT', 'Netzwerk-Isolate erfolgreich bereit');
    } catch (e, st) {
      AppLogger.error(
        'MQTT',
        'Netzwerk-Isolate konnte nicht initialisiert werden',
        e,
        st,
      );
      receivePort.close();
      errorPort.close();
      _networkReceivePort = null;
      _networkReady = null;
      _networkSendPort = null;
      _networkIsolate = null;
      rethrow;
    }
  }

  /// Nur fuer Tests: Nachricht wie vom Netzwerk-Isolate
  @visibleForTesting
  void debugHandleMessage(Map<String, Object?> message) =>
      _handleNetworkMessage(message);

  void _handleNetworkMessage(dynamic message) {
    if (message == null) {
      AppLogger.warn(
        'MQTT',
        'Netzwerk-Isolate wurde beendet/geschlossen (onExit empfangen)',
      );
      _networkSendPort = null;
      _networkIsolate = null;
      _networkReady = null;
      _networkReceivePort?.close();
      _networkReceivePort = null;
      _networkConnected = false;
      moderation.onDisconnected();
      cb2Config.onDisconnected();
      state = LinkState.offline;
      notifyListeners();
      return;
    }
    if (message is! Map) return;
    switch (message['kind']) {
      case 'ready':
        _networkSendPort = message['port'] as SendPort?;
        if (!(_networkReady?.isCompleted ?? true)) {
          _networkReady!.complete();
        }
        break;
      case 'state':
        _stationRefresh ??= Timer.periodic(
          const Duration(seconds: 8),
          (_) => notifyListeners(),
        );
        final wasConnected = _networkConnected;
        _networkConnected = message['connected'] == true;
        state = _networkConnected
            ? LinkState.online
            : (message['connecting'] == true
                  ? LinkState.connecting
                  : LinkState.offline);
        if (wasConnected != _networkConnected) {
          AppLogger.info(
            'MQTT',
            'Statusänderung: state=$state (connected=$_networkConnected)',
          );
          _networkConnected
              ? moderation.onConnected()
              : moderation.onDisconnected();
          _networkConnected && _network == FunkNet.cb1
              ? cb2Config.onConnected()
              : cb2Config.onDisconnected();
        }
        notifyListeners();
        break;
      case 'audio':
        final packet = message['packet'];
        if (packet is TransferableTypedData) {
          final bytes = packet.materialize().asUint8List();
          if (_audioAllowed(bytes)) _audioCtl.add(bytes);
        }
        break;
      case 'mod':
        final bytes = message['message'];
        if (bytes is Uint8List) moderation.onMessage(bytes);
        break;
      case 'cb2Config':
        final bytes = message['message'];
        if (bytes is Uint8List) unawaited(cb2Config.onMessage(bytes));
        break;
      case 'ctl':
        final raw = message['data'];
        final data = raw is Map<String, dynamic> ? _filterCtl(raw) : null;
        if (data != null) {
          _recordSpectrumActivity(data);
          _handleCtl(data);
          _ctlCtl.add(data);
        }
        break;
      case 'log':
        final level = message['level'] as String? ?? 'INFO';
        final msg = message['msg'] as String? ?? '';
        final err = message['err'];
        AppLogger.log(level, 'MQTT-ISOLATE', msg, err);
        break;
    }
  }

  void _handleCtl(Map<String, dynamic> j) {
    final sid = (j['sid'] as num?)?.toInt();
    final ch = (j['ch'] as num?)?.toInt();
    if (sid == null || ch == null || ch < 1 || ch > 80) return;

    final callSign = j['callsign'];
    final mapChanged = _mapStationRegistry.update(j);

    if (ch != _joined) {
      if (mapChanged) notifyListeners();
      return;
    }
    _pruneStationData();
    final before = _stations.length;
    _stations[sid] = DateTime.now();
    if (callSign is String && callSign.trim().isNotEmpty) {
      _stationCallSigns[sid] = callSign.trim().toUpperCase();
    }
    final ptt = j['ptt'] ?? (j['hb'] == true ? j['tx'] : null);
    if (ptt == true) {
      _talkingStations[sid] = DateTime.now();
    } else if (ptt == false) {
      _talkingStations.remove(sid);
    } else if (j['hb'] == true && _talkingStations.containsKey(sid)) {
      _talkingStations[sid] = DateTime.now();
    }
    final stationChanged = _stations.length != before;
    if (stationChanged) {
      AppLogger.info(
        'MQTT',
        'Stationen auf Kanal $_joined geändert: ${_stations.length} Station(en)',
      );
    }
    if (mapChanged || stationChanged || ptt is bool || callSign is String) {
      notifyListeners();
    }
  }

  void _onConnected() {
    AppLogger.info('MQTT', 'Erfolgreich mit Broker verbunden (online)');
    state = LinkState.online;
    notifyListeners();
    moderation.onConnected();
    _client?.subscribe(moderationTopic, MqttQos.atLeastOnce);
    if (_wild) {
      _subscribeWild();
    } else if (_joined != null) {
      joinChannel(_joined!);
    }
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 8), (_) {
      _sendCtl({'hb': true});
      notifyListeners(); // Stationszahl aktualisieren (Timeout)
    });
  }

  void _onAutoReconnect() {
    AppLogger.warn(
      'MQTT',
      'Verbindung verloren, automatische Neuverbindung läuft',
    );
    _heartbeat?.cancel();
    _localPtt = false;
    moderation.onDisconnected();
    state = LinkState.connecting;
    notifyListeners();
  }

  void _onDisconnected() {
    AppLogger.warn('MQTT', 'Vom Broker getrennt (offline)');
    _heartbeat?.cancel();
    moderation.onDisconnected();
    _localPtt = false;
    _clearStationData(clearMap: false);
    state = LinkState.offline;
    notifyListeners();
  }

  void disconnect() {
    AppLogger.info('MQTT', 'Verbindung wird getrennt');
    moderation.onDisconnected();
    cb2Config.onDisconnected();
    if (_useNetworkIsolate) {
      _networkSendPort?.send({'cmd': 'disconnect'});
      _networkConnected = false;
      _localPtt = false;
      _clearStationData(clearMap: false);
      state = LinkState.offline;
      notifyListeners();
      return;
    }
    _heartbeat?.cancel();
    _updatesSubscription?.cancel();
    _updatesSubscription = null;
    try {
      _client?.disconnect();
    } catch (_) {}
    _client = null;
    _localPtt = false;
    _clearStationData(clearMap: false);
    state = LinkState.offline;
    notifyListeners();
  }

  // ---- Suchlauf: Wildcard-Abo auf alle Kanaele ----
  bool _wild = false;
  String get _wildAudio => '${AppConfig.topicPrefix}/ch/+/audio';
  String get _wildCtl => '${AppConfig.topicPrefix}/ch/+/ctl';

  void _subscribeWild() {
    final c = _client;
    if (c == null || state != LinkState.online) return;
    c.subscribe(_wildAudio, MqttQos.atMostOnce);
    c.subscribe(_wildCtl, MqttQos.atLeastOnce);
  }

  /// Suchlauf an/aus. Waehrend des Suchlaufs wird alles auf allen Kanaelen
  /// empfangen (Wildcard), das ersetzt das Abo des Einzelkanals.
  void setScan(bool on) {
    if (_wild == on) return;
    _wild = on;
    AppLogger.info('MQTT', 'Suchlauf ${on ? "aktiviert" : "deaktiviert"}');
    if (_useNetworkIsolate) {
      _networkSendPort?.send({'cmd': 'scan', 'on': on});
      notifyListeners();
      return;
    }
    final c = _client;
    if (c == null || state != LinkState.online) return;
    final ch = _joined;
    if (on) {
      if (ch != null) {
        c.unsubscribe(topic(ch, 'audio'));
        c.unsubscribe(topic(ch, 'ctl'));
      }
      _subscribeWild();
    } else {
      c.unsubscribe(_wildAudio);
      c.unsubscribe(_wildCtl);
      if (ch != null) {
        c.subscribe(topic(ch, 'audio'), MqttQos.atMostOnce);
        c.subscribe(topic(ch, 'ctl'), MqttQos.atLeastOnce);
        _sendCtl({'hb': true});
      }
    }
    notifyListeners();
  }

  void joinChannel(int ch) {
    AppLogger.info('MQTT', 'Kanal $ch beitreten (bisher: $_joined)');
    if (_useNetworkIsolate) {
      if (_joined != ch) _clearStationData(clearMap: false);
      _joined = ch;
      _networkSendPort?.send({'cmd': 'join', 'channel': ch});
      notifyListeners();
      return;
    }
    if (_wild) {
      // im Suchlauf nur merken, welcher Kanal gerade angezeigt wird
      if (_joined != ch) _clearStationData(clearMap: false);
      _joined = ch;
      notifyListeners();
      return;
    }
    final c = _client;
    if (c == null || state != LinkState.online) {
      _joined = ch;
      return;
    }
    if (_joined != null && _joined != ch) {
      c.unsubscribe(topic(_joined!, 'audio'));
      c.unsubscribe(topic(_joined!, 'ctl'));
      _clearStationData(clearMap: false);
    }
    _joined = ch;
    c.subscribe(topic(ch, 'audio'), MqttQos.atMostOnce);
    c.subscribe(topic(ch, 'ctl'), MqttQos.atLeastOnce);
    _sendCtl({'hb': true});
    notifyListeners();
  }

  void _sendCtl(Map<String, dynamic> extra) {
    if (_blocked) return;
    final data = <String, Object?>{
      ...extra,
      if (moderation.uid.isNotEmpty) 'uid': moderation.uid,
      if (localCallSign.trim().isNotEmpty)
        'callsign': localCallSign.trim().toUpperCase(),
      'loc': _locationSharingEnabled,
      'tx': _localPtt,
      if (_locationSharingEnabled &&
          _publishLocationCoordinates &&
          _locationLatitude != null &&
          _locationLongitude != null) ...{
        'lat': _locationLatitude,
        'lon': _locationLongitude,
      },
    };
    if (_useNetworkIsolate) {
      _networkSendPort?.send({'cmd': 'publishCtl', 'data': data});
      return;
    }
    final c = _client;
    final ch = _joined;
    if (c == null || state != LinkState.online || ch == null) return;
    final buf = Uint8Buffer()
      ..addAll(utf8.encode(jsonEncode({'sid': senderId, 'ch': ch, ...data})));
    c.publishMessage(topic(ch, 'ctl'), MqttQos.atLeastOnce, buf);
  }

  void setLocationCoordinates({
    required double? latitude,
    required double? longitude,
    required bool precise,
    required bool enabled,
  }) {
    _locationSharingEnabled = enabled;
    _publishLocationCoordinates = false;
    if (!enabled) {
      _locationLatitude = null;
      _locationLongitude = null;
      _mapStationRegistry.removeSender(senderId, callSign: localCallSign);
    } else if (latitude != null &&
        longitude != null &&
        latitude.isFinite &&
        longitude.isFinite &&
        latitude >= -90 &&
        latitude <= 90 &&
        longitude >= -180 &&
        longitude <= 180) {
      _locationLatitude = LocationPrivacy.shareCoordinate(
        latitude,
        precise: precise,
      );
      _locationLongitude = LocationPrivacy.shareCoordinate(
        longitude,
        precise: precise,
      );
      _publishLocationCoordinates = true;
    }
    _sendCtl({'hb': true});
  }

  void publishPtt(int ch, bool on, int antennaDb) {
    if (ch != _joined) return;
    if (on && !moderation.mayTransmit) return;
    if (on) _holdVoice = false;
    _localPtt = on;
    _recordSpectrumActivity(<String, dynamic>{
      'sid': senderId,
      'ch': ch,
      'ptt': on,
    });
    AppLogger.info(
      'MQTT',
      'PTT $ch gesendet: ${on ? "AN" : "AUS"} (Antenne: ${antennaDb}dB)',
    );
    _sendCtl({'ptt': on, 'ant_db': antennaDb});
  }

  void publishAudio(Uint8List packet) {
    if (!moderation.mayTransmit) return;
    if (_holdVoice &&
        packet.length >= 8 &&
        (ByteData.sublistView(packet).getUint32(4) & 0x7FFFFFFF) == senderId) {
      return;
    }
    if (_useNetworkIsolate) {
      _networkSendPort?.send({
        'cmd': 'publishAudio',
        'packet': TransferableTypedData.fromList([packet]),
      });
      return;
    }
    final c = _client;
    final ch = _joined;
    if (c == null || state != LinkState.online || ch == null) return;
    final buf = Uint8Buffer()..addAll(packet);
    c.publishMessage(topic(ch, 'audio'), MqttQos.atMostOnce, buf);
  }

  @override
  void dispose() {
    AppLogger.info('MQTT', 'MqttService wird disposed');
    cb2Config.dispose();
    moderation
      ..removeListener(_onModerationChanged)
      ..publisher = null
      ..dispose();
    if (_useNetworkIsolate) {
      _networkSendPort?.send({'cmd': 'shutdown'});
      _networkReceivePort?.close();
      _networkIsolate?.kill(priority: Isolate.immediate);
      _networkReceivePort = null;
      _networkIsolate = null;
      _networkSendPort = null;
      _networkReady = null;
    }
    _heartbeat?.cancel();
    _stationRefresh?.cancel();
    _updatesSubscription?.cancel();
    try {
      _client?.disconnect();
    } catch (_) {}
    _audioCtl.close();
    _ctlCtl.close();
    super.dispose();
  }
}

/// Owns the Windows MQTT socket and packet callbacks outside Flutter's UI
/// isolate. Only compact state/audio messages cross back to the UI isolate.
void _mqttNetworkWorker(Map<String, Object> args) {
  final mainPort = args['mainPort']! as SendPort;
  final logPath = args['logPath'] as String? ?? '';

  void writeIsolateLog(String level, String msg, [Object? err]) {
    final now = DateTime.now();
    final timeStr = AppLogger.formatTimestamp(now);
    final sb = StringBuffer('$timeStr [$level] [MQTT-ISOLATE] $msg');
    if (err != null) sb.write(' | FEHLER: $err');
    sb.writeln();
    try {
      // Der Haupt-Isolate schreibt die Zeile ins Log.
      mainPort.send({
        'kind': 'log',
        'level': level,
        'msg': msg,
        'err': err?.toString(),
      });
    } catch (_) {
      if (logPath.isNotEmpty) AppLogger.appendRaw(logPath, sb.toString());
    }
  }

  runZonedGuarded(
    () {
      final commands = ReceivePort();
      mainPort.send({'kind': 'ready', 'port': commands.sendPort});

      final host = args['host']! as String;
      final port = args['port']! as int;
      final username = args['username']! as String;
      final password = args['password']! as String;
      final prefix = args['topicPrefix']! as String;
      final clientId = args['clientId']! as String;
      final senderId = args['senderId']! as int;
      final modTopic = args['modTopic']! as String;
      final modGate = ModerationGate(args['modKey']! as String);
      final cb2Topic = args['cb2Topic']! as String;
      final cb2Gate = Cb2ConfigGate(args['modKey']! as String);
      MqttServerClient? client;
      StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? updates;
      Timer? heartbeat;
      bool connecting = false;
      bool connected = false;
      bool scanning = false;
      bool stopping = false;
      bool localTx = false;
      int? channel;
      // Rufzeichen fuer die Heartbeats dieses Isolates (vom Haupt-Isolate)
      String callSign = '';
      // Feste ID der Installation; blocked = vom Admin gesperrt: nur noch
      // die Sperrliste mitlesen, sonst weder senden noch empfangen
      String uid = '';
      bool blocked = false;
      String topic(int ch, String sub) => '$prefix/ch/$ch/$sub';

      /// Heartbeats tragen das Rufzeichen mit, damit andere Stationen es
      /// auch ohne PTT sehen (wie unter Android).
      Map<String, dynamic> withCallSign(Map<String, dynamic> extra) => {
        if (callSign.isNotEmpty) 'callsign': callSign,
        if (uid.isNotEmpty) 'uid': uid,
        ...extra,
      };

      void sendState() => mainPort.send({
        'kind': 'state',
        'connected': connected,
        'connecting': connecting,
      });

      void sendCtl(Map<String, dynamic> extra) {
        final c = client;
        final ch = channel;
        if (c == null || !connected || ch == null || blocked) return;
        try {
          final payload = Uint8Buffer()
            ..addAll(
              utf8.encode(jsonEncode({'sid': senderId, 'ch': ch, ...extra})),
            );
          c.publishMessage(topic(ch, 'ctl'), MqttQos.atLeastOnce, payload);
        } catch (e) {
          writeIsolateLog('WARN', 'Fehler beim Senden von ctl-Nachricht', e);
        }
      }

      void subscribeModeration() {
        try {
          client?.subscribe(modTopic, MqttQos.atLeastOnce);
        } catch (e) {
          writeIsolateLog('ERROR', 'Sperrliste abonnieren fehlgeschlagen', e);
        }
      }

      void subscribeCb2Config() {
        try {
          client?.subscribe(cb2Topic, MqttQos.atLeastOnce);
        } catch (e) {
          writeIsolateLog('ERROR', 'CB-2-Daten abonnieren fehlgeschlagen', e);
        }
      }

      void subscribeCurrentChannel() {
        final c = client;
        if (c == null || !connected || blocked) return;
        try {
          if (scanning) {
            writeIsolateLog(
              'INFO',
              'Abonniere Wildcard-Suchlauf ($prefix/ch/+/audio)',
            );
            c.subscribe('$prefix/ch/+/audio', MqttQos.atMostOnce);
          } else if (channel != null) {
            writeIsolateLog(
              'INFO',
              'Abonniere Kanal $channel Audio und Spectrum-Status',
            );
            c.subscribe(topic(channel!, 'audio'), MqttQos.atMostOnce);
          }
          // Windows-Spektrumanzeige: nur kompakte PTT-Steuerdaten aller Kanaele.
          // Audio bleibt weiterhin ausschliesslich am Kanal-/Suchlauf-Abo.
          c.subscribe('$prefix/ch/+/ctl', MqttQos.atLeastOnce);
        } catch (e) {
          writeIsolateLog('ERROR', 'Abonnieren fehlgeschlagen', e);
        }
      }

      void onConnected() {
        writeIsolateLog('INFO', 'Broker-Verbindung erfolgreich hergestellt');
        connected = true;
        connecting = false;
        sendState();
        subscribeModeration();
        subscribeCb2Config();
        subscribeCurrentChannel();
        sendCtl(withCallSign({'hb': true, 'tx': localTx}));
        heartbeat?.cancel();
        heartbeat = Timer.periodic(const Duration(seconds: 8), (_) {
          sendCtl(withCallSign({'hb': true, 'tx': localTx}));
        });
      }

      // Verbindung abgerissen, mqtt_client verbindet selbst neu: Anzeige auf
      // "Verbinde ..." statt weiter "Online" (Pakete gehen sonst ins Leere).
      void onAutoReconnect() {
        writeIsolateLog(
          'WARN',
          'Verbindung verloren, automatische Neuverbindung läuft',
        );
        connected = false;
        connecting = true;
        localTx = false;
        heartbeat?.cancel();
        sendState();
      }

      void onDisconnected() {
        writeIsolateLog('WARN', 'Broker-Verbindung getrennt (onDisconnected)');
        connected = false;
        connecting = false;
        localTx = false;
        heartbeat?.cancel();
        sendState();
      }

      Future<void> doConnect() async {
        if (connecting || connected || stopping) return;
        connecting = true;
        sendState();
        heartbeat?.cancel();
        await updates?.cancel();
        updates = null;
        final previousClient = client;
        client = null;
        previousClient?.onDisconnected = null;
        previousClient?.onAutoReconnect = null;
        previousClient?.onAutoReconnected = null;
        try {
          previousClient?.disconnect();
        } catch (_) {}

        writeIsolateLog(
          'INFO',
          'Verbinde mit $host:$port (ClientId: $clientId)...',
        );
        final c = MqttServerClient.withPort(host, clientId, port)
          ..keepAlivePeriod = 20
          ..disconnectOnNoResponsePeriod = 30
          ..autoReconnect = true
          ..logging(on: false)
          ..onConnected = onConnected
          ..onDisconnected = onDisconnected
          ..onAutoReconnect = onAutoReconnect
          ..onAutoReconnected = onConnected;
        client = c;
        try {
          if (username.isEmpty) {
            await c.connect().timeout(const Duration(seconds: 10));
          } else {
            await c
                .connect(username, password)
                .timeout(const Duration(seconds: 10));
          }
          await updates?.cancel();
          updates = c.updates?.listen(
            (messages) {
              for (final message in messages) {
                final mqttMessage = message.payload;
                if (mqttMessage is! MqttPublishMessage) continue;
                final bytes = Uint8List.fromList(mqttMessage.payload.message);
                if (message.topic == modTopic) {
                  final checked = modGate.check(bytes);
                  if (checked != null) {
                    mainPort.send({'kind': 'mod', 'message': checked});
                  }
                } else if (message.topic == cb2Topic) {
                  final checked = cb2Gate.check(bytes);
                  if (checked != null) {
                    mainPort.send({'kind': 'cb2Config', 'message': checked});
                  }
                } else if (message.topic.endsWith('/audio')) {
                  mainPort.send({
                    'kind': 'audio',
                    'packet': TransferableTypedData.fromList([bytes]),
                  });
                } else if (message.topic.endsWith('/ctl')) {
                  try {
                    final json = jsonDecode(utf8.decode(bytes));
                    if (json is Map<String, dynamic>) {
                      mainPort.send({'kind': 'ctl', 'data': json});
                    }
                  } catch (_) {}
                }
              }
            },
            onError: (Object e) {
              writeIsolateLog('ERROR', 'Fehler im updates-Stream', e);
            },
          );
          if (c.connectionStatus?.state != MqttConnectionState.connected) {
            writeIsolateLog(
              'WARN',
              'Verbindungsstatus nach connect: ${c.connectionStatus?.state}',
            );
            connected = false;
            connecting = false;
            sendState();
          }
        } catch (e) {
          writeIsolateLog(
            'ERROR',
            'Verbindungsfehler oder Timeout bei $host:$port',
            e,
          );
          try {
            c.disconnect();
          } catch (_) {}
          if (identical(client, c)) client = null;
          connected = false;
          connecting = false;
          sendState();
        }
      }

      Future<void> doDisconnect() async {
        writeIsolateLog('INFO', 'doDisconnect aufgerufen');
        heartbeat?.cancel();
        await updates?.cancel();
        updates = null;
        final oldClient = client;
        client = null;
        connected = false;
        connecting = false;
        oldClient?.onDisconnected = null;
        oldClient?.onAutoReconnect = null;
        oldClient?.onAutoReconnected = null;
        try {
          oldClient?.disconnect();
        } catch (_) {}
        sendState();
      }

      commands.listen(
        (dynamic raw) {
          if (raw is! Map) return;
          final command = raw['cmd'];
          switch (command) {
            case 'connect':
              channel = (raw['channel'] as num?)?.toInt() ?? channel;
              scanning = raw['scan'] == true;
              unawaited(doConnect());
              break;
            case 'reconnect':
              if (!connected && !connecting) {
                unawaited(doConnect());
              }
              break;
            case 'join':
              final next = (raw['channel'] as num?)?.toInt();
              if (next == null) break;
              final previous = channel;
              channel = next;
              if (connected && !scanning) {
                if (previous != null && previous != next) {
                  try {
                    client?.unsubscribe(topic(previous, 'audio'));
                  } catch (_) {}
                }
                subscribeCurrentChannel();
                sendCtl(withCallSign({'hb': true}));
              }
              break;
            case 'scan':
              final next = raw['on'] == true;
              if (scanning == next) break;
              scanning = next;
              if (connected) {
                if (scanning) {
                  final ch = channel;
                  if (ch != null) {
                    try {
                      client?.unsubscribe(topic(ch, 'audio'));
                    } catch (_) {}
                  }
                  subscribeCurrentChannel();
                } else {
                  try {
                    client?.unsubscribe('$prefix/ch/+/audio');
                  } catch (_) {}
                  subscribeCurrentChannel();
                  sendCtl(withCallSign({'hb': true}));
                }
              }
              break;
            case 'presence':
              final next = raw['callsign'];
              if (next is String) callSign = next.trim().toUpperCase();
              final id = raw['uid'];
              if (id is String) uid = id;
              break;
            case 'blocked':
              final next = raw['on'] == true;
              if (blocked == next) break;
              blocked = next;
              if (!connected) break;
              if (blocked) {
                localTx = false;
                for (final t in [
                  if (scanning)
                    '$prefix/ch/+/audio'
                  else if (channel != null)
                    topic(channel!, 'audio'),
                  '$prefix/ch/+/ctl',
                ]) {
                  try {
                    client?.unsubscribe(t);
                  } catch (_) {}
                }
              } else {
                subscribeCurrentChannel();
                sendCtl(withCallSign({'hb': true}));
              }
              break;
            case 'publishMod':
              final message = raw['message'];
              final c = client;
              if (message is Uint8List && connected && c != null) {
                try {
                  c.publishMessage(
                    modTopic,
                    MqttQos.atLeastOnce,
                    Uint8Buffer()..addAll(message),
                    retain: true,
                  );
                } catch (e) {
                  writeIsolateLog('WARN', 'Sperrliste nicht gesendet', e);
                }
              }
              break;
            case 'publishCb2Config':
              final message = raw['message'];
              final c = client;
              if (message is Uint8List && connected && c != null) {
                try {
                  c.publishMessage(
                    cb2Topic,
                    MqttQos.atLeastOnce,
                    Uint8Buffer()..addAll(message),
                    retain: true,
                  );
                } catch (e) {
                  writeIsolateLog('WARN', 'CB-2-Daten nicht gesendet', e);
                }
              }
              break;
            case 'publishCtl':
              final data = raw['data'];
              if (data is Map<String, dynamic>) {
                final tx = data['tx'];
                if (tx is bool) localTx = tx;
                sendCtl(data);
              }
              break;
            case 'publishAudio':
              final packet = raw['packet'];
              final ch = channel;
              final c = client;
              if (packet is TransferableTypedData &&
                  connected &&
                  !blocked &&
                  ch != null &&
                  c != null) {
                try {
                  final payload = Uint8Buffer()
                    ..addAll(packet.materialize().asUint8List());
                  c.publishMessage(
                    topic(ch, 'audio'),
                    MqttQos.atMostOnce,
                    payload,
                  );
                } catch (e) {
                  writeIsolateLog('WARN', 'publishAudio fehlgeschlagen', e);
                }
              }
              break;
            case 'disconnect':
              unawaited(doDisconnect());
              break;
            case 'shutdown':
              stopping = true;
              unawaited(doDisconnect().whenComplete(commands.close));
              break;
          }
        },
        onError: (Object e) {
          writeIsolateLog('ERROR', 'Fehler im commands ReceivePort', e);
        },
      );
    },
    (Object error, StackTrace stack) {
      writeIsolateLog(
        'ERROR',
        'Ungefangene Zone-Ausnahme im Isolate: $error',
        error,
      );
    },
  );
}
