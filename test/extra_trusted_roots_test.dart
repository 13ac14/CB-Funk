import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:cb_funk/services/extra_trusted_roots.dart';

/// SHA-256-Fingerabdruck des DER-Inhalts eines PEM-Zertifikats
String _fingerprint(String pem) {
  final body = pem
      .replaceAll('-----BEGIN CERTIFICATE-----', '')
      .replaceAll('-----END CERTIFICATE-----', '')
      .replaceAll(RegExp(r'\s'), '');
  final digest = SHA256Digest().process(
    Uint8List.fromList(base64.decode(body)),
  );
  return digest
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(':');
}

void main() {
  test('eingebaute Wurzeln sind genau ISRG Root X1 und X2', () {
    expect(
      _fingerprint(ExtraTrustedRoots.isrgRootX1),
      '96:BC:EC:06:26:49:76:F3:74:60:77:9A:CF:28:C5:A7:'
      'CF:E8:A3:C0:AA:E1:1A:8F:FC:EE:05:C0:BD:DF:08:C6',
    );
    expect(
      _fingerprint(ExtraTrustedRoots.isrgRootX2),
      '69:72:9B:8E:15:A8:6E:FC:17:7A:57:AF:B7:17:1D:FC:'
      '64:AD:D2:8C:2F:CA:8C:F1:50:7E:34:45:3C:CB:14:70',
    );
  });

  test('Wurzeln lassen sich als vertrauenswürdig laden', () {
    final context = SecurityContext(withTrustedRoots: false);
    for (final pem in [
      ExtraTrustedRoots.isrgRootX1,
      ExtraTrustedRoots.isrgRootX2,
    ]) {
      expect(
        () => context.setTrustedCertificatesBytes(utf8.encode(pem)),
        returnsNormally,
      );
    }
  });

  test('ausserhalb von Android ohne Wirkung', () {
    // Windows-Test: darf nichts tun und nicht werfen
    expect(ExtraTrustedRoots.ensure, returnsNormally);
  });
}
