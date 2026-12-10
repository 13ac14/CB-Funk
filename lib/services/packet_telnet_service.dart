import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_logger.dart';

/// Betriebsart im Packet-Fenster: Funk/Direkt (bestehend) oder Telnet
enum PacketMode { radio, telnet }

enum TelnetState { off, connecting, connected, failed }

/// Zugang zu einem Packet-Knoten per Telnet (z. B. TheNetNode)
class TelnetSettings {
  const TelnetSettings({
    this.name = defaultName,
    this.host = defaultHost,
    this.port = defaultPort,
    this.callSign = '',
    this.autoLogin = true,
  });

  factory TelnetSettings.fromJson(Map<String, dynamic> j) => TelnetSettings(
    name: (j['name'] as String? ?? defaultName).trim(),
    host: (j['host'] as String? ?? defaultHost).trim(),
    port: (j['port'] as num?)?.toInt() ?? defaultPort,
    callSign: (j['call'] as String? ?? '').trim(),
    autoLogin: j['auto'] as bool? ?? true,
  );

  /// Vorgabe: MO0NET (User only), damit es sofort funktioniert
  static const String defaultName = 'MO0NET';
  static const String defaultHost = 'www.mo1net.de';
  static const int defaultPort = 10023;

  /// Anzeigename des Ziels
  final String name;
  final String host;
  final int port;

  /// Eigenes Login-Rufzeichen; leer = aus den Programmeinstellungen
  final String callSign;

  /// Auf "Login:" automatisch mit dem Rufzeichen antworten
  final bool autoLogin;

  TelnetSettings copyWith({
    String? name,
    String? host,
    int? port,
    String? callSign,
    bool? autoLogin,
  }) => TelnetSettings(
    name: name ?? this.name,
    host: host ?? this.host,
    port: port ?? this.port,
    callSign: callSign ?? this.callSign,
    autoLogin: autoLogin ?? this.autoLogin,
  );

  Map<String, Object> toJson() => {
    'name': name,
    'host': host,
    'port': port,
    'call': callSign,
    'auto': autoLogin,
  };

  /// Fehlerbeschreibung oder null
  String? get problem {
    if (host.trim().isEmpty) return 'Kein Server eingetragen';
    if (host.contains(' ') || host.contains('/')) return 'Server ungültig';
    if (port <= 0 || port > 65535) return 'Port ungültig (1–65535)';
    if (callSign.contains(' ')) return 'Rufzeichen ohne Leerzeichen';
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is TelnetSettings &&
      other.name == name &&
      other.host == host &&
      other.port == port &&
      other.callSign == callSign &&
      other.autoLogin == autoLogin;

  @override
  int get hashCode => Object.hash(name, host, port, callSign, autoLogin);
}

/// Zerlegt den Datenstrom eines Telnet-Knotens in Zeilen:
/// - Telnet-Steuerfolgen (IAC) werden entfernt und hoeflich abgelehnt
/// - Zeilenenden CR LF, LF CR (TheNetNode), CR und LF ergeben je genau
///   einen Umbruch
/// - Text wird als UTF-8 gelesen, sonst als Latin-1 (aeltere Knoten)
class TelnetLineDecoder {
  TelnetLineDecoder({this.reply});

  /// Antwort an den Server (Telnet-Verhandlung)
  final void Function(List<int> bytes)? reply;

  final List<int> _line = <int>[];
  int _lastBreak = 0; // 13 oder 10, wenn das letzte Byte ein Umbruch war
  int _iac = 0; // Zustand der Telnet-Steuerfolge
  int _iacCommand = 0;

  static const int _iacByte = 255;

