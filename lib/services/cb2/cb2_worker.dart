import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:typed_data/typed_buffers.dart';

import '../../audio/audio_packet.dart';
import '../../audio/mulaw.dart';
import '../zello/opus_codec.dart';
import 'cb2_client.dart';
import 'cb2_protocol.dart';

/// Netzwerk-Isolate fuer CB 2. Spricht nach innen genau dieselbe Sprache wie
/// das Isolate von CB 1 (Befehle, 'state', 'audio', 'ctl') und uebersetzt nach
/// aussen: Themen, Anwesenheit und Opus statt mu-law. Bedienung und
/// Tonverarbeitung merken von dem anderen Netz nichts.
void cb2NetworkWorker(Map<String, Object> args) {
  final mainPort = args['mainPort']! as SendPort;
  final opusPath = args['opusPath'] as String?;
  if (opusPath != null) OpusLibrary.path = opusPath;

  void log(String level, String msg, [Object? err]) => mainPort.send({
    'kind': 'log',
    'level': level,
    'msg': 'CB2: $msg',
    'err': err?.toString(),
  });

  runZonedGuarded(() {
    final commands = ReceivePort();
    final link = Cb2Link(
      url: args['url']! as String,
      username: args['username']! as String,
      password: args['password']! as String,
      senderId: args['senderId']! as int,
      listenOnly: args['listenOnly'] == true,
      emit: mainPort.send,
      log: log,
    );
    mainPort.send({'kind': 'ready', 'port': commands.sendPort});
    commands.listen((dynamic raw) {
      if (raw is! Map) return;
      if (raw['cmd'] == 'shutdown') {
        unawaited(link.close().whenComplete(commands.close));
      } else {
        link.handle(raw);
      }
    });
  }, (error, stack) => log('ERROR', 'Ungefangener Fehler im Isolate', error));
}

class _Station {
  int channel = 0;
  String name = '';
  bool transmitting = false;
  DateTime seen = DateTime.now();

  /// "Sendet" laut Anwesenheit, aber noch nicht lange genug bestaetigt
  Timer? pending;
}

/// Laufender Empfang einer Station
class _Incoming {
  _Incoming(this.decoder);

  final OpusDecoder decoder;

  /// Vorlauf: noch nicht weitergegebene Pakete (null = laeuft durch)
  List<Uint8List>? held = <Uint8List>[];
  Timer? release;
  Timer? silence;
  int channel = 0;
  int? lastSeq;

  /// Erst bestaetigte Durchgaenge werden angezeigt und hoerbar (Entprellung:
  /// kurze Stoer- oder Restimpulse, z. B. ueber die SVXLink-Bruecke)
  bool confirmed = false;
  int packets = 0;
  int loud = 0;

  void close() {
    release?.cancel();
    silence?.cancel();
    decoder.close();
  }
}

class Cb2Link {
  Cb2Link({
    required this.url,
    required this.username,
    required this.password,
    required this.senderId,
    required this.emit,
    required this.log,
    this.listenOnly = false,
    String? stationId,
  }) : stationId = stationId ?? newCb2StationId();

  final String url;
  final String username;
  final String password;

  /// Kennung dieser App innerhalb des Programms
  final int senderId;

  /// Kennung dieser App im Netz CB 2
  final String stationId;
  final void Function(Map<String, Object?> message) emit;
  final void Function(String level, String msg, [Object? err]) log;

  /// Nur fuer Pruefungen am echten Server: es wird nichts gesendet
  final bool listenOnly;

  /// Vorlauf beim Empfang (10 Pakete = 200 ms). Gemessen: Pakete kommen hier
  /// deutlich unruhiger an als bei CB 1, mit 60 ms gaebe es oft Aussetzer.
  static const int prebufferPackets = 10;
  static const Duration _maxHold = Duration(milliseconds: 350);
  static const Duration _silence = Duration(milliseconds: 500);

