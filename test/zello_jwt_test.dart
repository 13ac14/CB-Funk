import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/services/zello/zello_jwt.dart';

/// Wegwerf-Testschluessel (nur fuer diesen Test erzeugt, NICHT der Zello-Key)
const String _testKey = """
-----BEGIN PRIVATE KEY-----
MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQCY3Dxwnqjn8S6x
LbP76BjysPLFeP0WvJr+Dns/9uUAkKbSGy4mMEXt+0O8XAd6Aldm2ZZHFtGGaqk6
HEkXHkpccuqt8eVgF9MqlSsDrc4v7v+9B21Hn8CIh03S5R6ymyqsBOANsHB1qBU7
fxdZF6QUHC9jFd9NeaQH8WfVwgyxBVVSOuGZQtYg2YhisEIXl67t6fxHxFO5xGAa
fitGJOUAfWFE/yoqqlgGfmaK16QsD9LAk6GxVLK15RBprd6F6SsGkWuuxhP+Ltl6
pTxN52wGHT5JJnFnLfd9chJBQNS1ehCauIAOE0RnEIow8YeWQw+ZGPj5794eX9rk
jzgZKUb3AgMBAAECggEAMiiqiIX3hMyGdss5cSKy9QgNUbEm00wmS9FyrgWVFX9h
zjXvCcbzW2kEzA0iwu17wpsJjeA19raPOytG7Jga7IUk7tkeXE7VEvcJu1ZP/zic
oGmMeWE5a1OCvP5D+XWjJfkfkD5iWKlD9lb40VpJk/O/tPLbaG/O3HBhkynuwjMs
qBs+EfyFNFpZdbTGyRLKvP+ojUqkHmBtnNVl6Nu7vCXKGnhDEuP16jAKunRoqlSR
SXQadPQcD76kLLYuGkASXgouaK9N8r6+RvAHQaw5mUrXpcpsFWQaqNIgFKhaaDAu
RUY0RFGGbLDwpefsPeVntBVVor2r3YxWMfaPSFT00QKBgQDUkOp4wHuzywJN+AzM
pI70f0FyD00yYdewM12pHPoXAIw6g1uF2+eVaFg5WifZ59WMd0G9yc1f7jkHQxDe
z97HU8VQxcR0fNHjMtk1HlpdFrE1Takc5KuLSYpr6hh5C4EvwJyAtAOkGojxvtB0
hd4/K0n8BUunIp54WbEAHhmxWQKBgQC4GC4ot1HsSq4Nw2Guo5KUyyxTKgj/4Wli
Qq6fulHIrhUZX3wT4k0W5dY3inp+WDZHgBkxCwIggp6GgoV9gngvv0Qwfn2rVmeO
d7g9r9AovMa42P2HLSRkBoRGTMWivM8+bPEu+WzW1F0/iP2J5N1EBl9XhZ6BZN3+
aZ9cjT3gzwKBgQC+kn3kbI17D9KtHGo9Pnt78Gs4W0eWl+nL6wFZkMUWwkL2YrY3
OIRTiw0tvgpkblkiafjisn4SN32haRtC55KPmicY13XeCdoSm4/o86GIO8P8SfgI
E2tIoVIclfAC9bGIomKtcLai9bc5JR22mh46/BCEhirhWURCGgd6V4IpYQKBgEZS
3lcpaD8WbBTP3SHEVHtIfZ8rQJLWvdYOWPylRRafAWpW4mQKH56un71Jxe87rUh0
86qbZO2cWAhUFcBTNawvqVHJECKCeD6hFx1haugU7Oix429e3DblkmP0cc7vx082
eI+UMnKCXzilEQ07Axc4Q/WAEoOlT3QfTwQg5FFbAoGBAMOX07mqaxYjcpSss3mk
6kCkiu/wxgTglBZq7JQiC5xRtISXBKwLehk7Gz0XYQgENg6rDlt6Iqpx3nn35vNn
Wxm9tTftfBq94C2on7ns1NHxRvvTqnQKUfa9mJ5VcaAhOlA0GuqZv5g0ajYxvec3
BdtOlcSoK1bA+EmNxO11khRu
-----END PRIVATE KEY-----
""";

/// Mit OpenSSL erzeugt: openssl dgst -sha256 -sign test.pem in.txt | base64
const String _openSslSignature =
    'B2GSnTk4BmQhapgE4nW/4ZEKZ/MoJ1WnxWgbc9N3ARnrULL4fSnkGMxzqEnqypdjObaOcD/WSJpRv/dfCf03EWMIMEVIJKhKLUS93frvUzjJUhDhbUOw/YHS03stFVYsUlWhhcQRqFIR5YFoqbg/8hdJJyT7yyd5qp/RapRTeFC85KD8xyuloQt1y+fQlCV4elt9KbfzwTSBQD3Kpuy2cizgDh+a45zivDykMzrKG97wxw4gyWnAfaBh2S1ej8v3SgKYBcB+GJX7RRNkJSIET8aFUjoF6VOnIHDLFDJwMEPgnbgxeKhRiEabSxqcMlAGB19KcA7vLBJPgrA2Hv4zIA==';
const String _signingInput =
    'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJ0ZXN0LmlzcyIsImV4cCI6MTcwMDAwMDAwMH0';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('SHA-256 liefert die offiziellen Prüfwerte', () {
    expect(
      _hex(Sha256.hash(utf8.encode('abc'))),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(
      _hex(Sha256.hash(<int>[])),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      _hex(
        Sha256.hash(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
      ),
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
    );
    // ueber mehrere 64-Byte-Bloecke
    expect(
      _hex(Sha256.hash(List<int>.filled(1000, 0x61))),
      '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    );
  });

  test('RS256-Signatur ist identisch mit OpenSSL', () {
    final key = RsaPrivateKey.fromPem(_testKey);
    expect(key.modulus.bitLength, 2048);
    final message = Uint8List.fromList(utf8.encode(_signingInput));
    final signature = key.signSha256(message);
    expect(base64Encode(signature), _openSslSignature);
    expect(key.verifySha256(message, signature), isTrue);
    expect(
      key.verifySha256(Uint8List.fromList(utf8.encode('anders')), signature),
      isFalse,
    );
  });

  test('Zello-Token: Header, iss, exp und gültige Signatur', () {
    final signer = ZelloTokenSigner.fromPem(issuer: 'test.iss', pem: _testKey);
    final now = DateTime.utc(2026, 11, 30, 12);
    final token = signer.token(now: now);
    final parts = token.split('.');
    expect(parts, hasLength(3));
    expect(token.contains('='), isFalse);
    String decode(String part) =>
        utf8.decode(base64Url.decode(base64Url.normalize(part)));
    expect(jsonDecode(decode(parts[0])), {'alg': 'RS256', 'typ': 'JWT'});
    final claims = jsonDecode(decode(parts[1])) as Map<String, dynamic>;
    expect(claims.keys.toSet(), {'iss', 'exp'});
    expect(claims['iss'], 'test.iss');
    expect(claims['exp'], now.millisecondsSinceEpoch ~/ 1000 + 120);
    final key = RsaPrivateKey.fromPem(_testKey);
    expect(
      key.verifySha256(
        Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}')),
        base64Url.decode(base64Url.normalize(parts[2])),
      ),
      isTrue,
    );
  });

  test('Ungültiger Schlüssel wird abgelehnt', () {
    expect(
      () => RsaPrivateKey.fromPem('-----BEGIN PRIVATE KEY-----\nAAAA\n'),
      throwsFormatException,
    );
  });
}
