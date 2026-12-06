import 'dart:async';
import 'dart:io';

/// Sucht Meshtastic-Nodes im eigenen Heimnetz (nur auf Knopfdruck).
///
/// Prueft im /24-Netz der eigenen IPv4-Adressen, wo Port 4403 offen ist.
/// Die gerade verbundene Node wird ausgelassen: Sie nimmt nur einen Client
/// an, ein zusaetzliches Anklopfen kann ihren Datenstrom stoeren.
class MeshScanner {
  MeshScanner({
    Future<List<String>> Function()? localAddresses,
    Future<bool> Function(String host, int port, Duration timeout)? probe,
    this.port = 4403,
    this.timeout = const Duration(milliseconds: 400),
    this.parallel = 32,
  }) : _localAddresses = localAddresses ?? _privateIpv4Addresses,
       _probe = probe ?? _tcpProbe;

  final Future<List<String>> Function() _localAddresses;
  final Future<bool> Function(String host, int port, Duration timeout) _probe;
  final int port;
  final Duration timeout;
  final int parallel;

  /// Adressen, die geprueft wuerden (ohne eigene und [exclude])
  Future<List<String>> candidates({Set<String> exclude = const {}}) async {
    final own = await _localAddresses();
    final result = <String>[];
    final seen = <String>{};
    for (final address in own) {
      final parts = address.split('.');
      if (parts.length != 4) continue;
      final prefix = parts.take(3).join('.');
      if (!seen.add(prefix)) continue;
      for (var i = 1; i <= 254; i++) {
        final host = '$prefix.$i';
        if (own.contains(host) || exclude.contains(host)) continue;
        result.add(host);
      }
    }
    return result;
  }

  /// Fuehrt den Scan aus. [onProgress] erhaelt (geprueft, gesamt).
  Future<List<String>> scan({
    Set<String> exclude = const {},
    void Function(int done, int total)? onProgress,
  }) async {
    final hosts = await candidates(exclude: exclude);
    final found = <String>[];
    var done = 0;
    for (var i = 0; i < hosts.length; i += parallel) {
      final batch = hosts.sublist(i, (i + parallel).clamp(0, hosts.length));
      final results = await Future.wait(
        batch.map((h) => _probe(h, port, timeout).catchError((_) => false)),
      );
      for (var j = 0; j < batch.length; j++) {
        if (results[j]) found.add(batch[j]);
      }
      done += batch.length;
      onProgress?.call(done, hosts.length);
    }
    return found;
  }

  static Future<bool> _tcpProbe(String host, int port, Duration timeout) async {
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Private IPv4-Adressen dieses PCs (keine Loopback-/APIPA-Adressen)
  static Future<List<String>> _privateIpv4Addresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return [
      for (final i in interfaces)
        for (final a in i.addresses)
          if (isPrivateIpv4(a.address)) a.address,
    ];
  }

  static bool isPrivateIpv4(String address) {
    final p = address.split('.').map(int.tryParse).toList();
    if (p.length != 4 || p.any((x) => x == null)) return false;
    final a = p[0]!, b = p[1]!;
    return a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }
}
