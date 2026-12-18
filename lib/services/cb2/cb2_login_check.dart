import 'package:mqtt_client/mqtt_client.dart';

import '../app_logger.dart';
import 'cb2_client.dart';
import 'cb2_settings.dart';

/// Meldet sich einmal kurz am Server an und gleich wieder ab, ohne etwas zu
/// abonnieren oder zu senden. Rueckgabe: Fehlertext oder null, wenn alles
/// stimmt.
Future<String?> checkCb2Login(Cb2Server server) async {
  final c = createCb2Client(server.url, attempts: 1);
  c.connectionMessage = MqttConnectMessage()
      .withClientIdentifier(c.clientIdentifier)
      .startClean();
  try {
    await c
        .connect(
          server.user.isEmpty ? null : server.user,
          server.user.isEmpty ? null : server.password,
        )
        .timeout(const Duration(seconds: 12));
  } catch (_) {
    // Grund steht im Verbindungsstatus
  }
  final status = c.connectionStatus;
  final ok = status?.state == MqttConnectionState.connected;
  final code = status?.returnCode;
  try {
    c.disconnect();
  } catch (_) {}
  if (ok) return null;
  AppLogger.warn('CB2', 'Probe-Anmeldung fehlgeschlagen', code ?? 'keine');
  return switch (code) {
    MqttConnectReturnCode.badUsernameOrPassword ||
    MqttConnectReturnCode.notAuthorized =>
      'Der Server lehnt Benutzer oder Passwort ab',
    MqttConnectReturnCode.identifierRejected ||
    MqttConnectReturnCode.unacceptedProtocolVersion ||
    MqttConnectReturnCode.brokerUnavailable =>
      'Der Server ist erreichbar, lehnt die Verbindung aber ab (${code!.name})',
    _ => 'Der Server ist unter dieser Adresse nicht erreichbar',
  };
}
