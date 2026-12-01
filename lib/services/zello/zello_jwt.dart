import 'dart:convert';
import 'dart:typed_data';

/// Erzeugt Zello-Auth-Tokens (JWT, RS256) im Hintergrund.
///
/// Laut Zello Channel API: Header {"alg":"RS256","typ":"JWT"}, Claims nur
/// "iss" (Issuer aus dem Zello-Entwicklerportal) und "exp" (Unix-Sekunden).
class ZelloTokenSigner {
  ZelloTokenSigner({required this.issuer, required RsaPrivateKey key})
    : _key = key;

  /// Aus PEM ("PRIVATE KEY" oder "RSA PRIVATE KEY") bzw. dem
  /// Base64-Inhalt ohne Kopf- und Fusszeile.
  factory ZelloTokenSigner.fromPem({
    required String issuer,
    required String pem,
  }) => ZelloTokenSigner(issuer: issuer, key: RsaPrivateKey.fromPem(pem));

  final String issuer;
  final RsaPrivateKey _key;

  /// Neuer Token. Gueltigkeit grosszuegig genug fuer leicht falsch gehende
  /// PC-Uhren; er wird nur beim Anmelden geprueft.
  String token({
    DateTime? now,
    Duration lifetime = const Duration(seconds: 120),
  }) {
    final issuedAt = (now ?? DateTime.now()).toUtc();
    final exp = issuedAt.add(lifetime).millisecondsSinceEpoch ~/ 1000;
    final header = _base64Url(utf8.encode('{"alg":"RS256","typ":"JWT"}'));
    final payload = _base64Url(
      utf8.encode(jsonEncode(<String, Object>{'iss': issuer, 'exp': exp})),
    );
    final input = '$header.$payload';
    final signature = _key.signSha256(Uint8List.fromList(utf8.encode(input)));
    return '$input.${_base64Url(signature)}';
  }

  static String _base64Url(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}

/// RSA-Privatschluessel mit Signatur nach PKCS#1 v1.5 (SHA-256).
class RsaPrivateKey {
  RsaPrivateKey({
    required this.modulus,
    required this.publicExponent,
    required this.privateExponent,
    required this.p,
    required this.q,
    required this.dp,
    required this.dq,
    required this.qInverse,
  });

  /// Liest PKCS#8 ("BEGIN PRIVATE KEY") oder PKCS#1 ("BEGIN RSA PRIVATE KEY").
  factory RsaPrivateKey.fromPem(String pem) {
    final body = pem
        .replaceAll(RegExp(r'-----[A-Z ]+-----'), '')
        .replaceAll(RegExp(r'\s'), '');
    final der = base64Decode(body);
    var reader = _DerReader(der);
    var sequence = reader.sequence();
    sequence.integer(); // Version
    if (sequence.peekTag == 0x30) {
      // PKCS#8: Algorithmus, danach der PKCS#1-Schluessel als OCTET STRING
      sequence.sequence();
      reader = _DerReader(sequence.octetString());
      sequence = reader.sequence();
      sequence.integer(); // Version
    }
    return RsaPrivateKey(
      modulus: sequence.integer(),
      publicExponent: sequence.integer(),
      privateExponent: sequence.integer(),
      p: sequence.integer(),
      q: sequence.integer(),
      dp: sequence.integer(),
      dq: sequence.integer(),
      qInverse: sequence.integer(),
    );
  }

  final BigInt modulus;
  final BigInt publicExponent;
  final BigInt privateExponent;
  final BigInt p;
  final BigInt q;
  final BigInt dp;
  final BigInt dq;
  final BigInt qInverse;

  int get lengthInBytes => (modulus.bitLength + 7) ~/ 8;

  /// DigestInfo-Praefix fuer SHA-256 (RFC 8017)
  static const List<int> _sha256DigestInfo = <int>[
    0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
    0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
  ];

  /// RSASSA-PKCS1-v1_5 mit SHA-256 (= RS256)
  Uint8List signSha256(Uint8List message) {
    final digest = Sha256.hash(message);
    final k = lengthInBytes;
    final t = <int>[..._sha256DigestInfo, ...digest];
    final encoded = Uint8List(k)
      ..[0] = 0x00
      ..[1] = 0x01;
    for (var i = 2; i < k - t.length - 1; i++) {
      encoded[i] = 0xff;
    }
    encoded[k - t.length - 1] = 0x00;
    encoded.setRange(k - t.length, k, t);
    final m = _toBigInt(encoded);
    // Chinesischer Restsatz: deutlich schneller als m^d mod n
    final m1 = m.modPow(dp, p);
    final m2 = m.modPow(dq, q);
    final h = (qInverse * (m1 - m2)) % p;
    final s = m2 + h * q;
    return _toBytes(s, k);
  }

