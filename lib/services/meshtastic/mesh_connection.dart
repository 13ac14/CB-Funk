import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'mesh_proto.dart';

/// Warum eine Verbindung nicht zustande kam
enum MeshFailure {
  /// Kein Rechner unter der Adresse erreichbar
  unreachable,

  /// Node antwortet, laesst aber keine (weitere) Verbindung zu bzw. liefert
  /// keine Konfiguration - meist ist schon ein anderes Programm verbunden
  busy,

  /// Port 4403 abgelehnt (Schnittstelle aus / kein Meshtastic-Geraet)
  refused,

  /// Name nicht aufloesbar
  unknownHost,

  /// Node verlangt Freischaltung (gesperrte Firmware)
  lockdown,

  /// Verbindung waehrend des Betriebs abgebrochen
  lost,

  /// MQTT-Broker lehnt die Anmeldung ab (Benutzer/Passwort)
  rejected,

  /// Einstellungen unvollstaendig oder fehlerhaft (z. B. Kanalschluessel)
  invalidConfig,
}

class MeshConnectException implements Exception {
  const MeshConnectException(this.failure, [this.detail]);
  final MeshFailure failure;
  final String? detail;

  @override
  String toString() => 'MeshConnectException($failure, $detail)';
}

/// Gemeinsame Schnittstelle der Wege ins Mesh: Node im Heimnetz (TCP)
/// oder MQTT-Broker (unterwegs).
abstract interface class MeshLink {
  /// Verbinden; liefert die Ereignisse des Aufbaus (eigene Node, Kanaele,
  /// bekannte Teilnehmer). Wirft [MeshConnectException].
  Future<List<MeshEvent>> open();

  /// Laufende Ereignisse nach dem Aufbau
  Stream<MeshEvent> get events;

  /// Ende der Verbindung (null = selbst geschlossen)
  Future<MeshFailure?> get done;

  bool get isOpen;

  /// Adresse der verbundenen Node (nur Heimnetz, fuer den Scan)
  String? get remoteAddress;

  void sendText({
    required String text,
    required int to,
    required int channel,
    required int id,
  });

  /// Sauber abmelden und freigeben
  Future<void> close();
}

/// Genau eine TCP-Verbindung zur Meshtastic-Node (Port 4403).
///
/// Die Node nimmt nur einen TCP-Client gleichzeitig an. Deshalb wird die
/// Verbindung beim Schliessen sauber abgemeldet (ToRadio.disconnect) und
/// freigegeben.
class MeshConnection implements MeshLink {
  MeshConnection({
    required this.host,
    this.port = 4403,
    this.connectTimeout = const Duration(seconds: 6),
    this.configTimeout = const Duration(seconds: 15),
    this.heartbeatInterval = const Duration(minutes: 5),
    this.webPort = 80,
    this.log,
  });

  final String host;
  final int port;
  final Duration connectTimeout;
  final Duration configTimeout;
  final Duration heartbeatInterval;

  /// Zur Unterscheidung "belegt" / "nicht erreichbar" (Web-Oberflaeche)
  final int webPort;
  final void Function(String message)? log;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  final MeshFrameDecoder _decoder = MeshFrameDecoder();
  final StreamController<MeshEvent> _events =
      StreamController<MeshEvent>.broadcast();
  final _closed = Completer<MeshFailure?>();
  Timer? _heartbeat;
  bool _closing = false;

  /// Ereignisse der Node (nach dem Aufbau: laufende Pakete)
  @override
  Stream<MeshEvent> get events => _events.stream;

  /// Wird erfuellt, wenn die Verbindung endet (null = selbst geschlossen)
  @override
  Future<MeshFailure?> get done => _closed.future;

  @override
  bool get isOpen => _socket != null && !_closing;

  /// Tatsaechliche IP der verbundenen Node (fuer den Scan)
  @override
  String? remoteAddress;

