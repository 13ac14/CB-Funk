import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Meshtastic-Kanalverschluesselung (AES-CTR, wie die Firmware).
///
/// Schluessel aus dem Kanal-PSK:
/// - 0 Byte oder PSK-Index 0: unverschluesselt
/// - 1 Byte (Index n >= 1): Standardschluessel, letztes Byte + (n - 1)
///   ("AQ==" = Index 1 = Standardschluessel von LongFast)
/// - 16 bzw. 32 Byte: AES-128 bzw. AES-256; kuerzere Schluessel werden wie
///   in der Firmware mit Nullen auf 16 bzw. 32 Byte aufgefuellt.
///
/// Nonce (16 Byte): Paket-ID als uint64 little endian, Absender (uint32 LE),
/// 4 Null-Bytes.
class MeshChannelKey {
  MeshChannelKey._(this.key);

  /// null = Kanal ohne Verschluesselung
  final Uint8List? key;

  static final Uint8List defaultKey = Uint8List.fromList(const [
    0xd4, 0xf1, 0xbb, 0x3a, 0x20, 0x29, 0x07, 0x59, //
    0xf0, 0xbc, 0xff, 0xab, 0xcf, 0x4e, 0x69, 0x01,
  ]);

  /// Aus dem PSK (Bytes)
  factory MeshChannelKey.fromPsk(List<int> psk) {
    if (psk.isEmpty) return MeshChannelKey._(null);
    if (psk.length == 1) {
      final index = psk[0];
      if (index == 0) return MeshChannelKey._(null);
      final key = Uint8List.fromList(defaultKey);
      key[15] = (key[15] + index - 1) & 0xff;
      return MeshChannelKey._(key);
    }
    if (psk.length == 16 || psk.length == 32) {
      return MeshChannelKey._(Uint8List.fromList(psk));
    }
    final size = psk.length < 16 ? 16 : 32;
    if (psk.length > 32) {
      throw const FormatException('Schlüssel länger als 32 Byte');
    }
    final key = Uint8List(size)..setRange(0, psk.length, psk);
    return MeshChannelKey._(key);
  }

  /// Aus dem PSK in Base64 (wie in der Meshtastic-App angezeigt)
  factory MeshChannelKey.fromBase64(String psk) {
    final clean = psk.trim();
    final List<int> bytes;
    try {
      bytes = clean.isEmpty ? const <int>[] : base64.decode(clean);
    } on FormatException {
      throw const FormatException('Schlüssel ist kein gültiges Base64');
    }
    return MeshChannelKey.fromPsk(bytes);
  }

  bool get encrypted => key != null;

  /// Kanal-Hash (MeshPacket.channel bei verschluesselten Paketen):
  /// XOR aller Bytes des Kanalnamens XOR XOR aller Schluesselbytes
  int hashFor(String channelName) {
    var h = 0;
    for (final b in utf8.encode(channelName)) {
      h ^= b;
    }
    for (final b in key ?? Uint8List(0)) {
      h ^= b;
    }
    return h & 0xff;
  }

  /// Ver- und Entschluesseln sind bei AES-CTR dieselbe Operation
  Uint8List crypt({
    required int from,
    required int packetId,
    required List<int> data,
  }) {
    final k = key;
    if (k == null) return Uint8List.fromList(data);
    final nonce = Uint8List(16);
    final view = ByteData.sublistView(nonce);
    view.setUint32(0, packetId & 0xffffffff, Endian.little);
    view.setUint32(4, 0, Endian.little); // oberer Teil der 64-Bit-ID
    view.setUint32(8, from & 0xffffffff, Endian.little);
    final cipher = CTRStreamCipher(AESEngine())
      ..init(true, ParametersWithIV(KeyParameter(k), nonce));
    return cipher.process(Uint8List.fromList(data));
  }
}
