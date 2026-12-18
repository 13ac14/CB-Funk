import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Format des zweiten Funknetzes "CB 2" (am Server mitgelesen, 12/2026).
///
/// Themen (nur die offenen Kanaele, keine geschlossenen Runden):
///   chwi/a/<Kanal>/<Station>  Sprache, ein Paket je 20 ms
///   chwi/p/<Station>          Anwesenheit als JSON, gespeichert, alle 30 s;
///                             leer = abgemeldet
///
/// Sprachpaket:
///   Byte 0    1 = Sprache, 2 = Ende des Durchgangs (ohne Inhalt)
///   Byte 1    Betriebsart (0 = FM, 1 = AM, 2 = USB, 3 = LSB)
///   Byte 2-3  laufende Nummer, hoechstes Byte zuerst
///   Byte 4-5  je Station fester Wert (Bedeutung unbekannt, hat mit der
///             Antenne zu tun); wir senden den Wert der Web-App
///   Byte 6..  Opus, mono, 20 ms
class Cb2Packet {
  const Cb2Packet({
    required this.end,
    required this.modulation,
    required this.seq,
    required this.opus,
  });

  static const int headerLength = 6;
  static const int _voice = 1;
  static const int _end = 2;
  static const List<int> stationInfo = [0x01, 0x00];

  final bool end;
  final int modulation;
  final int seq;
  final Uint8List opus;

  static Cb2Packet? parse(Uint8List d) {
    if (d.length < headerLength || (d[0] != _voice && d[0] != _end)) {
      return null;
    }
    if (d[0] == _voice && d.length == headerLength) return null;
    return Cb2Packet(
      end: d[0] == _end,
      modulation: d[1],
      seq: d[2] << 8 | d[3],
      opus: Uint8List.sublistView(d, headerLength),
    );
  }

  Uint8List toBytes() => Uint8List.fromList([
    end ? _end : _voice,
    modulation & 0xFF,
    (seq >> 8) & 0xFF,
    seq & 0xFF,
    ...stationInfo,
    if (!end) ...opus,
  ]);
}

/// Anwesenheit einer Station
class Cb2Presence {
  const Cb2Presence({
    required this.channel,
    required this.name,
    required this.transmitting,
    this.position,
  });

  final int channel;

  /// leer, wenn die Station nur den Platzhalter "Station" sendet
  final String name;
  final bool transmitting;

  /// [Breite, Laenge], falls die Station sie sendet (nur Anzeige in Map User)
  final List<num>? position;

  static Cb2Presence? parse(Uint8List d) {
    try {
      final json = jsonDecode(utf8.decode(d));
      if (json is! Map) return null;
      final channel = (json['ch'] as num?)?.toInt();
      if (channel == null || channel < 1 || channel > 80) return null;
      final raw = json['name'];
      var name = raw is String ? raw.trim() : '';
      if (name.length > 40) name = name.substring(0, 40);
      if (name.toLowerCase() == 'station') name = '';
      final lat = json['lat'], lon = json['lon'];
      return Cb2Presence(
        channel: channel,
        name: name,
        transmitting: json['tx'] == true,
        position: lat is num && lon is num ? [lat, lon] : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Der Standort wird im fremden Netz bewusst nie gesendet.
  Uint8List toBytes() => utf8.encode(
    jsonEncode({
      'ch': channel,
      'name': name.isEmpty ? 'Station' : name,
      'lat': null,
      'lon': null,
      'tx': transmitting,
      'ant': -2,
      'cc': 'DE',
    }),
  );
}

class Cb2Topics {
  Cb2Topics._();

  static const String allVoice = 'chwi/a/+/+';
  static const String allPresence = 'chwi/p/+';

  static String voice(int channel, [String station = '+']) =>
      'chwi/a/$channel/$station';
  static String presence(String station) => 'chwi/p/$station';

  static (int, String)? parseVoice(String topic) {
    final parts = topic.split('/');
    if (parts.length != 4 || parts[0] != 'chwi' || parts[1] != 'a') return null;
    final channel = int.tryParse(parts[2]);
    if (channel == null || channel < 1 || channel > 80) return null;
    return (channel, parts[3]);
  }

  static String? parsePresence(String topic) {
    final parts = topic.split('/');
    return parts.length == 3 && parts[0] == 'chwi' && parts[1] == 'p'
        ? parts[2]
        : null;
  }
}

/// Stationen heissen dort nach einem langen Text, bei uns nach einer Zahl:
/// gleicher Text ergibt immer dieselbe Zahl (31 Bit, FNV-1a).
int cb2StationNumber(String station) {
  var hash = 0x811C9DC5;
  for (final unit in utf8.encode(station)) {
    hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF;
  }
  return hash & 0x7FFFFFFF;
}

String newCb2StationId() {
  final random = math.Random.secure();
  return List<String>.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}