  /// Prueft eine Signatur mit dem oeffentlichen Teil (fuer Tests/Selbsttest)
  bool verifySha256(Uint8List message, Uint8List signature) {
    final k = lengthInBytes;
    final decoded = _toBytes(
      _toBigInt(signature).modPow(publicExponent, modulus),
      k,
    );
    final digest = Sha256.hash(message);
    final expected = <int>[..._sha256DigestInfo, ...digest];
    if (decoded[0] != 0 || decoded[1] != 1) return false;
    for (var i = 0; i < expected.length; i++) {
      if (decoded[k - expected.length + i] != expected[i]) return false;
    }
    return true;
  }

  static BigInt _toBigInt(List<int> bytes) {
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  static Uint8List _toBytes(BigInt value, int length) {
    final out = Uint8List(length);
    var v = value;
    final mask = BigInt.from(0xff);
    for (var i = length - 1; i >= 0; i--) {
      out[i] = (v & mask).toInt();
      v = v >> 8;
    }
    return out;
  }
}

/// Minimaler DER-Leser fuer RSA-Schluessel
class _DerReader {
  _DerReader(this._bytes, [this._offset = 0, int? end])
    : _end = end ?? _bytes.length;

  final Uint8List _bytes;
  int _offset;
  final int _end;

  int get peekTag => _offset < _end ? _bytes[_offset] : -1;

  (int, int) _header(int tag) {
    if (_offset >= _end || _bytes[_offset] != tag) {
      throw const FormatException('Ungültiger Schlüssel (DER)');
    }
    _offset++;
    var length = _bytes[_offset++];
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _bytes[_offset++];
      }
    }
    final start = _offset;
    _offset += length;
    if (_offset > _end) {
      throw const FormatException('Ungültiger Schlüssel (Länge)');
    }
    return (start, length);
  }

  _DerReader sequence() {
    final (start, length) = _header(0x30);
    return _DerReader(_bytes, start, start + length);
  }

  BigInt integer() {
    final (start, length) = _header(0x02);
    var result = BigInt.zero;
    for (var i = start; i < start + length; i++) {
      result = (result << 8) | BigInt.from(_bytes[i]);
    }
    return result;
  }

  Uint8List octetString() {
    final (start, length) = _header(0x04);
    return Uint8List.sublistView(_bytes, start, start + length);
  }
}

/// SHA-256 (FIPS 180-4)
class Sha256 {
  Sha256._();

  static const List<int> _k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  static int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;

  static Uint8List hash(List<int> message) {
    final h = <int>[
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];
    final bitLength = message.length * 8;
    final padded = <int>[...message, 0x80];
    while (padded.length % 64 != 56) {
      padded.add(0);
    }
    for (var i = 7; i >= 0; i--) {
      padded.add((bitLength >> (i * 8)) & 0xff);
    }
    final w = List<int>.filled(64, 0);
    for (var chunk = 0; chunk < padded.length; chunk += 64) {
      for (var i = 0; i < 16; i++) {
        final j = chunk + i * 4;
        w[i] =
            (padded[j] << 24) |
            (padded[j + 1] << 16) |
            (padded[j + 2] << 8) |
            padded[j + 3];
      }
      for (var i = 16; i < 64; i++) {
        final s0 =
            _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }
      var a = h[0], b = h[1], c = h[2], d = h[3];
      var e = h[4], f = h[5], g = h[6], hh = h[7];
      for (var i = 0; i < 64; i++) {
        final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final t1 = (hh + s1 + ch + _k[i] + w[i]) & 0xffffffff;
        final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final t2 = (s0 + maj) & 0xffffffff;
        hh = g;
        g = f;
        f = e;
        e = (d + t1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (t1 + t2) & 0xffffffff;
      }
      h[0] = (h[0] + a) & 0xffffffff;
      h[1] = (h[1] + b) & 0xffffffff;
      h[2] = (h[2] + c) & 0xffffffff;
      h[3] = (h[3] + d) & 0xffffffff;
      h[4] = (h[4] + e) & 0xffffffff;
      h[5] = (h[5] + f) & 0xffffffff;
      h[6] = (h[6] + g) & 0xffffffff;
      h[7] = (h[7] + hh) & 0xffffffff;
    }
    final out = Uint8List(32);
    for (var i = 0; i < 8; i++) {
      out[i * 4] = (h[i] >> 24) & 0xff;
      out[i * 4 + 1] = (h[i] >> 16) & 0xff;
      out[i * 4 + 2] = (h[i] >> 8) & 0xff;
      out[i * 4 + 3] = h[i] & 0xff;
    }
    return out;
  }
}