  /// Verarbeitet Bytes, liefert fertige Zeilen
  List<String> add(List<int> data) {
    final lines = <String>[];
    for (final b in data) {
      // --- Telnet-Steuerfolgen ---
      if (_iac == 1) {
        if (b == _iacByte) {
          _iac = 0;
          _plain(b, lines); // maskiertes 255
          continue;
        }
        if (b >= 251 && b <= 254) {
          _iacCommand = b;
          _iac = 2;
          continue;
        }
        if (b == 250) {
          _iac = 3; // Unterverhandlung bis IAC SE
          continue;
        }
        _iac = 0;
        continue;
      }
      if (_iac == 2) {
        // DO/DONT -> WONT, WILL/WONT -> DONT (nichts aushandeln)
        if (_iacCommand == 253) reply?.call([_iacByte, 252, b]);
        if (_iacCommand == 251) reply?.call([_iacByte, 254, b]);
        _iac = 0;
        continue;
      }
      if (_iac == 3) {
        if (b == _iacByte) _iac = 4;
        continue;
      }
      if (_iac == 4) {
        _iac = b == 240 ? 0 : 3;
        continue;
      }
      if (b == _iacByte) {
        _iac = 1;
        continue;
      }
      _plain(b, lines);
    }
    return lines;
  }

  void _plain(int b, List<String> lines) {
    if (b == 13 || b == 10) {
      // Gegenstueck direkt nach einem Umbruch gehoert zum selben Umbruch
      if (_lastBreak != 0 && _lastBreak != b) {
        _lastBreak = 0;
        return;
      }
      lines.add(decode(_line));
      _line.clear();
      _lastBreak = b;
      return;
    }
    _lastBreak = 0;
    if (b == 0 || b == 7) return; // NUL, Klingel
    if (b == 8) {
      if (_line.isNotEmpty) _line.removeLast();
      return;
    }
    _line.add(b);
  }

  /// Angefangene Zeile ohne Umbruch (z. B. "Login:" oder "==>")
  String get pending => decode(_line);

  void reset() {
    _line.clear();
    _lastBreak = 0;
    _iac = 0;
  }

  static String decode(List<int> bytes) {
    if (bytes.isEmpty) return '';
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }
}

/// Telnet-Zugang zu einem Packet-Knoten. Genau eine Verbindung.
class PacketTelnetService extends ChangeNotifier {
  PacketTelnetService({
    required String Function() defaultCallSign,
    this.connectTimeout = const Duration(seconds: 8),
    this.logoutTimeout = const Duration(seconds: 2),
    this.maxLines = 2000,
    void Function()? alert,
  }) : _defaultCallSign = defaultCallSign,
       _alert = alert ?? _systemAlert;

  static const String _settingsKey = 'pktTelnet';
  static const String _modeKey = 'pktMode';

  /// Muster fuer die Login-Aufforderung (TheNetNode: "Login:")
  static final RegExp loginPrompt = RegExp(
    r'(login|call(sign)?|rufzeichen|your call)\s*:?\s*$',
    caseSensitive: false,
  );

  /// Private Nachricht von TheNetNode (TALK), z. B. bei MO0NET:
  /// "Msg from 13ct5 (use TALK to reply): Test" – Absender ohne SSID und
  /// klein geschrieben, oft direkt hinter der Eingabeaufforderung "==>"
  static final RegExp talkMessage = RegExp(
    r'Msg from ([A-Za-z0-9/]+(?:-\d{1,2})?)\s*(?:\([^)]*\))?\s*:\s?(.*)$',
    caseSensitive: false,
  );

  /// Eintrag in der Nutzerliste (U): "Uplink(13CT5)   P9 …"
  static final RegExp _uplink = RegExp(
    r'\bUplink\(([A-Za-z0-9/]+(?:-\d{1,2})?)\)',
    caseSensitive: false,
  );

  /// TALK an jemanden, der nicht angemeldet ist ("No User", "No such User!")
  static final RegExp _noUser = RegExp(
    r'\bNo (such )?User\b',
    caseSensitive: false,
  );

