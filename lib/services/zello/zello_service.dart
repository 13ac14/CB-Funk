import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../audio/audio_packet.dart';
import '../../audio/mulaw.dart';
import '../../platform/win_secret.dart';
import '../app_logger.dart';
import '../../config/zello_credentials.dart';
import 'opus_codec.dart';
import 'zello_jwt.dart';
import 'zello_protocol.dart';

enum ZelloState { off, connecting, connected, failed }

/// Was der Zello-Dienst vom Funkbetrieb braucht (bewusst schmal gehalten).
abstract class ZelloRadioLink implements Listenable {
  bool get power;
  int get channel;
  int get modulationIndex;
  int get antennaDb;

  /// CB-Netz (MQTT) verbunden
  bool get networkOnline;

  /// Audiopakete des aktuellen CB-Kanals (siehe AudioPacket)
  Stream<Uint8List> get networkAudio;

  /// Audiopaket in den aktuellen CB-Kanal senden
  void publishAudio(Uint8List packet);
}

/// Zello-Bruecke: verbindet den eingestellten Zello-Kanal mit dem aktuellen
/// CB-Kanal.
///
/// Zello -> CB: Opus wird mit 8 kHz dekodiert und als normale Sprachpakete
/// (eigene Absender-ID) in den CB-Kanal gesendet. Alle Stationen hoeren es,
/// auch die eigene App ueber den normalen Empfangsweg.
/// CB -> Zello: Sprache auf dem CB-Kanal (andere Stationen, Gateway, eigene
/// Sendung) wird auf 16 kHz gebracht und als 60-ms-Opus-Pakete gesendet.
/// Halbduplex: Waehrend Zello spricht, geht nichts an Zello.
class ZelloService extends ChangeNotifier {
  ZelloService(
    this.link, {
    this.version = '',
    this.cbSilence = const Duration(milliseconds: 450),
    this.injectTick = const Duration(milliseconds: 20),
    String Function()? tokenProvider,
  }) : _tokenProvider = tokenProvider {
    link.addListener(_onRadioChanged);
    _lastPower = link.power;
  }

  static const int _txRate = 16000;
  static const int _txFrameMs = 60;
  static const int _txFrameSamples = _txRate * _txFrameMs ~/ 1000;
  static const int _netFrame = 160; // 20 ms bei 8 kHz
  static const int _injectPrebuffer = _netFrame * 4;
  static const int _injectMaxBuffer = 8000 * 3;

  final ZelloRadioLink link;
  final String version;
  final Duration cbSilence;
  final Duration injectTick;

  /// Liefert den Auth-Token fuer zello.io (Tests koennen ihn ersetzen).
  /// Standard: im Hintergrund mit dem eingebauten Zello-Key signiert.
  final String Function()? _tokenProvider;

  /// JWT (RS256) mit dem beim Bauen eingebundenen Issuer und Private Key.
  /// '' wenn dieses Programm ohne Zello-Zugang gebaut wurde.
  static String appToken() {
    if (!ZelloCredentials.available) return '';
    return ZelloTokenSigner.fromPem(
      issuer: ZelloCredentials.issuer,
      pem: ZelloCredentials.privateKey,
    ).token();
  }

  /// Zello Work (zellowork.io) braucht keinen Auth-Token
  bool get _isZelloWork =>
      Uri.tryParse(server.trim())?.host.endsWith('zellowork.io') ?? false;

  Future<String> _logonToken() async {
    if (_isZelloWork) return '';
    final provider = _tokenProvider;
    // Signieren ausserhalb des UI-Isolates (dort laeuft der Audio-Takt)
    final token = provider != null ? provider() : await Isolate.run(appToken);
    // Frueher manuell eingetragener Token als Rueckfall
    return token.isNotEmpty ? token : authToken;
  }

  /// Absender-ID der von Zello eingespeisten Sprache im CB-Netz
  final int bridgeSenderId = math.Random.secure().nextInt(0x7fffffff);

  // ---- Einstellungen ----
  bool enabled = false;
  String server = ZelloProtocol.defaultServer;
  String username = '';
  String password = '';
  String channelName = '';
  String authToken = '';
  bool _loaded = false;