  /// Verbinden und die Konfiguration abholen. Liefert alle Ereignisse des
  /// Aufbaus (Node, Teilnehmer, Kanaele). Wirft [MeshConnectException].
  @override
  Future<List<MeshEvent>> open() async {
    Socket socket;
    try {
      socket = await Socket.connect(host, port, timeout: connectTimeout);
    } on SocketException catch (e) {
      throw MeshConnectException(await _classify(e), e.message);
    }
    _socket = socket;
    try {
      remoteAddress = socket.remoteAddress.address;
    } catch (_) {}
    socket.setOption(SocketOption.tcpNoDelay, true);
    final setup = <MeshEvent>[];
    final complete = Completer<void>();
    final nonce = 1 + math.Random().nextInt(0x7ffffffe);
    _sub = socket.listen(
      (data) {
        for (final frame in _decoder.add(data)) {
          MeshEvent? event;
          try {
            event = MeshFromRadio.decode(frame);
          } on FormatException catch (e) {
            log?.call('Unlesbare Nachricht übersprungen ($e)');
            continue;
          }
          if (event == null) continue;
          if (!complete.isCompleted) {
            if (event is MeshLockdown) {
              complete.completeError(
                const MeshConnectException(MeshFailure.lockdown),
              );
              continue;
            }
            if (event is MeshConfigComplete && event.nonce == nonce) {
              complete.complete();
              continue;
            }
            setup.add(event);
          } else {
            _events.add(event);
          }
        }
      },
      onDone: () => _ended(complete),
      onError: (Object _) => _ended(complete),
      cancelOnError: true,
    );
    _send(MeshToRadio.wantConfig(nonce));
    try {
      await complete.future.timeout(configTimeout);
    } on TimeoutException {
      await _release(sendDisconnect: false);
      throw const MeshConnectException(
        MeshFailure.busy,
        'keine Konfiguration erhalten',
      );
    } catch (_) {
      await _release(sendDisconnect: false);
      rethrow;
    }
    _heartbeat = Timer.periodic(heartbeatInterval, (_) {
      _send(MeshToRadio.heartbeat());
    });
    return setup;
  }

  void _ended(Completer<void> setup) {
    if (!setup.isCompleted) {
      setup.completeError(
        const MeshConnectException(
          MeshFailure.busy,
          'Node hat die Verbindung beendet',
        ),
      );
    }
    final wasClosing = _closing;
    unawaited(_release(sendDisconnect: false));
    if (!_closed.isCompleted) {
      _closed.complete(wasClosing ? null : MeshFailure.lost);
    }
  }

  /// Verbindungsfehler genauer einordnen
  Future<MeshFailure> _classify(SocketException e) async {
    final code = e.osError?.errorCode;
    final message = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
    // 10061/1225: Windows (WSAECONNREFUSED/ERROR_CONNECTION_REFUSED),
    // 111: Linux, 61: macOS
    if (code == 10061 ||
        code == 1225 ||
        code == 111 ||
        code == 61 ||
        message.contains('refused') ||
        message.contains('abgelehnt')) {
      return MeshFailure.refused;
    }
    if (code == 11001 ||
        code == 11004 ||
        message.contains('host lookup') ||
        message.contains('no such host')) {
      return MeshFailure.unknownHost;
    }
    // Zeitueberschreitung: Antwortet die Web-Oberflaeche, ist die Node da,
    // nimmt aber keinen weiteren TCP-Client an.
    try {
      final probe = await Socket.connect(
        host,
        webPort,
        timeout: const Duration(seconds: 2),
      );
      probe.destroy();
      return MeshFailure.busy;
    } catch (_) {
      return MeshFailure.unreachable;
    }
  }

  void _send(Uint8List toRadio) {
    final socket = _socket;
    if (socket == null || _closing) return;
    try {
      socket.add(meshFrame(toRadio));
    } catch (e) {
      log?.call('Senden an die Node fehlgeschlagen ($e)');
    }
  }

  /// Textnachricht ins Mesh (Kanal oder Direktnachricht).
  ///
  /// Immer mit want_ack wie die offiziellen Meshtastic-Apps: Nur dann setzt
  /// die Firmware bei fehlendem hop_limit die eingestellte Hop-Zahl der Node
  /// (sonst bliebe hop_limit 0 = nur direkte Nachbarn) und meldet per
  /// Routing-Quittung zurueck, ob die Nachricht im Mesh angekommen ist.
  @override
  void sendText({
    required String text,
    required int to,
    required int channel,
    required int id,
  }) {
    if (!isOpen) throw StateError('Keine Verbindung zur Node');
    _send(
      MeshToRadio.text(
        text: text,
        to: to,
        channel: channel,
        id: id,
        wantAck: true,
      ),
    );
  }

  /// Sauber abmelden und die Verbindung freigeben
  @override
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    await _release(sendDisconnect: true);
    if (!_closed.isCompleted) _closed.complete(null);
  }

  Future<void> _release({required bool sendDisconnect}) async {
    _heartbeat?.cancel();
    _heartbeat = null;
    final socket = _socket;
    _socket = null;
    if (socket == null) return;
    if (sendDisconnect) {
      try {
        socket.add(meshFrame(MeshToRadio.disconnect()));
        await socket.flush().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    try {
      await socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
    socket.destroy();
    await _sub?.cancel();
    _sub = null;
    _decoder.reset();
    if (!_events.isClosed) await _events.close();
  }
}