  /// Eigene Befehle: TALK <call> … bzw. U/USER
  static final RegExp _talkCommand = RegExp(
    r'^\s*TA(?:LK?)?\s+(\S+)',
    caseSensitive: false,
  );
  static final RegExp _userCommand = RegExp(
    r'^\s*U(?:S(?:E(?:RS?)?)?)?\s*$',
    caseSensitive: false,
  );

  final String Function() _defaultCallSign;
  final void Function() _alert;
  final Duration connectTimeout;
  final Duration logoutTimeout;
  final int maxLines;

  PacketMode mode = PacketMode.radio;
  TelnetSettings settings = const TelnetSettings();
  TelnetState state = TelnetState.off;
  String status = 'Nicht verbunden';

  /// Empfangene Zeilen (aelteste zuerst) und angefangene Zeile
  final List<TelnetLine> lines = <TelnetLine>[];
  String pending = '';

  /// Stationen am Knoten laut letzter Nutzerliste (U), ohne einen selbst
  final List<String> stationsAtNode = <String>[];

  /// Private Nachrichten, die eingingen, waehrend das Telnet-Fenster zu war
  int unreadTalk = 0;

  /// Absender der letzten privaten Nachricht
  String? lastTalkFrom;

  bool _viewVisible = false;
  String? _talkTarget;

  Socket? _socket;
  StreamSubscription<List<int>>? _sub;
  TelnetLineDecoder? _decoder;
  bool _loggedIn = false;
  bool _closing = false;
  bool _disposed = false;

  bool get connected => state == TelnetState.connected;

  /// Rufzeichen fuer den Login: Eintrag, sonst Programmeinstellungen
  String get loginCallSign {
    final own = settings.callSign.trim().toUpperCase();
    return own.isNotEmpty ? own : defaultLoginCallSign;
  }

  /// Rufzeichen aus den Programmeinstellungen
  String get defaultLoginCallSign => _defaultCallSign().trim().toUpperCase();