  /// Entprellung des Empfangs: Ein Durchgang zaehlt erst ab 12 Paketen
  /// (240 ms), von denen mindestens 6 hoerbaren Pegel haben (Effektivwert
  /// ueber 300 von 32767, etwa -41 dBFS). Kuerzere oder stille Fetzen
  /// (Squelch-Reste, Stille-Pakete einer Bruecke) bleiben stumm und ohne
  /// Anzeige.
  static const int confirmPackets = 12;
  static const int confirmLoudPackets = 6;
  static const double loudRms = 300;

  /// Unbestaetigt nie mehr als 1 s vorhalten (spaeter einsetzende Sprache
  /// soll nicht mit grosser Verzoegerung beginnen)
  static const int _maxUnconfirmed = 50;

  /// "Sendet" aus der Anwesenheit erst nach 0,8 s anzeigen: kurzes Flackern
  /// (an/aus) einer Station schlaegt so weder Spektrum noch Sprecher an
  static const Duration presenceConfirm = Duration(milliseconds: 800);

  /// Stationen melden sich alle 30 s
  static const Duration _stationTimeout = Duration(seconds: 75);

  /// Nach einer Ablehnung den fremden Server nicht im Sekundentakt fragen
  static const Duration _retryDelay = Duration(seconds: 15);

  static const int _rate = 8000;
  static const int _frame = 160;
  static const int _bitrate = 20000;

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updates;
  Timer? _refresh;
  Timer? _announce;
  DateTime _retryAfter = DateTime.fromMillisecondsSinceEpoch(0);
  bool _connecting = false;
  bool _connected = false;
  bool _closing = false;
  bool _scanning = false;
  bool _blocked = false;
  int? _channel;
  String _callSign = '';

  final Map<String, _Station> _stations = {};
  final Map<String, _Incoming> _incoming = {};

  // ------------------------------------------------------------- Befehle

  void handle(Map<dynamic, dynamic> raw) {
    switch (raw['cmd']) {
      case 'connect':
        _channel = (raw['channel'] as num?)?.toInt() ?? _channel;
        _scanning = raw['scan'] == true;
        unawaited(_connect());
      case 'reconnect':
        if (!_connected &&
            !_connecting &&
            DateTime.now().isAfter(_retryAfter)) {
          unawaited(_connect());
        }
      case 'join':
        final next = (raw['channel'] as num?)?.toInt();
        if (next != null) _join(next);
      case 'scan':
        final next = raw['on'] == true;
        if (next == _scanning) return;
        _unsubscribeVoice();
        _scanning = next;
        _dropIncoming();
        _subscribeVoice();
      case 'presence':
        final next = raw['callsign'];
        if (next is! String) return;
        final name = next.trim().toUpperCase();
        if (name == _callSign) return;
        _callSign = name;
        // Nicht bei jedem Tastendruck im Eingabefeld senden
        _announce?.cancel();
        _announce = Timer(const Duration(seconds: 3), _sendPresence);
      case 'blocked':
        final next = raw['on'] == true;
        if (next == _blocked) return;
        _blocked = next;
        if (next) {
          _finishTransmission();
          _clearPresence();
          _unsubscribeVoice();
          _dropIncoming();
        } else {
          _subscribeVoice();
          _sendPresence();
        }
      case 'publishCtl':
        final data = raw['data'];
        if (data is Map && data['ptt'] is bool) _ptt(data['ptt'] as bool);
      case 'publishAudio':
        final packet = raw['packet'];
        if (packet is TransferableTypedData) {
          _sendVoice(packet.materialize().asUint8List());
        }
      case 'disconnect':
        unawaited(_disconnect());
    }
  }

  // --------------------------------------------------------- Verbindung

  void _sendState() => emit({
    'kind': 'state',
    'connected': _connected,
    'connecting': _connecting,
  });

