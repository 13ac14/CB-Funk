import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import '../../config/app_config.dart';
import '../../config/cb2_config.dart';
import '../app_logger.dart';
import '../moderation/moderation_service.dart';
import 'cb2_config_message.dart';
import 'cb2_settings.dart';

class Cb2ConfigException implements Exception {
  const Cb2ConfigException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Serverdaten fuer CB 2 auf diesem PC. Es gilt:
/// 1. eigene Daten eines Admins nur fuer diesen PC ([Cb2Settings]), bis
/// 2. der Admin neuere fuer alle veroeffentlicht. Diese kommen ueber CB 1 und
///    bleiben (verschluesselt) gespeichert, also auch ohne CB 1 nutzbar.
///
/// Der Broker ist offen: Geloeschtes, Gefaelschtes oder Veraltetes aendert
/// nichts, und PCs mit Admin-Schluessel stellen die letzte gueltige Nachricht
/// wieder ein (wie bei der Sperrliste).
class Cb2ConfigStore {
  Cb2ConfigStore(
    this.moderation, {
    this.topic = '${AppConfig.topicPrefix}/cb2/config',
    this.key = Cb2Config.key,
    this.syncDelay = const Duration(seconds: 5),
    this.restoreInterval = const Duration(seconds: 30),
  });

  static const String _prefsKey = 'cb2Published';

  final ModerationService moderation;
  final String topic;
  final String key;

  /// So lange nach dem Verbinden wird auf die Nachricht des Brokers gewartet
  final Duration syncDelay;

  /// Mindestabstand zwischen zwei Wiederherstellungen
  final Duration restoreInterval;

  /// Sendet gespeichert an den Broker von CB 1; false = keine Verbindung
  bool Function(Uint8List message)? publisher;

  /// Enthaelt diese Programmversion CB 2 ueberhaupt?
  late final bool available =
      moderation.available && Cb2ConfigMessage.validKey(key);

  Cb2Server? _published;
  Uint8List? _sealed;
  int _rev = 0;

  bool _synced = false;
  bool _brokerCurrent = false;
  bool _disposed = false;
  Timer? _timer;
  DateTime? _lastRestore;
  Future<void>? _loading;
  final StreamController<void> _changes = StreamController<void>.broadcast();

  bool get hasPublished => _published != null;

  /// Meldet neue oder bestaetigte Serverdaten vom Broker
  Stream<void> get changes => _changes.stream;

  // ------------------------------------------------------------- Speicher

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    if (!available) return;
    try {
      final p = await SharedPreferences.getInstance();
      final stored = p.getString(_prefsKey) ?? '';
      if (stored.isNotEmpty) _accept(base64.decode(stored), save: false);
    } catch (e) {
      AppLogger.warn('CB2', 'Gespeicherte Serverdaten nicht lesbar', e);
    }
  }

  /// true = gueltig und neuer als bisher
  bool _accept(Uint8List bytes, {bool save = true}) {
    final message = Cb2ConfigMessage.open(
      bytes,
      moderation.publicKey,
      newerThan: _rev,
    );
    if (message == null) return false;
    _rev = message.rev;
    _sealed = bytes;
    final server = message.decrypt(key);
    if (server == null) {
      AppLogger.warn('CB2', 'Serverdaten passen nicht zu dieser Version');
    } else {
      _published = server;
    }
    if (save) {
      AppLogger.info('CB2', 'Neue Serverdaten übernommen (${message.rev})');
      unawaited(_save(bytes));
    }
    return true;
  }

