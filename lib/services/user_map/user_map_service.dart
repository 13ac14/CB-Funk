import 'dart:async';

import 'package:flutter/foundation.dart';

import '../moderation/moderation_service.dart';
import '../mqtt_service.dart';

/// Station auf der Karte "Map User"
class UserMapStation {
  const UserMapStation({
    required this.sid,
    required this.name,
    required this.channel,
    required this.talking,
    this.position,
    this.own = false,
  });

  final int sid;

  /// Rufzeichen/Name oder "Station", wenn keiner gesendet wird
  final String name;
  final int channel;
  final bool talking;
  final (double, double)? position;
  final bool own;

  String get label => '$name · Kanal $channel';
}

class _Entry {
  String name = '';
  int channel = 0;
  (double, double)? position;
  bool talking = false;
  DateTime seen = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime talkSeen = DateTime.fromMillisecondsSinceEpoch(0);
}

/// Stationen des gerade gewaehlten Netzes fuer die Karte "Map User". Liest nur
/// die Statusmeldungen mit, die ohnehin ankommen: keine eigene Verbindung, es
/// wird nichts gesendet.
class UserMapService extends ChangeNotifier {
  UserMapService(this.mqtt, {DateTime Function()? now})
    : _now = now ?? DateTime.now,
      _network = mqtt.network {
    _subscription = mqtt.ctlStream.listen(_onControl);
  }

  final MqttService mqtt;
  final DateTime Function() _now;
  late final StreamSubscription<Map<String, dynamic>> _subscription;
  final Map<int, _Entry> _entries = {};
  FunkNet _network;

  /// CB 1 meldet sich alle 8 s, CB 2 alle 30 s
  static const Duration offlineAfter = Duration(seconds: 75);

  /// Geht das Ende einer Sendung verloren, bleibt der Marker nicht rot
  static const Duration talkTimeout = Duration(seconds: 24);

  static (double, double)? validPosition(Object? lat, Object? lon) {
    if (lat is! num || lon is! num) return null;
    final a = lat.toDouble(), o = lon.toDouble();
    if (!a.isFinite || !o.isFinite || a.abs() > 90 || o.abs() > 180) {
      return null;
    }
    return a == 0 && o == 0 ? null : (a, o); // 0/0 = nicht gesetzt
  }

  void _onControl(Map<String, dynamic> message) {
    final changed = _prune();
    final sid = (message['sid'] as num?)?.toInt();
    final channel = (message['ch'] as num?)?.toInt();
    if (sid == null ||
        channel == null ||
        channel < 1 ||
        channel > 80 ||
        sid == mqtt.senderId) {
      if (changed) notifyListeners();
      return;
    }
    final fresh = !_entries.containsKey(sid);
    final e = _entries[sid] ??= _Entry();
    final before = (e.name, e.channel, e.position, e.talking);
    final now = _now();
    e
      ..seen = now
      ..channel = channel;
    final name = message['callsign'];
    if (name is String && name.trim().isNotEmpty) {
      final clean = name.trim();
      e.name = clean.length > 40 ? clean.substring(0, 40) : clean;
    }
    if (_network == FunkNet.cb2) {
      // Nur Anwesenheitsmeldungen enthalten "map" (null = kein Standort)
      if (message.containsKey('map')) {
        final map = message['map'];
        e.position = map is List && map.length == 2
            ? validPosition(map[0], map[1])
            : null;
      }
    } else if (message['loc'] == false) {
      e.position = null;
    } else {
      e.position = validPosition(message['lat'], message['lon']) ?? e.position;
    }
    final ptt = message['ptt'], tx = message['tx'];
    if (ptt is bool) {
      e.talking = ptt;
    } else if (tx is bool) {
      e.talking = tx;
    }
    if (e.talking) e.talkSeen = now;
    if (changed ||
        fresh ||
        before != (e.name, e.channel, e.position, e.talking)) {
      notifyListeners();
    }
  }

  /// true = es hat sich etwas geaendert
  bool _prune() {
    if (mqtt.network != _network) {
      _network = mqtt.network;
      final had = _entries.isNotEmpty;
      _entries.clear();
      return had;
    }
    final now = _now();
    final count = _entries.length;
    _entries.removeWhere((_, e) => now.difference(e.seen) > offlineAfter);
    var changed = count != _entries.length;
    for (final e in _entries.values) {
      if (e.talking && now.difference(e.talkSeen) > talkTimeout) {
        e.talking = false;
        changed = true;
      }
    }
    return changed;
  }

  /// Verschwundene Stationen entfernen (regelmaessig, solange die Karte offen
  /// ist)
  void refresh() {
    if (_prune()) notifyListeners();
  }

  /// Alle Stationen des aktiven Netzes, Sprechende zuletzt (liegen oben)
  List<UserMapStation> stations({
    required String ownName,
    required int ownChannel,
    required bool ownTalking,
  }) {
    _prune();
    if (mqtt.state != LinkState.online) return const [];
    (double, double)? ownPosition;
    for (final s in mqtt.mapStations) {
      if (s.senderId == mqtt.senderId) ownPosition = (s.latitude, s.longitude);
    }
    final call = ownName.trim().toUpperCase();
    final all = [
      for (final MapEntry(key: sid, value: e) in _entries.entries)
        // Eigenes Rufzeichen: Rest vom letzten Programmstart
        if (!(call.isNotEmpty && e.name.toUpperCase() == call) &&
            mqtt.moderation.levelOf(sid) != ModerationLevel.ban)
          UserMapStation(
            sid: sid,
            name: e.name.isEmpty ? 'Station' : e.name,
            channel: e.channel,
            talking: e.talking,
            position: e.position,
          ),
      UserMapStation(
        sid: mqtt.senderId,
        name: call.isEmpty ? 'Eigene Station' : call,
        channel: ownChannel,
        talking: ownTalking,
        position: ownPosition,
        own: true,
      ),
    ];
    return [...all.where((s) => !s.talking), ...all.where((s) => s.talking)];
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
