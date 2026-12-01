import 'dart:convert';
import 'dart:typed_data';

/// Hilfsfunktionen fuer die Zello Channel API (JSON-Befehle und
/// Binaerpakete), ohne Netzwerk.
class ZelloProtocol {
  ZelloProtocol._();

  static const String defaultServer = 'wss://zello.io/ws';
  static const int audioPacketType = 0x01;

  /// Codec-Header: Abtastrate (16 Bit LE), Rahmen pro Paket, Rahmenlaenge ms
  static String codecHeader({
    required int sampleRate,
    required int framesPerPacket,
    required int frameMs,
  }) {
    final bytes = Uint8List(4)
      ..[0] = sampleRate & 0xff
      ..[1] = (sampleRate >> 8) & 0xff
      ..[2] = framesPerPacket
      ..[3] = frameMs;
    return base64Encode(bytes);
  }

  /// Liest den Codec-Header; null bei ungueltigem Inhalt.
  static ({int sampleRate, int framesPerPacket, int frameMs})? parseCodecHeader(
    String? header,
  ) {
    if (header == null) return null;
    try {
      final bytes = base64Decode(header);
      if (bytes.length < 4) return null;
      return (
        sampleRate: bytes[0] | (bytes[1] << 8),
        framesPerPacket: bytes[2],
        frameMs: bytes[3],
      );
    } catch (_) {
      return null;
    }
  }

  /// Audio-Paket: Typ 0x01, Stream-ID und Paket-ID (Big Endian), Daten.
  static Uint8List audioPacket(
    int streamId,
    Uint8List data, {
    int packetId = 0,
  }) {
    final out = Uint8List(9 + data.length);
    ByteData.sublistView(out)
      ..setUint8(0, audioPacketType)
      ..setUint32(1, streamId)
      ..setUint32(5, packetId);
    out.setRange(9, out.length, data);
    return out;
  }

  static ({int streamId, int packetId, Uint8List data})? parseAudioPacket(
    Uint8List bytes,
  ) {
    if (bytes.length < 9 || bytes[0] != audioPacketType) return null;
    final view = ByteData.sublistView(bytes);
    return (
      streamId: view.getUint32(1),
      packetId: view.getUint32(5),
      data: Uint8List.sublistView(bytes, 9),
    );
  }

  /// logon-Befehl. Bei vorhandenem refresh_token ersetzt dieser den Token.
  static Map<String, Object?> logon({
    required int seq,
    required String channel,
    String username = '',
    String password = '',
    String authToken = '',
    String refreshToken = '',
    String version = '',
  }) => <String, Object?>{
    'command': 'logon',
    'seq': seq,
    if (refreshToken.isNotEmpty)
      'refresh_token': refreshToken
    else if (authToken.isNotEmpty)
      'auth_token': authToken,
    if (username.isNotEmpty) 'username': username,
    if (username.isNotEmpty) 'password': password,
    'channels': <String>[channel],
    if (version.isNotEmpty) 'version': version,
    'platform_type': 'pc',
    'platform_name': 'CB-Funk',
  };

  /// Nur-Token-Anmeldung (ohne Benutzerkonto, nur hoeren), um nach einer
  /// Ablehnung zu pruefen, ob Zello den App-Zugang (Token) akzeptiert.
  static Map<String, Object?> tokenCheck({
    required String channel,
    required String authToken,
  }) => <String, Object?>{
    'command': 'logon',
    'seq': 1,
    'auth_token': authToken,
    'channels': <String>[channel],
    'listen_only': true,
  };

  /// Kopie eines Befehls fuer das Log, Geheimnisse unkenntlich.
  static Map<String, Object?> masked(Map<String, Object?> command) => {
    for (final entry in command.entries)
      entry.key: switch (entry.key) {
        'password' => (entry.value as String? ?? '').isEmpty ? '(leer)' : '***',
        'auth_token' || 'refresh_token' => '***',
        _ => entry.value,
      },
  };

  /// Verstaendliche Meldung zu Zello-Fehlercodes.
  static String describeError(String code) => switch (code) {
    'not authorized' =>
      'Anmeldung abgelehnt – Benutzername, Passwort oder App-Zugang ungültig',
    'not enough params' => 'Unvollständige Anmeldedaten',
    'channels limit exceeded' => 'Zu viele Kanäle',
    'channel is not ready' => 'Kanal ist noch nicht bereit',
    'listen only connection' => 'Nur-Hören-Verbindung, Senden nicht erlaubt',
    'failed to start stream' => 'Senden an Zello nicht möglich (Kanal belegt?)',
    'not logged in' => 'Nicht angemeldet',
    'server closed connection' => 'Server hat die Verbindung beendet',
    'internal server error' => 'Interner Fehler beim Zello-Server',
    _ => code,
  };
}
