import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../config/moderation_config.dart';
import '../app_logger.dart';
import 'admin_key.dart';
import 'moderation_list.dart';

export 'admin_key.dart' show AdminKey, AdminKeyException;
export 'moderation_list.dart';

class _Identity {
  String uid = '';
  String call = '';
  bool gateway = false;
  DateTime seen = DateTime.fromMillisecondsSinceEpoch(0);
}

/// Moderation im Funknetz:
/// - Sperrliste der Admins (unterschrieben, liegt gespeichert auf dem Broker)
/// - eigene, nur lokale Liste ignorierter Stationen
/// - Admin-Freischaltung (Schluessel + Passwort) auf diesem PC
///
/// Der Broker ist offen: Jeder koennte die gespeicherte Nachricht loeschen
/// oder ersetzen. Deshalb gilt immer die letzte gueltige Liste, auch nach
/// einem Neustart, und PCs mit Admin-Schluessel stellen sie wieder ein.
class ModerationService extends ChangeNotifier {
  ModerationService({
    this.publicKey = ModerationConfig.publicKey,
    DateTime Function()? now,
    this.syncDelay = const Duration(seconds: 5),
    this.restoreInterval = const Duration(seconds: 30),
  }) : _now = now ?? DateTime.now;

  static const String _uidKey = 'modUid';
  static const String _listKey = 'modList';
  static const String _ignoredKey = 'modIgnored';
  static const String _adminKeyKey = 'modAdminKey';
  static final RegExp _uidPattern = RegExp(r'^[0-9a-f]{16}$');

  final String publicKey;
  final DateTime Function() _now;

  /// So lange nach dem Verbinden wird auf die Liste des Brokers gewartet
  final Duration syncDelay;

  /// Mindestabstand zwischen zwei Wiederherstellungen
  final Duration restoreInterval;

  /// Ist in dieser Programmversion ein Admin-Schluessel hinterlegt?
  bool get available => publicKey.isNotEmpty;

  /// Feste Zufalls-ID dieser Installation (leer, bis [load] fertig ist)
  String uid = '';

  ModerationList _list = const ModerationList();
  Uint8List? _sealed;

  /// Sendet die Liste gespeichert an den Broker; false = keine Verbindung
  bool Function(Uint8List message)? publisher;

  final Map<int, _Identity> _stations = <int, _Identity>{};
  final Set<String> _ignored = <String>{};
  String _ownCall = '';
  int _ownSid = -1;

  Timer? _expiryTimer;
  Timer? _restoreTimer;
  DateTime? _lastRestore;
  bool _synced = false;
  bool _brokerCurrent = false;
  bool _disposed = false;

