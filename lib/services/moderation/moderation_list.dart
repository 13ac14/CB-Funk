import 'dart:convert';
import 'dart:typed_data';

import 'admin_key.dart';

/// none = frei, mute = darf nicht senden, ban = komplett gesperrt
enum ModerationLevel { none, mute, ban }

/// Ein Eintrag der Sperrliste. Genau ein Merkmal gilt, in dieser Reihenfolge:
/// [uid] (feste ID der Installation), [call] (Rufzeichen, nur fuer Programme
/// ohne feste ID) oder [sid] (gilt nur bis zum Neustart des Programms).
class ModerationEntry {
  const ModerationEntry({
    this.uid = '',
    this.call = '',
    this.sid,
    required this.level,
    this.until,
    this.by = '',
    required this.at,
  });

  final String uid;
  final String call;
  final int? sid;
  final ModerationLevel level;

  /// Ende der Sperre (ms seit 1970) oder null = dauerhaft
  final int? until;

  /// Rufzeichen des Admins und Zeitpunkt, nur zur Anzeige
  final String by;
  final int at;

  bool activeAt(DateTime now) =>
      until == null || now.millisecondsSinceEpoch < until!;

  /// Anzeigename
  String get label => call.isNotEmpty
      ? call
      : sid != null
      ? 'Station ${sid!.toRadixString(16).toUpperCase()}'
      : 'ID ${uid.length > 8 ? uid.substring(0, 8) : uid}';

  /// Trifft der Eintrag auf diese Station zu?
  bool matches({required String uid, required String call, required int sid}) {
    if (this.uid.isNotEmpty) {
      if (uid.isNotEmpty) return uid == this.uid;
      // Gesperrte Station mit aelterem Programm (sendet keine feste ID)
      return call.isNotEmpty && call == this.call;
    }
    if (this.call.isNotEmpty) return call == this.call;
    return this.sid != null && this.sid == sid;
  }

  /// Gleiche Station gemeint (zum Ersetzen/Entfernen)
  bool sameTarget(ModerationEntry other) => uid.isNotEmpty
      ? uid == other.uid
      : call.isNotEmpty
      ? other.uid.isEmpty && call == other.call
      : other.uid.isEmpty && other.call.isEmpty && sid == other.sid;

  Map<String, Object?> toJson() => {
    if (uid.isNotEmpty) 'uid': uid,
    if (call.isNotEmpty) 'call': call,
    if (uid.isEmpty && call.isEmpty) 'sid': sid,
    'level': level.name,
    if (until != null) 'until': until,
    if (by.isNotEmpty) 'by': by,
    'at': at,
  };

  static ModerationEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final level = switch (json['level']) {
      'mute' => ModerationLevel.mute,
      'ban' => ModerationLevel.ban,
      _ => null,
    };
    final uid = json['uid'];
    final call = json['call'];
    final sid = json['sid'];
    final until = json['until'];
    if (level == null || (uid is! String && call is! String && sid is! int)) {
      return null;
    }
    return ModerationEntry(
      uid: uid is String ? uid : '',
      call: call is String ? call.trim().toUpperCase() : '',
      sid: sid is int ? sid : null,
      level: level,
      until: until is int ? until : null,
      by: json['by'] is String ? json['by'] as String : '',
      at: json['at'] is int ? json['at'] as int : 0,
    );
  }
}

/// Komplette Sperrliste mit laufender Nummer [rev] (Zeitstempel in ms, immer
/// steigend). Uebertragen wird sie unterschrieben:
/// {"v":1,"data":"<Base64 des JSON>","sig":"<Base64>"}
class ModerationList {
  const ModerationList({this.rev = 0, this.entries = const []});

  final int rev;
  final List<ModerationEntry> entries;

  static const int maxBytes = 256 * 1024;

  /// Unterschriebene Nachricht fuer den Broker
  Uint8List seal(AdminKey key) {
    final data = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'rev': rev,
          'entries': [for (final e in entries) e.toJson()],
        }),
      ),
    );
    return Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'v': 1,
          'data': base64.encode(data),
          'sig': key.sign(data),
        }),
      ),
    );
  }

  /// Prueft Unterschrift und Aufbau; null = ungueltig. Listen, die nicht
  /// neuer als [newerThan] sind, werden ohne teure Pruefung verworfen.
  static ModerationList? open(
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
      final inner = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
      final rev = inner['rev'] as int;
      if (rev <= newerThan) return null;
      if (!AdminKey.verify(publicKey, data, outer['sig'] as String)) {
        return null;
      }
      return ModerationList(
        rev: rev,
        entries: List<ModerationEntry>.unmodifiable(
          (inner['entries'] as List<dynamic>)
              .map(ModerationEntry.fromJson)
              .whereType<ModerationEntry>(),
        ),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Vorpruefung im Netzwerk-Isolate: Eine Unterschrift zu pruefen dauert
/// einige 10 ms. Damit eine Flut gefaelschter Listen nicht den Ton stoert,
/// kommt nur Gueltiges durch, und es wird nur begrenzt oft geprueft.
class ModerationGate {
  ModerationGate(this.publicKey, {this.perSecond = 5, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final String publicKey;
  final int perSecond;
  final DateTime Function() _now;

  Uint8List? _good;
  int _rev = 0;
  int _checks = 0;
  DateTime _window = DateTime.fromMillisecondsSinceEpoch(0);

  /// Die gueltige Liste, leer = geloescht/ungueltig/veraltet,
  /// null = zu viele Nachrichten, nicht geprueft
  Uint8List? check(Uint8List bytes) {
    final good = _good;
    if (good != null && _same(good, bytes)) return bytes;
    if (bytes.isEmpty) return bytes;
    final now = _now();
    if (now.difference(_window).inMilliseconds.abs() >= 1000) {
      _window = now;
      _checks = 0;
    }
    if (++_checks > perSecond) return null;
    final list = ModerationList.open(bytes, publicKey, newerThan: _rev);
    if (list == null) return Uint8List(0);
    _good = bytes;
    _rev = list.rev;
    return bytes;
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