  Future<void> _connect() async {
    if (_connecting || _connected || _closing) return;
    _connecting = true;
    _sendState();
    final uri = Uri.parse(url);
    log('INFO', 'Verbinde mit ${uri.host}');
    final c = createCb2Client(url)
      ..disconnectOnNoResponsePeriod = 30
      ..autoReconnect = true
      ..onConnected = _onConnected
      ..onDisconnected = _onDisconnected
      ..onAutoReconnect = _onAutoReconnect
      ..onAutoReconnected = _onConnected;
    final hello = MqttConnectMessage()
        .withClientIdentifier(c.clientIdentifier)
        .startClean();
    if (!listenOnly) {
      // Bricht die Verbindung ab, meldet der Server uns selbst ab
      hello
          .withWillTopic(Cb2Topics.presence(stationId))
          .withWillMessage('')
          .withWillQos(MqttQos.atMostOnce)
          .withWillRetain();
    }
    c.connectionMessage = hello;
    _client = c;
    try {
      await c
          .connect(
            username.isEmpty ? null : username,
            username.isEmpty ? null : password,
          )
          .timeout(const Duration(seconds: 12));
      if (!identical(_client, c)) {
        c.disconnect();
        return;
      }
      await _updates?.cancel();
      _updates = c.updates?.listen(_onMessages);
      if (c.connectionStatus?.state != MqttConnectionState.connected) {
        throw StateError('Server hat abgelehnt: ${c.connectionStatus?.state}');
      }
    } catch (e) {
      log('ERROR', 'Verbindung fehlgeschlagen', e);
      c
        ..onDisconnected = null
        ..onAutoReconnect = null;
      try {
        c.disconnect();
      } catch (_) {}
      if (!identical(_client, c)) return;
      _client = null;
      _retryAfter = DateTime.now().add(_retryDelay);
      _connected = false;
      _connecting = false;
      _sendState();
    }
  }

  void _onConnected() {
    log('INFO', 'Verbindung steht');
    _connected = true;
    _connecting = false;
    _sendState();
    _client?.subscribe(Cb2Topics.allPresence, MqttQos.atMostOnce);
    _subscribeVoice();
    _sendPresence();
    _refresh?.cancel();
    var ticks = 0;
    _refresh = Timer.periodic(const Duration(seconds: 6), (_) {
      _refreshStations();
      if (++ticks % 5 == 0) _sendPresence();
    });
  }

  void _connectionGone({required bool connecting}) {
    _connected = false;
    _connecting = connecting;
    _refresh?.cancel();
    _stopTransmission();
    _dropIncoming();
    _clearStations();
    _sendState();
  }

  void _onAutoReconnect() {
    log('WARN', 'Verbindung verloren, verbinde neu');
    _connectionGone(connecting: true);
  }

  void _onDisconnected() {
    log('WARN', 'Verbindung getrennt');
    _connectionGone(connecting: false);
  }