  // ------------------------------------------------------------- Speicher

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final storedUid = p.getString(_uidKey) ?? '';
      if (_uidPattern.hasMatch(storedUid)) {
        uid = storedUid;
      } else {
        uid = _newUid();
        await p.setString(_uidKey, uid);
      }
      _ignored.addAll(p.getStringList(_ignoredKey) ?? const <String>[]);
      _adminKeyText = p.getString(_adminKeyKey) ?? '';
      final stored = p.getString(_listKey);
      if (stored != null && stored.isNotEmpty) {
        final bytes = base64.decode(stored);
        final list = ModerationList.open(
          bytes,
          publicKey,
          newerThan: _list.rev,
        );
        if (list != null) _accept(list, bytes, save: false);
      }
    } catch (e) {
      AppLogger.warn('MODERATION', 'Einstellungen nicht lesbar', e);
      if (uid.isEmpty) uid = _newUid();
    }
    _notify();
  }

  static String _newUid() {
    final random = Random.secure();
    return List<String>.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  void _persist(Future<bool> Function(SharedPreferences p) write) {
    unawaited(
      SharedPreferences.getInstance().then(write).catchError((Object e) {
        AppLogger.warn('MODERATION', 'Speichern fehlgeschlagen', e);
        return false;
      }),
    );
  }

  // ------------------------------------------------------------ Stationen

  /// Eigene Kennung (Rufzeichen und Kennung dieses Programmstarts)
  void setOwn({required String call, required int sid}) {
    final next = call.trim().toUpperCase();
    if (next == _ownCall && sid == _ownSid) return;
    _ownCall = next;
    _ownSid = sid;
    if (_list.entries.isNotEmpty) _notify();
  }

  /// Merkt sich zu jeder Kennung feste ID und Rufzeichen
  void observe(Map<String, dynamic> message) {
    final sid = (message['sid'] as num?)?.toInt();
    if (sid == null) return;
    final station = _stations[sid] ??= _Identity();
    final now = _now();
    station.seen = now;
    final id = message['uid'];
    if (id is String && _uidPattern.hasMatch(id)) station.uid = id;
    final call = message['callsign'];
    if (call is String && call.trim().isNotEmpty && call.length <= 40) {
      station.call = call.trim().toUpperCase();
    }
    if (_stations.length > 1000) {
      _stations.removeWhere(
        (_, s) => now.difference(s.seen) > const Duration(minutes: 5),
      );
    }
  }

  /// Station hat mit Gateway-Kennung gesendet
  void noteGateway(int sid) => _stations[sid]?.gateway = true;
  bool isGateway(int sid) => _stations[sid]?.gateway ?? false;

  /// Aeltere Programme senden keine feste ID
  bool hasFixedId(int sid) => _stations[sid]?.uid.isNotEmpty ?? false;

  // ------------------------------------------------------------ Sperrliste

  /// Gueltige Eintraege (abgelaufene zaehlen nicht)
  List<ModerationEntry> get entries {
    final now = _now();
    return _list.entries.where((e) => e.activeAt(now)).toList();
  }

  ModerationEntry? _find(String uid, String call, int sid) {
    if (_list.entries.isEmpty) return null;
    final now = _now();
    ModerationEntry? found;
    for (final e in _list.entries) {
      if (!e.activeAt(now) || !e.matches(uid: uid, call: call, sid: sid)) {
        continue;
      }
      if (found == null || e.level.index > found.level.index) found = e;
    }
    return found;
  }

  ModerationEntry? entryFor(int sid) {
    if (sid == _ownSid) return ownEntry;
    final s = _stations[sid];
    return _find(s?.uid ?? '', s?.call ?? '', sid);
  }

  ModerationLevel levelOf(int sid) =>
      entryFor(sid)?.level ?? ModerationLevel.none;

  ModerationEntry? get ownEntry => _find(uid, _ownCall, _ownSid);
  ModerationLevel get ownLevel => ownEntry?.level ?? ModerationLevel.none;
  bool get mayTransmit => ownLevel == ModerationLevel.none;
  bool get banned => ownLevel == ModerationLevel.ban;

  /// Hinweis fuer den Betroffenen oder null
  String? get ownNotice {
    final entry = ownEntry;
    if (entry == null) return null;
    final end = entry.until == null ? '' : ' (${untilText(entry.until)})';
    return entry.level == ModerationLevel.ban
        ? 'Zugang gesperrt$end – bitte an einen Admin wenden'
        : 'Mikrofon vom Admin gesperrt$end – du kannst weiter zuhören';
  }

  /// "dauerhaft" oder "bis 10.12.2026 18:30"
  static String untilText(int? until) {
    if (until == null) return 'dauerhaft';
    final t = DateTime.fromMillisecondsSinceEpoch(until);
    String two(int v) => v.toString().padLeft(2, '0');
    return 'bis ${two(t.day)}.${two(t.month)}.${t.year} '
        '${two(t.hour)}:${two(t.minute)}';
  }

  void _accept(ModerationList list, Uint8List sealed, {bool save = true}) {
    _list = list;
    _sealed = sealed;
    if (save) _persist((p) => p.setString(_listKey, base64.encode(sealed)));
    AppLogger.info(
      'MODERATION',
      'Sperrliste ${list.rev} übernommen (${list.entries.length} Einträge)',
    );
    _scheduleExpiry();
  }

  /// Zeitlich begrenzte Sperren enden von selbst
  void _scheduleExpiry() {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final now = _now().millisecondsSinceEpoch;
    int? next;
    for (final e in _list.entries) {
      final until = e.until;
      if (until == null || until <= now) continue;
      if (next == null || until < next) next = until;
    }
    if (next == null || _disposed) return;
    final wait = Duration(
      milliseconds: min(
        next - now + 50,
        const Duration(hours: 6).inMilliseconds,
      ),
    );
    _expiryTimer = Timer(wait, () {
      _scheduleExpiry();
      _notify();
    });
  }

  // --------------------------------------------------------------- Broker

  /// Broker-Verbindung steht: Die gespeicherte Liste kommt gleich, falls
  /// es eine gibt
  void onConnected() {
    _synced = false;
    _brokerCurrent = false;
    _restoreTimer?.cancel();
    _restoreTimer = Timer(syncDelay, () {
      _synced = true;
      _restore();
      _notify();
    });
  }

  void onDisconnected() {
    _synced = false;
    _restoreTimer?.cancel();
    _restoreTimer = null;
  }

  /// Nachricht auf dem Listen-Thema (leer = jemand hat sie geloescht)
  void onMessage(Uint8List bytes) {
    final known = _sealed;
    if (known != null && listEquals(known, bytes)) {
      _brokerCurrent = true;
      _synced = true;
      return;
    }
    final list = ModerationList.open(bytes, publicKey, newerThan: _list.rev);
    if (list == null) {
      // Geloescht, gefaelscht oder veraltet: bisherige Liste gilt weiter
      _brokerCurrent = false;
      if (_synced) _scheduleRestore();
      return;
    }
    _brokerCurrent = true;
    _synced = true;
    _accept(list, bytes);
    _notify();
  }

  void _scheduleRestore() {
    if (_adminKeyText.isEmpty || _sealed == null) return;
    if (_restoreTimer?.isActive ?? false) return;
    final last = _lastRestore;
    final earliest = last == null
        ? Duration.zero
        : restoreInterval - _now().difference(last);
    // Zufall, damit nicht alle Admin-PCs gleichzeitig senden
    final jitter = Duration(
      milliseconds: Random().nextInt(syncDelay.inMilliseconds + 1),
    );
    _restoreTimer = Timer(
      (earliest.isNegative ? Duration.zero : earliest) + jitter,
      _restore,
    );
  }

  /// PCs mit Admin-Schluessel stellen die letzte gueltige Liste wieder ein.
  /// Dafuer ist kein Passwort noetig, sie ist ja bereits unterschrieben.
  void _restore() {
    final sealed = _sealed;
    if (_disposed || _brokerCurrent || sealed == null) return;
    if (_adminKeyText.isEmpty) return;
    _lastRestore = _now();
    if (publisher?.call(sealed) ?? false) {
      AppLogger.info('MODERATION', 'Sperrliste am Broker wiederhergestellt');
    }
  }

  // ---------------------------------------------------------------- Admin

  String _adminKeyText = '';
  AdminKey? _admin;

  /// Admin-Schluessel auf diesem PC vorhanden / gerade freigeschaltet
  bool get hasAdminKey => _adminKeyText.isNotEmpty;
  bool get isAdmin => _admin != null;

  /// Verschluesselter Admin-Schluessel zum Aufbewahren
  String get adminKeyText => _adminKeyText;

  /// Schaltet frei. [keyText] nur beim ersten Mal auf diesem PC.
  Future<void> unlock(String password, {String? keyText}) async {
    if (!available) {
      throw const AdminKeyException(
        'In dieser Programmversion ist kein Admin-Schlüssel hinterlegt',
      );
    }
    final text = (keyText ?? _adminKeyText).replaceAll(RegExp(r'\s'), '');
    final key = await _decrypt(text, password);
    if (key.publicKey != publicKey) {
      throw const AdminKeyException(
        'Dieser Admin-Schlüssel gehört nicht zu dieser Programmversion',
      );
    }
    if (_disposed) return;
    _admin = key;
    if (text != _adminKeyText) {
      _adminKeyText = text;
      _persist((p) => p.setString(_adminKeyKey, text));
    }
    AppLogger.info('MODERATION', 'Admin-Bereich freigeschaltet');
    if (_synced && !_brokerCurrent) _scheduleRestore();
    _notify();
  }

  static Future<AdminKey> _decrypt(String text, String password) =>
      Isolate.run(() => AdminKey.decrypt(text, password));

  void lock() {
    if (_admin == null) return;
    _admin = null;
    _notify();
  }

  /// Entfernt den Admin-Schluessel von diesem PC
  void forgetAdminKey() {
    _admin = null;
    _adminKeyText = '';
    _persist((p) => p.remove(_adminKeyKey));
    _notify();
  }

  /// Neues Passwort fuer den Schluessel auf diesem PC. Andere Kopien
  /// behalten ihr bisheriges Passwort.
  Future<void> changePassword(String current, String next) async {
    final problem = AdminKey.passwordProblem(next);
    if (problem != null) throw AdminKeyException(problem);
    final key = await _decrypt(_adminKeyText, current);
    final text = await _encrypt(key, next);
    if (_disposed) return;
    _adminKeyText = text;
    _persist((p) => p.setString(_adminKeyKey, text));
    _notify();
  }

  static Future<String> _encrypt(AdminKey key, String password) =>
      Isolate.run(() => key.encrypt(password));

  /// Unterschrift fuer andere Admin-Nachrichten (Serverdaten fuer CB 2)
  String signAsAdmin(Uint8List data) {
    final key = _admin;
    if (key == null) throw StateError('Admin-Bereich ist nicht freigeschaltet');
    return key.sign(data);
  }

  /// Sperrt die Station [sid]; [duration] null = dauerhaft
  void restrict(int sid, ModerationLevel level, {Duration? duration}) {
    if (level == ModerationLevel.none || sid == _ownSid) return;
    final s = _stations[sid];
    final now = _now();
    final entry = ModerationEntry(
      uid: s?.uid ?? '',
      call: s?.call ?? '',
      sid: sid,
      level: level,
      until: duration == null ? null : now.add(duration).millisecondsSinceEpoch,
      by: _ownCall,
      at: now.millisecondsSinceEpoch,
    );
    // Auch andere Eintraege ersetzen, die dieselbe Station treffen
    _change(
      (entries) => [
        for (final e in entries)
          if (!e.sameTarget(entry) &&
              !e.matches(uid: entry.uid, call: entry.call, sid: sid))
            e,
        entry,
      ],
    );
  }

  /// Hebt alle Eintraege fuer die Station [sid] auf
  void releaseStation(int sid) {
    final s = _stations[sid];
    _change(
      (entries) => [
        for (final e in entries)
          if (!e.matches(uid: s?.uid ?? '', call: s?.call ?? '', sid: sid)) e,
      ],
    );
  }

  void release(ModerationEntry entry) => _change(
    (entries) => [
      for (final e in entries)
        if (!e.sameTarget(entry)) e,
    ],
  );

  void _change(
    List<ModerationEntry> Function(List<ModerationEntry> current) edit,
  ) {
    final key = _admin;
    if (key == null) throw StateError('Admin-Bereich ist nicht freigeschaltet');
    if (!_synced) {
      throw StateError(
        'Sperrliste wird noch geladen oder keine Verbindung – '
        'bitte gleich noch einmal versuchen',
      );
    }
    final next = ModerationList(
      rev: max(_now().millisecondsSinceEpoch, _list.rev + 1),
      entries: List<ModerationEntry>.unmodifiable(edit(entries)),
    );
    final sealed = next.seal(key);
    if (!(publisher?.call(sealed) ?? false)) {
      throw StateError('Keine Verbindung zum Funknetz');
    }
    _accept(next, sealed);
    _notify();
  }

  // ------------------------------------------------------------ Ignorieren

  /// Nur lokal: Sprache dieser Station nicht wiedergeben
  bool isIgnored(int sid) {
    if (_ignored.isEmpty || sid == _ownSid) return false;
    return _ignoreKeys(sid).any(_ignored.contains);
  }

  List<String> _ignoreKeys(int sid) {
    final s = _stations[sid];
    return [
      if (s != null && s.uid.isNotEmpty) 'u:${s.uid}',
      if (s != null && s.call.isNotEmpty) 'c:${s.call}',
      's:$sid',
    ];
  }

  void setIgnored(int sid, bool ignored) {
    final keys = _ignoreKeys(sid);
    if (ignored) {
      _ignored.add(keys.first);
    } else {
      _ignored.removeAll(keys);
    }
    // "s:" gilt nur fuer diesen Programmstart der Gegenstelle
    final stored = _ignored.where((k) => !k.startsWith('s:')).toList();
    _persist((p) => p.setStringList(_ignoredKey, stored));
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _expiryTimer?.cancel();
    _restoreTimer?.cancel();
    _admin = null;
    super.dispose();
  }
}
