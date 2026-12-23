import 'dart:math' as math;

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import '../extra_trusted_roots.dart';

/// MQTT-Verbindung zum CB-2-Server. Funkbetrieb und Probe-Anmeldung nutzen
/// beide diese Einstellungen, damit die Probe genau das prueft, was spaeter
/// auch laeuft.
MqttServerClient createCb2Client(String url, {int attempts = 3}) {
  // Android 7.0: Let's-Encrypt-Wurzel fehlt im System (nur Android)
  ExtraTrustedRoots.ensure();
  final uri = Uri.parse(url);
  final id = math.Random.secure().nextInt(0x7FFFFFFF).toRadixString(16);
  return MqttServerClient.withPort(
      url,
      'cbfunk_$id',
      uri.hasPort ? uri.port : (uri.scheme == 'wss' ? 443 : 80),
      maxConnectionAttempts: attempts,
    )
    ..useWebSocket = true
    ..websocketProtocols = MqttClientConstants.protocolsSingleDefault
    // Pflicht: Ohne Lebenszeichen-Intervall (0) weist der Server die
    // Anmeldung mit "Kennung abgelehnt" zurueck
    ..keepAlivePeriod = 20
    ..logging(on: false)
    ..setProtocolV311();
}
