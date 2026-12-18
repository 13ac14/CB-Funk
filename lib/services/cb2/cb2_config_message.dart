import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../moderation/admin_key.dart';
import 'cb2_settings.dart';

/// Vom Admin veroeffentlichte Serverdaten fuer CB 2, wie sie gespeichert auf
/// dem (offenen) Broker von CB 1 liegen:
/// {"v":1,"data":"<Base64>","sig":"<Base64>"}
/// data = Kennung + {"rev":<ms, immer steigend>,"iv":..,"box":..}
///
/// Unterschrift mit dem Admin-Schluessel: Niemand sonst kann Nutzer auf einen
/// falschen Server lenken. Verschluesselung (AES-256-GCM): Wer nur am Broker
/// mitliest, sieht die Daten nicht.
class Cb2ConfigMessage {
  const Cb2ConfigMessage._(this.rev, this._iv, this._box);

  final int rev;
  final Uint8List _iv;
  final Uint8List _box;

  /// Trennt diese Nachricht von der Sperrliste, die denselben Schluessel
  /// nutzt: Keine der beiden ist als die andere gueltig.
  static final Uint8List _context = ascii.encode('cbfunk-cb2-v1\n');

  static const int maxBytes = 8 * 1024;

  /// Immer gleich lang, damit die Laenge nichts ueber das Passwort verraet
  static const int _plainLength = 1024;

  static bool validKey(String key) {
    try {
      return base64.decode(key).length == 32;
    } on FormatException {
      return false;
    }
  }

  static Uint8List seal({
    required Cb2Server server,
    required int rev,
    required String key,
    required String Function(Uint8List data) sign,
  }) {
    final plain = utf8.encode(jsonEncode(server.toJson()));
    if (plain.length > _plainLength) {
      throw const FormatException('Die Serverdaten sind zu lang');
    }
    final padded = Uint8List(_plainLength)
      ..fillRange(0, _plainLength, 0x20)
      ..setAll(0, plain);
    final random = Random.secure();
    final iv = Uint8List.fromList(
      List<int>.generate(12, (_) => random.nextInt(256)),
    );
    final data = Uint8List.fromList([
      ..._context,
      ...utf8.encode(
        jsonEncode({
          'rev': rev,
          'iv': base64.encode(iv),
          'box': base64.encode(_gcm(true, key, iv, rev).process(padded)),
        }),
      ),
    ]);
    return utf8.encode(
      jsonEncode({'v': 1, 'data': base64.encode(data), 'sig': sign(data)}),
    );
  }

  /// Prueft Aufbau und Unterschrift; null = ungueltig oder nicht neuer als
  /// [newerThan] (dann ohne die teure Pruefung)
  static Cb2ConfigMessage? open(
    Uint8List bytes,
    String publicKey, {
    int newerThan = 0,
  }) {
    if (publicKey.isEmpty || bytes.isEmpty || bytes.length > maxBytes) {
      return null;
    }
    try {
      final outer = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (outer['v'] != 1) return null;
      final data = base64.decode(outer['data'] as String);
      for (var i = 0; i < _context.length; i++) {
        if (data[i] != _context[i]) return null;
      }
      final inner =
          jsonDecode(utf8.decode(data.sublist(_context.length)))
              as Map<String, dynamic>;
      final rev = inner['rev'] as int;
      if (rev <= newerThan) return null;
      if (!AdminKey.verify(publicKey, data, outer['sig'] as String)) {
        return null;
      }
      return Cb2ConfigMessage._(
        rev,
        base64.decode(inner['iv'] as String),
        base64.decode(inner['box'] as String),
      );
    } catch (_) {
      return null;
    }
  }

  /// null = mit einem anderen Schluessel verschluesselt
  Cb2Server? decrypt(String key) {
    try {
      final plain = _gcm(false, key, _iv, rev).process(_box);
      final server = Cb2Server.fromJson(
        jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
      );
      return server.complete ? server : null;
    } catch (_) {
      return null;
    }
  }

  static GCMBlockCipher _gcm(bool encrypt, String key, Uint8List iv, int rev) =>
      GCMBlockCipher(AESEngine())..init(
        encrypt,
        AEADParameters(
          KeyParameter(base64.decode(key)),
          128,
          iv,
          ascii.encode('cbfunk-cb2-v1:$rev'),
        ),
      );
}

/// Vorpruefung im Netzwerk-Isolate, damit eine Flut gefaelschter Nachrichten
/// auf dem offenen Broker nicht die Oberflaeche bremst.
class Cb2ConfigGate {
  Cb2ConfigGate(this.publicKey, {this.perSecond = 5});

  final String publicKey;
  final int perSecond;

  Uint8List? _good;
  int _rev = 0;
  int _checks = 0;
  final Stopwatch _window = Stopwatch()..start();

  /// Die gueltige Nachricht, leer = geloescht/ungueltig/veraltet,
  /// null = zu viele Nachrichten, nicht geprueft
  Uint8List? check(Uint8List bytes) {
    if (bytes.isEmpty || sameBytes(_good, bytes)) return bytes;
    if (_window.elapsedMilliseconds >= 1000) {
      _window.reset();
      _checks = 0;
    }
    if (++_checks > perSecond) return null;
    final message = Cb2ConfigMessage.open(bytes, publicKey, newerThan: _rev);
    if (message == null) return Uint8List(0);
    _good = bytes;
    _rev = message.rev;
    return bytes;
  }
}

bool sameBytes(Uint8List? a, Uint8List b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