  Future<void> _save(Uint8List bytes) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_prefsKey, base64.encode(bytes));
    } catch (e) {
      AppLogger.warn('CB2', 'Serverdaten nicht gespeichert', e);
    }
  }

  // ------------------------------------------------------------- Abfragen

  /// Die gerade geltenden Serverdaten (leer, wenn es keine gibt)
  Future<Cb2Server> current() async {
    await load();
    return await Cb2Settings.load(_rev) ?? _published ?? Cb2Server.empty;
  }

  /// Gelten auf diesem PC eigene Daten?
  Future<bool> get overridden async {
    await load();
    return await Cb2Settings.load(_rev) != null;
  }

  Future<bool> saveOverride(Cb2Server server) async {
    await load();
    return Cb2Settings.save(server, _rev);
  }

  /// Direkt nach dem Verbinden kurz auf die Nachricht des Brokers warten,
  /// damit auch gerade geaenderte Daten sofort gelten.
  Future<void> settle() async {
    await load();
    if (!available || _synced || _disposed) return;
    final wait = _published == null
        ? const Duration(seconds: 4)
        : const Duration(milliseconds: 1500);
    await _changes.stream.first
        .timeout(wait, onTimeout: () {})
        .catchError((_) {});
  }

  /// Hinweis fuer den Nutzer, wenn [current] nichts liefert
  String get missingText => available
      ? 'Die Serverdaten für CB 2 sind noch nicht angekommen. Bitte auf CB 1 '
            'online gehen und gleich noch einmal CB 2 wählen.'
      : 'In dieser Programmversion fehlt der Schlüssel für die Serverdaten '
            'von CB 2.';

  // --------------------------------------------------------------- Broker

  void onConnected() {
    if (!available) return;
    _synced = false;
    _brokerCurrent = false;
    _timer?.cancel();
    _timer = Timer(syncDelay, () {
      _markSynced();
      _restore();
    });
  }

  void onDisconnected() {
    _synced = false;
    _timer?.cancel();
    _timer = null;
  }

  void _markSynced() {
    _synced = true;
    if (!_disposed) _changes.add(null);
  }

  /// Nachricht vom Broker (leer = geloescht oder ungueltig)
  Future<void> onMessage(Uint8List bytes) async {
    // Erst das Gespeicherte, sonst wuerde Altes als neu gelten
    await load();
    if (!available || _disposed) return;
    if (sameBytes(_sealed, bytes) || _accept(bytes)) {
      _brokerCurrent = true;
      _markSynced();
      return;
    }
    _brokerCurrent = false;
    if (_synced) _scheduleRestore();
  }

  void _scheduleRestore() {
    if (!moderation.hasAdminKey || _sealed == null) return;
    if (_timer?.isActive ?? false) return;
    final last = _lastRestore;
    final earliest = last == null
        ? Duration.zero
        : restoreInterval - DateTime.now().difference(last);
    // Zufall, damit nicht alle Admin-PCs gleichzeitig senden
    final jitter = Duration(
      milliseconds: Random().nextInt(syncDelay.inMilliseconds + 1),
    );
    _timer = Timer(
      (earliest.isNegative ? Duration.zero : earliest) + jitter,
      _restore,
    );
  }

  void _restore() {
    final sealed = _sealed;
    if (_disposed || _brokerCurrent || sealed == null) return;
    if (!moderation.hasAdminKey) return;
    _lastRestore = DateTime.now();
    if (publisher?.call(sealed) ?? false) {
      AppLogger.info('CB2', 'Serverdaten am Broker wiederhergestellt');
    }
  }

  // ---------------------------------------------------------------- Admin

  /// Veroeffentlicht [server] fuer alle. Gilt erst als erledigt, wenn die
  /// Nachricht vom Broker zurueckkommt.
  Future<void> publish(
    Cb2Server server, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (!available) throw Cb2ConfigException(missingText);
    await load();
    final rev = max(DateTime.now().millisecondsSinceEpoch, _rev + 1);
    final sealed = Cb2ConfigMessage.seal(
      server: server,
      rev: rev,
      key: key,
      sign: moderation.signAsAdmin,
    );
    final confirmed = _changes.stream
        .firstWhere((_) => _brokerCurrent && sameBytes(_sealed, sealed))
        .timeout(timeout);
    if (!(publisher?.call(sealed) ?? false)) {
      confirmed.ignore();
      throw const Cb2ConfigException(
        'Dafür muss CB 1 verbunden sein. Bitte auf CB 1 umschalten und noch '
        'einmal versuchen.',
      );
    }
    try {
      await confirmed;
    } catch (_) {
      throw const Cb2ConfigException(
        'CB 1 hat die Daten nicht bestätigt. Bitte noch einmal versuchen.',
      );
    }
    // Was fuer alle gilt, gilt jetzt auch hier
    await Cb2Settings.reset();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    publisher = null;
    unawaited(_changes.close());
  }
}