  // ---- Status ----
  ZelloState state = ZelloState.off;
  String status = 'Aus';
  String? activity;
  bool channelOnline = false;
  int usersOnline = 0;

  /// Name des aktuellen Zello-Sprechers, solange seine Durchsage laeuft
  /// (bis sie fertig in den CB-Kanal eingespeist ist), sonst null.
  String? get activeSpeaker => _speaker;
  String? _speaker;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _socketSub;
  StreamSubscription<Uint8List>? _audioSub;
  int _generation = 0;
  int _seq = 0;
  int? _logonSeq;
  String _refreshToken = '';
  bool _fatal = false;
  Duration _retryDelay = const Duration(seconds: 5);
  Timer? _retryTimer;
  Timer? _reconnectSoon;
  bool _lastPower = true;
  bool _disposed = false;

  // Zello -> CB
  final Map<int, ({String from, OpusDecoder decoder})> _rxStreams = {};
  final ListQueue<int> _inject = ListQueue<int>();
  Timer? _injectTimer;
  bool _injecting = false;
  int _injectSeq = 0;

  // CB -> Zello
  OpusEncoder? _encoder;
  int? _cbTalker;
  Timer? _cbSilenceTimer;
  final List<int> _txPcm = <int>[];
  int _lastNetSample = 0;
  int? _startSeq;
  int? _txStreamId;
  final List<Uint8List> _txPending = <Uint8List>[];
  bool _stopPending = false;

  bool get _configured =>
      channelName.trim().isNotEmpty && _validServer(server.trim());

  bool get _shouldRun => enabled && link.power && _configured;

