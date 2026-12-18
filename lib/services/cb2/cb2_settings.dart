import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../platform/win_secret.dart';
import '../app_logger.dart';

/// Zugangsdaten des Servers fuer CB 2
class Cb2Server {
  const Cb2Server({
    required this.url,
    required this.user,
    required this.password,
  });

  final String url;
  final String user;
  final String password;

  static const Cb2Server empty = Cb2Server(url: '', user: '', password: '');

  bool get complete => urlProblem(url) == null;

  /// Verstaendliche Meldung oder null, wenn die Adresse brauchbar ist
  static String? urlProblem(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'wss' && uri.scheme != 'ws') ||
        uri.host.isEmpty) {
      return 'Die Adresse muss mit wss:// beginnen, z. B. wss://server.de/mqtt';
    }
    return null;
  }

  Map<String, String> toJson() => {
    'url': url.trim(),
    'user': user.trim(),
    'password': password,
  };

  static Cb2Server fromJson(Map<dynamic, dynamic> json) => Cb2Server(
    url: json['url'] as String? ?? '',
    user: json['user'] as String? ?? '',
    password: json['password'] as String? ?? '',
  );

  @override
  bool operator ==(Object other) =>
      other is Cb2Server &&
      other.url == url &&
      other.user == user &&
      other.password == password;

  @override
  int get hashCode => Object.hash(url, user, password);
}

/// Eigene Serverdaten eines Admins nur fuer diesen PC (Notfall). Mit dem
/// Windows-Konto verschluesselt. Sie verfallen, sobald neuere Daten fuer alle
/// veroeffentlicht werden (basis = Stand der Veroeffentlichung beim Speichern).
class Cb2Settings {
  Cb2Settings._();

  static const String _key = 'cb2Override';

  /// Version 1.4.41 (Test) hatte hier die von Hand eingetragenen Daten
  static const String _oldKey = 'cb2Server';

  /// null = auf diesem PC gelten keine eigenen Daten
  static Future<Cb2Server?> load(int published) async {
    try {
      final p = await SharedPreferences.getInstance();
      if (p.containsKey(_oldKey)) await p.remove(_oldKey);
      final stored = WinSecret.unprotect(p.getString(_key) ?? '');
      if (stored.isEmpty) return null;
      final json = jsonDecode(stored) as Map;
      // Bis 1.4.43 stand hier keine Zahl: ebenfalls verfallen
      if (json['basis'] != published) {
        await p.remove(_key);
        return null;
      }
      return Cb2Server.fromJson(json);
    } catch (e) {
      AppLogger.warn('CB2', 'Zugangsdaten nicht lesbar', e.runtimeType);
      return null;
    }
  }

  /// false = konnte nicht sicher gespeichert werden
  static Future<bool> save(Cb2Server server, int published) async {
    final secret = WinSecret.protect(
      jsonEncode({...server.toJson(), 'basis': published}),
    );
    if (secret == null) return false;
    final p = await SharedPreferences.getInstance();
    return p.setString(_key, secret);
  }

  static Future<void> reset() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_key);
  }
}