  Future<void> _disconnect() async {
    final c = _client;
    _client = null;
    if (c != null && _connected) {
      _clientPublishEnd(c);
      // Abmeldung noch auf den Weg bringen
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    await _updates?.cancel();
    _updates = null;
    c
      ?..onConnected = null
      ..onDisconnected = null
      ..onAutoReconnect = null
      ..onAutoReconnected = null
      ..autoReconnect = false;
    try {
      c?.disconnect();
    } catch (_) {}
    if (_client != null) return; // inzwischen neu verbunden
    _announce?.cancel();
    _connectionGone(connecting: false);
  }

  void _clientPublishEnd(MqttServerClient c) {
    final channel = _txChannel;
    if (channel != null) _publishTo(c, _voiceTopic(channel), _endPacket());
    _publishTo(c, Cb2Topics.presence(stationId), Uint8List(0), retain: true);
  }

  Future<void> close() async {
    _closing = true;
    await _disconnect();
    _encoder?.close();
    _encoder = null;
  }

  // --------------------------------------------------------------- Kanal

  void _join(int next) {
    final changed = next != _channel;
    if (changed) _finishTransmission();
    if (changed && !_scanning) _unsubscribeVoice();
    _channel = next;
    if (changed && !_scanning) {
      _dropIncoming();
      _subscribeVoice();
    }
    if (changed) _sendPresence();
    _refreshStations();
  }

  String? get _voiceFilter => _scanning
      ? Cb2Topics.allVoice
      : _channel == null
      ? null
      : Cb2Topics.voice(_channel!);

  void _subscribeVoice() {
    final filter = _voiceFilter;
    if (!_connected || _blocked || filter == null) return;
    try {
      _client?.subscribe(filter, MqttQos.atMostOnce);
    } catch (e) {
      log('ERROR', 'Kanal abonnieren fehlgeschlagen', e);
    }
  }

  void _unsubscribeVoice() {
    final filter = _voiceFilter;
    if (!_connected || filter == null) return;
    try {
      _client?.unsubscribe(filter);
    } catch (_) {}
  }

  // ----------------------------------------------------------- Empfang

  void _onMessages(List<MqttReceivedMessage<MqttMessage>> messages) {
    for (final m in messages) {
      final payload = m.payload;
      if (payload is! MqttPublishMessage) continue;
      onMessage(m.topic, Uint8List.fromList(payload.payload.message));
    }
  }

  void onMessage(String topic, Uint8List bytes) {
    final voice = Cb2Topics.parseVoice(topic);
    if (voice != null) {
      _onVoice(voice.$1, voice.$2, bytes);
      return;
    }
    final station = Cb2Topics.parsePresence(topic);
    if (station != null) _onPresence(station, bytes);
  }

  void _emitCtl(int channel, String station, Map<String, Object?> extra) {
    final name = _stations[station]?.name ?? '';
    emit({
      'kind': 'ctl',
      'data': <String, dynamic>{
        'sid': cb2StationNumber(station),
        'ch': channel,
        if (name.isNotEmpty) 'callsign': name,
        'loc': false,
        ...extra,
      },
    });
  }

  void _onPresence(String id, Uint8List bytes) {
    if (id == stationId) return;
    final old = _stations[id];
    final next = bytes.isEmpty ? null : Cb2Presence.parse(bytes);
    if (old != null &&
        (next == null || next.channel != old.channel || !next.transmitting)) {
      // Nur kurz "sendet": nie angezeigt, also auch nichts zu beenden
      old.pending?.cancel();
      old.pending = null;
    }
    if (old != null &&
        old.transmitting &&
        (next == null || next.channel != old.channel)) {
      _emitCtl(old.channel, id, {'ptt': false});
      old.transmitting = false;
    }
    if (next == null) {
      _stations.remove(id);
      return;
    }
    final station = _stations[id] = (old ?? _Station())
      ..channel = next.channel
      ..name = next.name
      ..seen = DateTime.now();
    final wasTransmitting = station.transmitting;
    final voice = _incoming[id]?.confirmed ?? false;
    // Ende gilt sofort, Beginn erst bestaetigt (Sprache oder 0,8 s Dauer)
    final talking = voice || (next.transmitting && wasTransmitting);
    if (next.transmitting && !talking) {
      station.pending ??= Timer(presenceConfirm, () {
        station.pending = null;
        if (_stations[id] != station || station.transmitting) return;
        station.transmitting = true;
        _emitCtl(station.channel, id, {'hb': true, 'tx': true, 'ptt': true});
      });
    }
    station.transmitting = talking;
    _emitCtl(next.channel, id, {
      'hb': true,
      'tx': talking,
      'map': next.position, // nur fuer die Karte Map User
      if (talking != wasTransmitting) 'ptt': talking,
    });
  }

  void _clearStations() {
    for (final s in _stations.values) {
      s.pending?.cancel();
    }
    _stations.clear();
  }

  /// Die Stationsliste im Programm erwartet alle paar Sekunden ein
  /// Lebenszeichen, hier kommt es nur alle 30 s
  void _refreshStations() {
    final now = DateTime.now();
    _stations.removeWhere((id, s) {
      if (now.difference(s.seen) < _stationTimeout) return false;
      s.pending?.cancel();
      if (s.transmitting) _emitCtl(s.channel, id, {'ptt': false});
      return true;
    });
    for (final MapEntry(key: id, value: s) in _stations.entries) {
      if (s.channel == _channel || s.transmitting) {
        _emitCtl(s.channel, id, {'hb': true, 'tx': s.transmitting});
      }
    }
    final channel = _channel;
    if (!_connected || channel == null || _blocked) return;
    emit({
      'kind': 'ctl',
      'data': <String, dynamic>{
        'sid': senderId,
        'ch': channel,
        if (_callSign.isNotEmpty) 'callsign': _callSign,
        'loc': false,
        'hb': true,
        'tx': _txChannel != null,
      },
    });
  }

  void _onVoice(int channel, String id, Uint8List bytes) {
    if (id == stationId || _blocked) return;
    if (!_scanning && channel != _channel) return;
    final packet = Cb2Packet.parse(bytes);
    if (packet == null) return;
    var rx = _incoming[id];
    if (rx != null && rx.channel != channel) {
      _endIncoming(id);
      rx = null;
    }
    if (packet.end) {
      if (rx != null) _endIncoming(id);
      return;
    }
    if (rx == null) {
      try {
        rx = _incoming[id] = _Incoming(OpusDecoder(_rate))..channel = channel;
      } catch (e) {
        log('ERROR', 'Opus nicht verfügbar', e);
        return;
      }
    }
    if (rx.lastSeq == packet.seq) return; // doppelt zugestellt
    rx.lastSeq = packet.seq;

    final Int16List pcm;
    try {
      pcm = rx.decoder.decode(packet.opus);
    } catch (e) {
      log('WARN', 'Sprachpaket nicht lesbar', e);
      return;
    }
    final voice = Uint8List(pcm.length);
    for (var i = 0; i < pcm.length; i++) {
      voice[i] = MuLaw.encode(pcm[i]);
    }
    final out = AudioPacket(
      sender: cb2StationNumber(id),
      channel: channel,
      modulation: packet.modulation <= 3 ? packet.modulation : 0,
      antennaDb: 0,
      seq: packet.seq,
      payload: voice,
    ).toBytes();

    rx.silence?.cancel();
    rx.silence = Timer(_silence, () => _endIncoming(id));
    if (!rx.confirmed) {
      rx.packets++;
      if (_isLoud(pcm)) rx.loud++;
      final waiting = rx.held!..add(out);
      if (waiting.length > _maxUnconfirmed) {
        waiting.removeRange(0, waiting.length - prebufferPackets);
      }
      if (rx.packets < confirmPackets || rx.loud < confirmLoudPackets) return;
      // Bestaetigt: jetzt erst Anzeige (Sprecher, Spektrum) und Ton
      rx.confirmed = true;
      final station = _stations[id];
      station?.pending?.cancel();
      station?.pending = null;
      station?.transmitting = true;
      _emitCtl(channel, id, {'ptt': true});
      _release(rx);
      return;
    }
    final held = rx.held;
    if (held == null) {
      _emitVoice(out);
      return;
    }
    held.add(out);
    final current = rx;
    rx.release ??= Timer(_maxHold, () => _release(current));
    if (held.length >= prebufferPackets) _release(rx);
  }

  void _emitVoice(Uint8List packet) => emit({
    'kind': 'audio',
    'packet': TransferableTypedData.fromList([packet]),
  });

  void _release(_Incoming rx) {
    rx.release?.cancel();
    final held = rx.held;
    rx.held = null;
    held?.forEach(_emitVoice);
  }

  static bool _isLoud(Int16List pcm) {
    if (pcm.isEmpty) return false;
    var sum = 0.0;
    for (final s in pcm) {
      sum += s * s;
    }
    return sum / pcm.length > loudRms * loudRms;
  }

  /// Durchgang zu Ende (Ende-Paket oder nichts mehr gekommen)
  void _endIncoming(String id) {
    final rx = _incoming.remove(id);
    if (rx == null) return;
    if (!rx.confirmed) {
      // Stoer- oder Restimpuls: weder Ton noch Anzeige, still verwerfen
      rx.close();
      return;
    }
    _release(rx);
    rx.close();
    _stations[id]?.transmitting = false;
    _emitCtl(rx.channel, id, {'ptt': false});
  }

  void _dropIncoming() {
    for (final rx in _incoming.values) {
      rx.close();
    }
    _incoming.clear();
  }

  // ------------------------------------------------------------- Senden

  OpusEncoder? _encoder;
  int _seq = math.Random().nextInt(0x10000);
  int _txModulation = 0;

  /// Kanal der laufenden Sendung; null = es wird nicht gesendet
  int? _txChannel;
  Timer? _txEnd;

  String _voiceTopic(int channel) => Cb2Topics.voice(channel, stationId);

  Uint8List _endPacket() => Cb2Packet(
    end: true,
    modulation: _txModulation,
    seq: _seq++ & 0xFFFF,
    opus: Uint8List(0),
  ).toBytes();

  void _ptt(bool on) {
    final channel = _channel;
    if (!on) {
      // Roger-Piep und Echo kommen nach dem Loslassen noch hinterher
      if (_txChannel != null) _scheduleEnd();
      return;
    }
    if (!_connected || _blocked || channel == null) return;
    _txEnd?.cancel();
    _txEnd = null;
    if (_txChannel == channel) return;
    _finishTransmission();
    _txChannel = channel;
    _encoder?.close();
    _encoder = null;
    _sendPresence();
  }

  void _scheduleEnd() {
    _txEnd?.cancel();
    _txEnd = Timer(const Duration(milliseconds: 250), _finishTransmission);
  }

  void _stopTransmission() {
    _txEnd?.cancel();
    _txEnd = null;
    _txChannel = null;
  }

  void _finishTransmission() {
    final channel = _txChannel;
    _stopTransmission();
    if (channel == null) return;
    _publish(_voiceTopic(channel), _endPacket());
    _sendPresence();
  }

  void _sendVoice(Uint8List bytes) {
    final packet = AudioPacket.parse(bytes);
    final channel = _txChannel;
    if (packet == null || channel == null || packet.channel != channel) return;
    // Nur eigene Sprache: keine Bruecken und keine Digitalsignale
    if ((packet.sender & 0x7FFFFFFF) != senderId ||
        packet.modulation > 3 ||
        packet.payload.length != _frame) {
      return;
    }
    final pcm = Int16List(_frame);
    for (var i = 0; i < _frame; i++) {
      pcm[i] = MuLaw.decode(packet.payload[i]);
    }
    final Uint8List opus;
    try {
      opus = (_encoder ??= OpusEncoder(_rate, bitrate: _bitrate)).encode(pcm);
    } catch (e) {
      log('ERROR', 'Sprache nicht kodierbar', e);
      return;
    }
    _txModulation = packet.modulation;
    _publish(
      _voiceTopic(channel),
      Cb2Packet(
        end: false,
        modulation: packet.modulation,
        seq: _seq++ & 0xFFFF,
        opus: opus,
      ).toBytes(),
    );
    if (_txEnd != null) _scheduleEnd();
  }

  void _sendPresence() {
    final channel = _channel;
    if (channel == null || _blocked) return;
    _publish(
      Cb2Topics.presence(stationId),
      Cb2Presence(
        channel: channel,
        name: _callSign,
        transmitting: _txChannel != null,
      ).toBytes(),
      retain: true,
    );
  }

  void _clearPresence() =>
      _publish(Cb2Topics.presence(stationId), Uint8List(0), retain: true);

  void _publish(String topic, Uint8List data, {bool retain = false}) {
    final c = _client;
    if (c == null || !_connected) return;
    _publishTo(c, topic, data, retain: retain);
  }

  void _publishTo(
    MqttServerClient c,
    String topic,
    Uint8List data, {
    bool retain = false,
  }) {
    if (listenOnly) return;
    try {
      c.publishMessage(
        topic,
        MqttQos.atMostOnce,
        Uint8Buffer()..addAll(data),
        retain: retain,
      );
    } catch (e) {
      log('WARN', 'Senden fehlgeschlagen', e);
    }
  }
}
