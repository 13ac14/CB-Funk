import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Schluesselpaar der Admins und Unterschrift der Sperrliste.
/// Reines Dart (ohne Flutter), damit auch tools/admin_key.dart es nutzt.
///
/// Der geheime Schluessel wird nur verschluesselt weitergegeben, als eine
/// Textzeile "CBFUNK-ADMIN-1:<Base64>" (scrypt + AES-256-GCM).
class AdminKeyException implements Exception {
  const AdminKeyException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AdminKey {
  AdminKey._(this._d, this.publicKey);

  final BigInt _d;

  /// Oeffentlicher Schluessel (Base64, komprimierter Punkt)
  final String publicKey;

  static const String prefix = 'CBFUNK-ADMIN-1:';
  static const int minPasswordLength = 10;
  static const int _saltLength = 16;
  static const int _ivLength = 12;
  static const int _scryptN = 1 << 15;

  static ECDomainParameters get _curve => ECCurve_secp256r1();

  /// Trennt diese Unterschriften von jedem anderen Verwendungszweck
  static final List<int> _context = ascii.encode('cbfunk-mod-v1\n');

  static Uint8List _random(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }

  /// Neues Schluesselpaar
  factory AdminKey.generate() {
    final n = _curve.n;
    while (true) {
      final d = _toInt(_random(32));
      if (d > BigInt.zero && d < n) return AdminKey._fromScalar(d);
    }
  }

  factory AdminKey._fromScalar(BigInt d) {
    final curve = _curve;
    if (d <= BigInt.zero || d >= curve.n) {
      throw const AdminKeyException('Admin-Schlüssel ist beschädigt');
    }
    final point = (curve.G * d)!;
    return AdminKey._(d, base64.encode(point.getEncoded(true)));
  }

  /// Fehlerbeschreibung fuer ein neues Passwort oder null
  static String? passwordProblem(String password) {
    if (password.length < minPasswordLength) {
      return 'Passwort braucht mindestens $minPasswordLength Zeichen';
    }
    if (password.trim() != password) {
      return 'Passwort darf nicht mit einem Leerzeichen beginnen oder enden';
    }
    return null;
  }

  /// Verschluesselte Textzeile zum Aufbewahren und Weitergeben
  String encrypt(String password) {
    final problem = passwordProblem(password);
    if (problem != null) throw AdminKeyException(problem);
    final salt = _random(_saltLength);
    final iv = _random(_ivLength);
    final sealed = _gcm(true, password, salt, iv).process(_toBytes(_d));
    return '$prefix${base64.encode([...salt, ...iv, ...sealed])}';
  }

  /// Oeffnet die Textzeile mit dem Passwort
  factory AdminKey.decrypt(String text, String password) {
    final raw = _parse(text);
    if (raw == null) {
      throw const AdminKeyException('Das ist kein gültiger Admin-Schlüssel');
    }
    const head = _saltLength + _ivLength;
    final Uint8List plain;
    try {
      plain = _gcm(
        false,
        password,
        raw.sublist(0, _saltLength),
        raw.sublist(_saltLength, head),
      ).process(raw.sublist(head));
    } catch (_) {
      throw const AdminKeyException('Passwort falsch');
    }
    return AdminKey._fromScalar(_toInt(plain));
  }

  /// Sieht der Text wie ein Admin-Schluessel aus?
  static bool looksValid(String text) => _parse(text) != null;

  static Uint8List? _parse(String text) {
    final compact = text.replaceAll(RegExp(r'\s'), '');
    if (!compact.startsWith(prefix)) return null;
    try {
      final raw = base64.decode(compact.substring(prefix.length));
      // 32 Byte Schluessel + 16 Byte Pruefwert
      return raw.length == _saltLength + _ivLength + 48 ? raw : null;
    } on FormatException {
      return null;
    }
  }

  static GCMBlockCipher _gcm(
    bool encrypt,
    String password,
    Uint8List salt,
    Uint8List iv,
  ) {
    final kdf = Scrypt()..init(ScryptParameters(_scryptN, 8, 1, 32, salt));
    final key = kdf.process(Uint8List.fromList(utf8.encode(password)));
    return GCMBlockCipher(AESEngine())..init(
      encrypt,
      AEADParameters(KeyParameter(key), 128, iv, ascii.encode(prefix)),
    );
  }

  // ---------------------------------------------------------- Unterschrift

  static Uint8List _message(Uint8List data) =>
      Uint8List.fromList([..._context, ...data]);

  /// Unterschrift (Base64 von r||s)
  String sign(Uint8List data) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter(ECPrivateKey(_d, _curve)));
    final s = signer.generateSignature(_message(data)) as ECSignature;
    return base64.encode([..._toBytes(s.r), ..._toBytes(s.s)]);
  }

  static bool verify(String publicKey, Uint8List data, String signature) {
    try {
      final raw = base64.decode(signature);
      if (raw.length != 64) return false;
      final curve = _curve;
      final point = curve.curve.decodePoint(base64.decode(publicKey));
      if (point == null || point.isInfinity) return false;
      final verifier = ECDSASigner(SHA256Digest())
        ..init(false, PublicKeyParameter(ECPublicKey(point, curve)));
      return verifier.verifySignature(
        _message(data),
        ECSignature(_toInt(raw.sublist(0, 32)), _toInt(raw.sublist(32))),
      );
    } catch (_) {
      return false;
    }
  }

  static BigInt _toInt(List<int> bytes) {
    var value = BigInt.zero;
    for (final b in bytes) {
      value = (value << 8) | BigInt.from(b);
    }
    return value;
  }

  static Uint8List _toBytes(BigInt value) {
    final out = Uint8List(32);
    var rest = value;
    for (var i = 31; i >= 0; i--) {
      out[i] = (rest & BigInt.from(255)).toInt();
      rest >>= 8;
    }
    return out;
  }
}