  static bool _validServer(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.scheme == 'wss' || uri.scheme == 'ws') &&
        uri.host.isNotEmpty;
  }

  // ---------------------------------------------------------------------------
  // Einstellungen
  // ---------------------------------------------------------------------------

  /// Gespeicherte Zello-Einstellungen laden und ggf. verbinden.
  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      enabled = p.getBool('zelloEnabled') ?? false;
      server = p.getString('zelloServer') ?? ZelloProtocol.defaultServer;
      username = p.getString('zelloUser') ?? '';
      password = WinSecret.unprotect(p.getString('zelloPassword') ?? '');
      channelName = p.getString('zelloChannel') ?? '';
      authToken = WinSecret.unprotect(p.getString('zelloToken') ?? '');
    } catch (error) {
      AppLogger.warn('ZELLO', 'Einstellungen nicht lesbar', error);
    }
    _loaded = true;
    _apply();
    _notify();
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool('zelloEnabled', enabled);
      await p.setString('zelloServer', server);
      await p.setString('zelloUser', username);
      await p.setString('zelloChannel', channelName);
      // Geheimnisse nur verschluesselt (DPAPI); sonst gar nicht speichern
      final pass = WinSecret.protect(password);
      if (pass != null) {
        await p.setString('zelloPassword', pass);
      } else {
        await p.remove('zelloPassword');
      }
      final token = WinSecret.protect(authToken);
      if (token != null) {
        await p.setString('zelloToken', token);
      } else {
        await p.remove('zelloToken');
      }
    } catch (error) {
      AppLogger.warn('ZELLO', 'Einstellungen nicht speicherbar', error);
    }
  }

  void setEnabled(bool value) {
    if (enabled == value) return;
    enabled = value;
    _fatal = false;
    AppLogger.info('ZELLO', 'Zello ${value ? 'aktiviert' : 'deaktiviert'}');
    unawaited(_save());
    _apply();
    _notify();
  }

  /// Zugangsdaten aendern. Bei aktiver Verbindung wird nach kurzer Ruhe neu
  /// angemeldet (Felder melden jeden Tastendruck).
  void updateSettings({
    String? server,
    String? username,
    String? password,
    String? channelName,
    String? authToken,
  }) {
    if (server != null) this.server = server.trim();
    if (username != null) this.username = username.trim();
    if (password != null) this.password = password;
    if (channelName != null) this.channelName = channelName.trim();
    if (authToken != null) this.authToken = authToken.trim();
    _refreshToken = '';
    _fatal = false;
    unawaited(_save());
    if (enabled) {
      _reconnectSoon?.cancel();
      _reconnectSoon = Timer(const Duration(seconds: 2), reconnect);
    }
    _notify();
  }

  /// Sofort neu verbinden (z. B. nach geaenderten Zugangsdaten)
  void reconnect() {
    _reconnectSoon?.cancel();
    _fatal = false;
    _disconnect(keepStatus: true);
    state = ZelloState.off;
    _retryDelay = const Duration(seconds: 5);
    _apply();
  }

  void _onRadioChanged() {
    if (link.power == _lastPower) return;
    _lastPower = link.power;
    _apply();
  }

  void _apply() {
    if (_disposed || !_loaded) return;
    if (!enabled) {
      _disconnect();
      state = ZelloState.off;
      status = 'Aus';
      _notify();
      return;
    }
    if (!link.power) {
      _disconnect();
      state = ZelloState.off;
      status = 'Pausiert – Funkgerät ist ausgeschaltet';
      _notify();
      return;
    }
    if (!_configured) {
      _disconnect();
      state = ZelloState.failed;
      status = _validServer(server.trim())
          ? 'Bitte Zello-Kanalnamen eintragen'
          : 'Serveradresse muss mit wss:// beginnen';
      _notify();
      return;
    }
    if (_fatal) return;
    if (_socket == null && state != ZelloState.connecting) {
      unawaited(_connect());
    }
  }

  // ---------------------------------------------------------------------------
  // Verbindung
  // ---------------------------------------------------------------------------

  Future<void> _connect() async {
    final generation = ++_generation;
    _retryTimer?.cancel();
    state = ZelloState.connecting;
    status = 'Verbinde mit ${server.trim()} …';
    channelOnline = false;
    _notify();
    String token;
    try {
      token = await _logonToken();
    } catch (error, stack) {
      AppLogger.error('ZELLO', 'Auth-Token nicht erzeugbar', error, stack);
      token = '';
    }
    if (generation != _generation || !_shouldRun) return;
    if (!_isZelloWork && token.isEmpty) {
      _fatal = true;
      state = ZelloState.failed;
      status =
          'Fehler: Zello-Zugang fehlt in dieser Programmversion '
          '(Issuer/Key beim Bauen nicht eingebunden)';
      AppLogger.warn('ZELLO', 'Kein Auth-Token verfügbar');
      _notify();
      return;
    }
    if (username.isNotEmpty && password.isEmpty) {
      _fatal = true;
      state = ZelloState.failed;
      status = 'Fehler: Bitte das Zello-Passwort eintragen';
      _notify();
      return;
    }
    try {
      final socket = await WebSocket.connect(
        server.trim(),
      ).timeout(const Duration(seconds: 15));
      if (generation != _generation || !_shouldRun) {
        unawaited(socket.close());
        return;
      }
      _socket = socket;
      _socketSub = socket.listen(
        (message) => _onMessage(generation, message),
        onDone: () => _connectionLost(
          generation,
          'Verbindung beendet${socket.closeReason?.isNotEmpty == true ? ' (${socket.closeReason})' : ''}',
        ),
        onError: (Object error) => _connectionLost(generation, '$error'),
        cancelOnError: true,
      );
      _audioSub ??= link.networkAudio.listen(_onNetworkAudio);
      _seq = 0;
      _logonSeq = ++_seq;
      final logon = ZelloProtocol.logon(
        seq: _logonSeq!,
        channel: channelName.trim(),
        username: username,
        password: password,
        authToken: token,
        refreshToken: _refreshToken,
        version: version,
      );
      _sendJson(logon);
      AppLogger.info(
        'ZELLO',
        'Anmeldung gesendet: ${jsonEncode(ZelloProtocol.masked(logon))} '
            '(PC-Zeit UTC ${DateTime.now().toUtc().toIso8601String()})',
      );
      status = 'Anmeldung als ${username.isEmpty ? 'Gast' : username} …';
      AppLogger.info(
        'ZELLO',
        'Verbunden mit ${server.trim()}, Anmeldung läuft',
      );
      _notify();
    } catch (error) {
      if (generation != _generation || !_shouldRun) return;
      AppLogger.warn('ZELLO', 'Verbindung fehlgeschlagen', error);
      _failAndRetry('Keine Verbindung zu ${server.trim()}');
    }
  }

  void _onMessage(int generation, dynamic message) {
    if (generation != _generation) return;
    if (message is String) {
      Map<String, dynamic> json;
      try {
        json = jsonDecode(message) as Map<String, dynamic>;
      } catch (_) {
        return;
      }
      _onJson(json);
    } else if (message is List<int>) {
      _onBinary(message is Uint8List ? message : Uint8List.fromList(message));
    }
  }

  void _onJson(Map<String, dynamic> json) {
    final seq = (json['seq'] as num?)?.toInt();
    final error = json['error'] as String?;
    if (seq != null && seq == _logonSeq) {
      _logonSeq = null;
      if (json['success'] == true) {
        final refresh = json['refresh_token'];
        if (refresh is String && refresh.isNotEmpty) _refreshToken = refresh;
        _retryDelay = const Duration(seconds: 5);
        state = ZelloState.connected;
        status = 'Angemeldet · warte auf Kanal „${channelName.trim()}“ …';
        AppLogger.info('ZELLO', 'Anmeldung erfolgreich');
      } else {
        final code = error ?? 'unbekannter Fehler';
        AppLogger.warn(
          'ZELLO',
          'Anmeldung abgelehnt, Antwort des Servers: ${jsonEncode(json)}',
        );
        if (code == 'not authorized' && _refreshToken.isNotEmpty) {
          // Abgelaufener refresh_token: einmal mit den Zugangsdaten
          _refreshToken = '';
          _disconnect(keepStatus: true);
          state = ZelloState.off;
          _apply();
          return;
        }
        final permanent =
            code == 'not authorized' || code == 'not enough params';
        if (permanent) {
          _fatal = true;
          _disconnect(keepStatus: true);
          state = ZelloState.failed;
          status =
              'Fehler: ${ZelloProtocol.describeError(code)} (Zello: $code)';
          if (code == 'not authorized' &&
              username.isNotEmpty &&
              !_isZelloWork) {
            unawaited(_diagnoseRejectedLogon());
          }
        } else {
          _failAndRetry('Fehler: ${ZelloProtocol.describeError(code)}');
          return;
        }
      }
      _notify();
      return;
    }
    if (seq != null && seq == _startSeq) {
      _startSeq = null;
      final id = (json['stream_id'] as num?)?.toInt();
      if (json['success'] == true && id != null) {
        _txStreamId = id;
        for (final packet in _txPending) {
          _sendBinary(ZelloProtocol.audioPacket(id, packet));
        }
        _txPending.clear();
        if (_stopPending) _sendStop();
      } else {
        activity = ZelloProtocol.describeError(
          error ?? 'failed to start stream',
        );
        _txPending.clear();
        _stopPending = false;
        _notify();
      }
      return;
    }
    switch (json['command']) {
      case 'on_channel_status':
        channelOnline = json['status'] == 'online';
        usersOnline = (json['users_online'] as num?)?.toInt() ?? 0;
        final channelError = json['error'];
        status = channelOnline
            ? 'Verbunden · Kanal „${json['channel'] ?? channelName}“ · '
                  '$usersOnline online'
            : 'Kanal „${json['channel'] ?? channelName}“ nicht erreichbar'
                  '${channelError is String ? ' (${ZelloProtocol.describeError(channelError)})' : ''}';
        _notify();
      case 'on_stream_start':
        final id = (json['stream_id'] as num?)?.toInt();
        if (id == null || json['type'] != 'audio' || json['codec'] != 'opus') {
          return;
        }
        try {
          _rxStreams[id]?.decoder.close();
          _rxStreams[id] = (
            from: '${json['from'] ?? 'Zello'}',
            decoder: OpusDecoder(8000),
          );
          activity = 'Empfange von ${json['from'] ?? 'Zello'}';
          _speaker = '${json['from'] ?? 'Zello'}';
          _notify();
        } catch (error) {
          AppLogger.error('ZELLO', 'Opus-Decoder nicht verfügbar', error);
          activity = 'Opus nicht verfügbar – Empfang nicht möglich';
          _notify();
        }
      case 'on_stream_stop':
        final id = (json['stream_id'] as num?)?.toInt();
        final stream = _rxStreams.remove(id);
        stream?.decoder.close();
        if (_rxStreams.isEmpty && _injectTimer == null) _clearSpeaker();
        if (_rxStreams.isEmpty && _cbTalker == null) {
          activity = null;
          _notify();
        }
      case 'on_error':
        final code = json['error'];
        if (code is String) {
          AppLogger.warn('ZELLO', 'Serverfehler: $code');
          activity = ZelloProtocol.describeError(code);
          _notify();
        }
    }
  }

  /// Zello sagt bei Ablehnung nur "not authorized" (Benutzername, Passwort
  /// ODER Token falsch). Eine kurze Nur-Token-Anmeldung zeigt, was davon
  /// zutrifft; danach wird sofort getrennt.
  Future<void> _diagnoseRejectedLogon() async {
    final generation = _generation;
    final base = status;
    status = '$base · prüfe Ursache …';
    _notify();
    String? result;
    try {
      result = await checkTokenOnly(
        server.trim(),
        channelName.trim(),
        await _logonToken(),
      );
    } catch (_) {
      result = null;
    }
    if (generation != _generation || state != ZelloState.failed) return;
    AppLogger.info(
      'ZELLO',
      'Prüfung App-Zugang (nur Token): ${result ?? 'keine Antwort'}',
    );
    final spaces = password != password.trim()
        ? ' Achtung: Das eingetragene Passwort beginnt oder endet mit einem '
              'Leerzeichen.'
        : '';
    status = switch (result) {
      'ok' =>
        'Fehler: Zello lehnt Benutzername oder Passwort ab (Zello: not '
            'authorized). Der App-Zugang ist in Ordnung. Benutzername und '
            'Passwort genau wie in der Zello-App eingeben; wer sich in Zello '
            'nur per Telefonnummer anmeldet, muss dort erst ein Passwort '
            'festlegen.$spaces',
      'not authorized' =>
        'Fehler: Zello lehnt den App-Zugang (Token) ab (Zello: not '
            'authorized). Benutzername und Passwort wurden dadurch nicht '
            'geprüft. Ursache: Key und Issuer passen nicht zusammen bzw. der '
            'Key wurde im Zello-Portal gelöscht – oder die Uhrzeit dieses PCs '
            'geht falsch.',
      null => '$base · Ursache konnte nicht geprüft werden',
      _ => '$base · Prüfung des App-Zugangs: $result',
    };
    _notify();
  }

  /// Nur-Token-Anmeldung: 'ok', der Zello-Fehlercode oder null (keine
  /// Antwort). Die Verbindung wird danach sofort beendet.
  static Future<String?> checkTokenOnly(
    String server,
    String channel,
    String token,
  ) async {
    final socket = await WebSocket.connect(
      server,
    ).timeout(const Duration(seconds: 10));
    try {
      socket.add(
        jsonEncode(
          ZelloProtocol.tokenCheck(channel: channel, authToken: token),
        ),
      );
      await for (final message in socket.timeout(const Duration(seconds: 10))) {
        if (message is! String) continue;
        final Object? json;
        try {
          json = jsonDecode(message);
        } catch (_) {
          continue;
        }
        if (json is! Map || json['seq'] != 1) continue;
        if (json['success'] == true) return 'ok';
        final error = json['error'];
        return error is String ? error : null;
      }
      return null;
    } on TimeoutException {
      return null;
    } finally {
      await socket.close();
    }
  }

  void _connectionLost(int generation, String reason) {
    if (generation != _generation) return;
    AppLogger.warn('ZELLO', 'Verbindung verloren: $reason');
    _disconnect(keepStatus: true);
    if (_shouldRun && !_fatal) _failAndRetry('Verbindung verloren – $reason');
  }

  void _failAndRetry(String message) {
    _disconnect(keepStatus: true);
    state = ZelloState.failed;
    final delay = _retryDelay;
    status = '$message · neuer Versuch in ${delay.inSeconds} s';
    _retryDelay = Duration(seconds: math.min(delay.inSeconds * 2, 60));
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (_shouldRun && !_fatal) unawaited(_connect());
    });
    _notify();
  }

  void _disconnect({bool keepStatus = false}) {
    _generation++;
    _retryTimer?.cancel();
    _retryTimer = null;
    final socket = _socket;
    _socket = null;
    unawaited(_socketSub?.cancel());
    _socketSub = null;
    if (socket != null) unawaited(socket.close());
    unawaited(_audioSub?.cancel());
    _audioSub = null;
    _logonSeq = null;
    channelOnline = false;
    usersOnline = 0;
    for (final stream in _rxStreams.values) {
      stream.decoder.close();
    }
    _rxStreams.clear();
    _stopInjection();
    _resetTx();
    activity = null;
    if (!keepStatus) {
      state = ZelloState.off;
    }
  }

  void _sendJson(Map<String, Object?> json) {
    try {
      _socket?.add(jsonEncode(json));
    } catch (error) {
      AppLogger.warn('ZELLO', 'Senden fehlgeschlagen', error);
    }
  }

  void _sendBinary(Uint8List data) {
    try {
      _socket?.add(data);
    } catch (error) {
      AppLogger.warn('ZELLO', 'Audio senden fehlgeschlagen', error);
    }
  }

  // ---------------------------------------------------------------------------
  // Zello -> CB-Kanal
  // ---------------------------------------------------------------------------

  void _onBinary(Uint8List bytes) {
    final packet = ZelloProtocol.parseAudioPacket(bytes);
    if (packet == null) return;
    final stream = _rxStreams[packet.streamId];
    if (stream == null) return;
    Int16List pcm;
    try {
      pcm = stream.decoder.decode(packet.data);
    } catch (error) {
      AppLogger.warn('ZELLO', 'Opus-Paket nicht dekodierbar', error);
      return;
    }
    _inject.addAll(pcm);
    while (_inject.length > _injectMaxBuffer) {
      _inject.removeFirst();
    }
    _injectTimer ??= Timer.periodic(injectTick, (_) => _injectTick());
  }

  void _injectTick() {
    if (!_injecting) {
      final ended = _rxStreams.isEmpty;
      if (_inject.length >= _injectPrebuffer || (ended && _inject.isNotEmpty)) {
        _injecting = true;
        _injectSeq = 0;
      } else {
        if (ended && _inject.isEmpty) _stopInjection();
        return;
      }
    }
    if (_inject.length < _netFrame && _rxStreams.isNotEmpty) {
      return; // kurz auf weitere Pakete warten
    }
    final frame = Uint8List(_netFrame);
    for (var i = 0; i < _netFrame; i++) {
      final sample = _inject.isEmpty ? 0 : _inject.removeFirst();
      frame[i] = MuLaw.encode(sample);
    }
    if (link.power && link.networkOnline) {
      link.publishAudio(
        AudioPacket(
          sender: bridgeSenderId,
          channel: link.channel,
          modulation: link.modulationIndex,
          antennaDb: link.antennaDb,
          seq: _injectSeq++ & 0xffff,
          payload: frame,
        ).toBytes(),
      );
    }
    if (_inject.isEmpty && _rxStreams.isEmpty) _stopInjection();
  }

  void _stopInjection() {
    _injectTimer?.cancel();
    _injectTimer = null;
    _injecting = false;
    _inject.clear();
    if (_rxStreams.isEmpty) _clearSpeaker();
  }

  void _clearSpeaker() {
    if (_speaker == null) return;
    _speaker = null;
    _notify();
  }

  // ---------------------------------------------------------------------------
  // CB-Kanal -> Zello
  // ---------------------------------------------------------------------------

  void _onNetworkAudio(Uint8List data) {
    if (state != ZelloState.connected || !channelOnline || !link.power) return;
    final packet = AudioPacket.parse(data);
    if (packet == null ||
        AudioPacket.isDigitalModulation(packet.modulation) ||
        packet.channel != link.channel ||
        packet.modulation != link.modulationIndex ||
        (packet.sender & 0x7fffffff) == bridgeSenderId) {
      return;
    }
    // Halbduplex: waehrend Zello spricht, nichts an Zello senden
    if (_rxStreams.isNotEmpty || _injecting) return;
    if (_cbTalker != null && _cbTalker != packet.sender) return;
    if (_cbTalker == null) {
      if (!_startTx(packet.sender)) return;
    }
    for (final byte in packet.payload) {
      final sample = MuLaw.decode(byte);
      // 8 -> 16 kHz: Zwischenwert und Sample
      _txPcm
        ..add((_lastNetSample + sample) ~/ 2)
        ..add(sample);
      _lastNetSample = sample;
    }
    while (_txPcm.length >= _txFrameSamples) {
      _encodeFrame(Int16List.fromList(_txPcm.sublist(0, _txFrameSamples)));
      _txPcm.removeRange(0, _txFrameSamples);
    }
    _cbSilenceTimer?.cancel();
    _cbSilenceTimer = Timer(cbSilence, _endTx);
  }

  bool _startTx(int talker) {
    try {
      _encoder ??= OpusEncoder(_txRate);
    } catch (error) {
      AppLogger.error('ZELLO', 'Opus-Encoder nicht verfügbar', error);
      activity = 'Opus nicht verfügbar – Senden an Zello nicht möglich';
      _notify();
      return false;
    }
    _cbTalker = talker;
    _txPcm.clear();
    _lastNetSample = 0;
    _txPending.clear();
    _txStreamId = null;
    _stopPending = false;
    _startSeq = ++_seq;
    _sendJson(<String, Object?>{
      'command': 'start_stream',
      'seq': _startSeq,
      'channel': channelName.trim(),
      'type': 'audio',
      'codec': 'opus',
      'codec_header': ZelloProtocol.codecHeader(
        sampleRate: _txRate,
        framesPerPacket: 1,
        frameMs: _txFrameMs,
      ),
      'packet_duration': _txFrameMs,
    });
    activity = 'Sende CB-Kanal an Zello';
    _notify();
    return true;
  }

  void _encodeFrame(Int16List pcm) {
    final encoder = _encoder;
    if (encoder == null) return;
    final opus = encoder.encode(pcm);
    final id = _txStreamId;
    if (id != null) {
      _sendBinary(ZelloProtocol.audioPacket(id, opus));
    } else if (_startSeq != null && _txPending.length < 100) {
      _txPending.add(opus);
    }
  }

  void _endTx() {
    _cbSilenceTimer?.cancel();
    _cbSilenceTimer = null;
    if (_cbTalker == null) return;
    if (_txPcm.isNotEmpty) {
      final last = Int16List(_txFrameSamples)
        ..setRange(0, _txPcm.length, _txPcm);
      _encodeFrame(last);
      _txPcm.clear();
    }
    _cbTalker = null;
    if (_txStreamId != null) {
      _sendStop();
    } else if (_startSeq != null) {
      _stopPending = true;
    }
    if (_rxStreams.isEmpty) activity = null;
    _notify();
  }

  void _sendStop() {
    final id = _txStreamId;
    if (id == null) return;
    _sendJson(<String, Object?>{
      'command': 'stop_stream',
      'seq': ++_seq,
      'stream_id': id,
      'channel': channelName.trim(),
    });
    _txStreamId = null;
    _stopPending = false;
  }

  void _resetTx() {
    _cbSilenceTimer?.cancel();
    _cbSilenceTimer = null;
    _cbTalker = null;
    _txPcm.clear();
    _txPending.clear();
    _txStreamId = null;
    _startSeq = null;
    _stopPending = false;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _reconnectSoon?.cancel();
    link.removeListener(_onRadioChanged);
    _disconnect();
    _encoder?.close();
    _encoder = null;
    super.dispose();
  }
}