  /// "MO0NET · www.mo1net.de:10023"
  String get targetLabel {
    final name = settings.name.trim();
    final address = '${settings.host}:${settings.port}';
    return name.isEmpty ? address : '$name · $address';
  }

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      mode = p.getString(_modeKey) == 'telnet'
          ? PacketMode.telnet
          : PacketMode.radio;
      final stored = p.getString(_settingsKey);
      if (stored != null && stored.isNotEmpty) {
        settings = TelnetSettings.fromJson(
          jsonDecode(stored) as Map<String, dynamic>,
        );
      }
    } catch (e) {
      AppLogger.warn('TELNET', 'Einstellungen nicht lesbar', e);
    }
    _notify();
  }

  void setMode(PacketMode next) {
    if (next == mode) return;
    mode = next;
    _persist((p) => p.setString(_modeKey, next.name));
    _notify();
  }

  /// Neue Einstellungen (wirken beim naechsten Verbinden)
  void setSettings(TelnetSettings next) {
    settings = next;
    _persist((p) => p.setString(_settingsKey, jsonEncode(next.toJson())));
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

  Future<void> connect() async {
    if (state == TelnetState.connecting || state == TelnetState.connected) {
      return;
    }
    final problem = settings.problem;
    if (problem != null) {
      _fail(problem);
      return;
    }
    if (settings.autoLogin && loginCallSign.isEmpty) {
      _fail('Kein Rufzeichen – in den Einstellungen eintragen');
      return;
    }
    final host = settings.host.trim();
    final port = settings.port;
    state = TelnetState.connecting;
    status = 'Verbinde mit ${settings.name.isEmpty ? host : settings.name} …';
    _closing = false;
    _loggedIn = false;
    _talkTarget = null;
    stationsAtNode.clear();
    _notify();
    final Socket socket;
    try {
      socket = await Socket.connect(host, port, timeout: connectTimeout);
    } on SocketException catch (e) {
      AppLogger.warn('TELNET', 'Verbindung zu $host:$port fehlgeschlagen', e);
      _fail(_failureText(e, host, port));
      return;
    } catch (e) {
      _fail('Verbindung fehlgeschlagen: $e');
      return;
    }
    if (_disposed) {
      socket.destroy();
      return;
    }
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    _decoder = TelnetLineDecoder(reply: _sendRaw);
    _addSystem('Verbunden mit $targetLabel');
    state = TelnetState.connected;
    status = 'Verbunden mit ${settings.name.isEmpty ? host : settings.name}';
    AppLogger.info('TELNET', 'Verbunden mit $host:$port');
    _sub = socket.listen(
      _onData,
      onDone: _onClosed,
      onError: (Object e) {
        AppLogger.warn('TELNET', 'Verbindungsfehler', e);
        _onClosed();
      },
      cancelOnError: true,
    );
    _notify();
  }

  static String _failureText(SocketException e, String host, int port) {
    final code = e.osError?.errorCode;
    final message = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
    if (code == 11001 ||
        code == 11004 ||
        message.contains('host lookup') ||
        message.contains('no such host')) {
      return 'Server „$host“ nicht gefunden – Adresse oder Internet prüfen';
    }
    if (code == 10061 ||
        code == 1225 ||
        code == 111 ||
        code == 61 ||
        message.contains('refused') ||
        message.contains('abgelehnt')) {
      return '$host lehnt Port $port ab – Server offline oder Port geändert?';
    }
    return '$host:$port nicht erreichbar – Internet prüfen';
  }

  void _onData(List<int> data) {
    final decoder = _decoder;
    if (decoder == null) return;
    for (final line in decoder.add(data)) {
      _receive(line);
    }
    pending = decoder.pending;
    if (settings.autoLogin &&
        !_loggedIn &&
        loginPrompt.hasMatch(pending.trimRight())) {
      _loggedIn = true;
      final call = loginCallSign;
      AppLogger.info('TELNET', 'Automatische Anmeldung als $call');
      _addLine('$pending $call', TelnetLineKind.sent);
      pending = '';
      decoder.reset();
      _sendLine(call);
    }
    _notify();
  }

  /// Empfangene Zeile: private Nachrichten, Nutzerliste und "No User"
  /// erkennen, alles andere unveraendert anzeigen
  void _receive(String line) {
    final talk = talkMessage.firstMatch(line);
    if (talk != null) {
      final prefix = line.substring(0, talk.start).trimRight();
      if (prefix.isEmpty || prefix.endsWith('==>')) {
        if (prefix.isNotEmpty) _addLine(prefix, TelnetLineKind.received);
        final from = talk.group(1)!.toUpperCase();
        _addLine(talk.group(2)!.trimRight(), TelnetLineKind.talk, from: from);
        lastTalkFrom = from;
        if (!_viewVisible) unreadTalk++;
        AppLogger.info('TELNET', 'Private Nachricht von $from');
        try {
          _alert();
        } catch (_) {}
        return;
      }
    }
    _addLine(line, TelnetLineKind.received);
    final own = loginCallSign.split('-').first;
    for (final m in _uplink.allMatches(line)) {
      final call = m.group(1)!.toUpperCase();
      if (call.split('-').first == own || stationsAtNode.contains(call)) {
        continue;
      }
      stationsAtNode.add(call);
    }
    final target = _talkTarget;
    if (target != null && _noUser.hasMatch(line)) {
      _talkTarget = null;
      _addSystem(
        '$target ist gerade nicht am Knoten angemeldet – TALK erreicht nur '
        'angemeldete Stationen (WER IST DA? zeigt, wer da ist)',
      );
    }
  }

  static void _systemAlert() {
    unawaited(
      SystemSound.play(SystemSoundType.alert).catchError((Object _) {}),
    );
  }

  /// Das Telnet-Fenster ist sichtbar: neue Nachrichten gelten als gelesen
  void setViewVisible(bool visible) {
    _viewVisible = visible;
    if (visible && unreadTalk > 0) {
      unreadTalk = 0;
      _notify();
    }
  }

  void _onClosed() {
    final wasClosing = _closing;
    _release();
    if (_disposed) return;
    if (pending.isNotEmpty) {
      _addLine(pending, TelnetLineKind.received);
      pending = '';
    }
    _addSystem('Verbindung beendet');
    state = wasClosing ? TelnetState.off : TelnetState.failed;
    status = wasClosing ? 'Getrennt' : 'Verbindung vom Server beendet';
    AppLogger.info('TELNET', status);
    _notify();
  }

  void _release() {
    final socket = _socket;
    _socket = null;
    unawaited(_sub?.cancel());
    _sub = null;
    _decoder = null;
    socket?.destroy();
  }

  /// Abmelden ("BYE"), kurz auf das Ende warten, dann freigeben
  Future<void> disconnect() async {
    final socket = _socket;
    if (socket == null) {
      if (state != TelnetState.off) {
        state = TelnetState.off;
        status = 'Nicht verbunden';
        _notify();
      }
      return;
    }
    _closing = true;
    status = 'Melde ab …';
    _notify();
    final closed = Completer<void>();
    void done() {
      if (!closed.isCompleted) closed.complete();
    }

    final watcher = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (_socket == null) done();
    });
    _addLine('${pending}BYE', TelnetLineKind.sent);
    pending = '';
    _decoder?.reset();
    try {
      _sendLine('BYE');
      await socket.flush();
      await closed.future.timeout(logoutTimeout);
    } catch (_) {
      // Server hat nicht selbst getrennt: hart schliessen
    } finally {
      watcher.cancel();
    }
    if (_socket != null) _onClosed();
  }

  // --------------------------------------------------------------- Senden

  /// Eine Zeile an den Knoten (Abschluss CR, wie von TheNetNode erwartet)
  void send(String text) {
    if (!connected) throw StateError('Nicht mit dem Telnet-Server verbunden');
    final line = text.replaceAll(RegExp(r'[\r\n]'), ' ');
    _talkTarget = _talkCommand.firstMatch(line)?.group(1)?.toUpperCase();
    if (_userCommand.hasMatch(line)) stationsAtNode.clear();
    final shown = pending.isEmpty ? line : '$pending$line';
    _addLine(shown, TelnetLineKind.sent);
    pending = '';
    _decoder?.reset();
    _sendLine(line);
    _notify();
  }

  void _sendLine(String line) => _sendRaw([..._encode(line), 13]);

  /// Latin-1, wenn moeglich (aeltere Knoten), sonst UTF-8
  static List<int> _encode(String text) {
    if (text.runes.every((r) => r <= 0xff)) return latin1.encode(text);
    return utf8.encode(text);
  }

  void _sendRaw(List<int> bytes) {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.add(bytes);
    } catch (e) {
      AppLogger.warn('TELNET', 'Senden fehlgeschlagen', e);
    }
  }

  // ------------------------------------------------------------- Anzeige

  void _addSystem(String text) => _addLine(text, TelnetLineKind.system);

  void _addLine(String text, TelnetLineKind kind, {String? from}) {
    lines.add(TelnetLine(text, kind, from: from));
    if (lines.length > maxLines) {
      lines.removeRange(0, lines.length - maxLines);
    }
  }

  void clearScreen() {
    lines.clear();
    _notify();
  }

  void _fail(String text) {
    state = TelnetState.failed;
    status = text;
    _addSystem(text);
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    final socket = _socket;
    if (socket != null) {
      try {
        socket.add([..._encode('BYE'), 13]);
      } catch (_) {}
    }
    _release();
    super.dispose();
  }
}

/// talk = private Nachricht (TALK) an einen selbst, Absender in [from]
enum TelnetLineKind { received, sent, system, talk }

class TelnetLine {
  const TelnetLine(this.text, this.kind, {this.from});
  final String text;
  final TelnetLineKind kind;
  final String? from;
}
