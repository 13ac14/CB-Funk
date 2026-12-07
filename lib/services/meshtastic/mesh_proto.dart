import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Kleiner Protobuf-Leser/-Schreiber fuer die wenigen Meshtastic-Nachrichten,
/// die der Chat braucht (Feldnummern laut meshtastic/protobufs, mesh.proto).
/// Unbekannte Felder werden uebersprungen, damit neuere Firmware nicht stoert.
class ProtoWriter {
  final BytesBuilder _out = BytesBuilder(copy: false);

  void _varint(int value) {
    var v = value;
    // Negative Werte als 64-Bit-Zweierkomplement (10 Bytes)
    for (var i = 0; i < 10; i++) {
      final byte = v & 0x7f;
      v = v >>> 7;
      if (v == 0) {
        _out.addByte(byte);
        return;
      }
      _out.addByte(byte | 0x80);
    }
  }

  void _key(int field, int wireType) => _varint((field << 3) | wireType);

  void uint(int field, int value) {
    _key(field, 0);
    _varint(value);
  }

  void boolean(int field, bool value) => uint(field, value ? 1 : 0);

  void fixed32(int field, int value) {
    _key(field, 5);
    final b = ByteData(4)..setUint32(0, value & 0xffffffff, Endian.little);
    _out.add(b.buffer.asUint8List());
  }

  void bytes(int field, List<int> value) {
    _key(field, 2);
    _varint(value.length);
    _out.add(value);
  }

  void message(int field, ProtoWriter inner) => bytes(field, inner.toBytes());

  void string(int field, String value) => bytes(field, utf8.encode(value));

  Uint8List toBytes() => _out.toBytes();
}

class ProtoField {
  const ProtoField(this.number, this.wireType, this.value, this.data);

  final int number;
  final int wireType;

  /// Varint/fixed-Wert (bei Laengenfeldern: Laenge)
  final int value;

  /// Inhalt bei Laengenfeldern (wire type 2)
  final Uint8List? data;

  String get text =>
      data == null ? '' : utf8.decode(data!, allowMalformed: true);

  List<ProtoField> get fields => data == null ? const [] : readProto(data!);

  int get int32 => value.toSigned(32);

  double get float32 =>
      (ByteData(4)..setUint32(0, value & 0xffffffff, Endian.little)).getFloat32(
        0,
        Endian.little,
      );
}

/// Liest alle Felder einer Nachricht. Wirft [FormatException] bei
/// kaputten Daten.
List<ProtoField> readProto(Uint8List b) {
  final out = <ProtoField>[];
  var i = 0;
  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      if (i >= b.length) throw const FormatException('varint abgeschnitten');
      final x = b[i++];
      if (shift < 64) result |= (x & 0x7f) << shift;
      if (x < 0x80) return result;
      shift += 7;
      if (shift > 70) throw const FormatException('varint zu lang');
    }
  }

  while (i < b.length) {
    final key = varint();
    final number = key >> 3;
    final wireType = key & 7;
    switch (wireType) {
      case 0:
        out.add(ProtoField(number, 0, varint(), null));
      case 1:
        if (i + 8 > b.length) throw const FormatException('fixed64');
        out.add(
          ProtoField(
            number,
            1,
            ByteData.sublistView(b, i, i + 8).getUint64(0, Endian.little),
            null,
          ),
        );
        i += 8;
      case 2:
        final length = varint();
        if (length < 0 || i + length > b.length) {
          throw const FormatException('Laengenfeld');
        }
        out.add(
          ProtoField(
            number,
            2,
            length,
            Uint8List.sublistView(b, i, i + length),
          ),
        );
        i += length;
      case 5:
        if (i + 4 > b.length) throw const FormatException('fixed32');
        out.add(
          ProtoField(
            number,
            5,
            ByteData.sublistView(b, i, i + 4).getUint32(0, Endian.little),
            null,
          ),
        );
        i += 4;
      default:
        throw FormatException('wire type $wireType');
    }
  }
  return out;
}

ProtoField? _field(List<ProtoField> fields, int number) {
  for (final f in fields) {
    if (f.number == number) return f;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Rahmen fuer TCP (Port 4403): 0x94 0xC3, Laenge (2 Byte, MSB zuerst), Daten
// ---------------------------------------------------------------------------

const int meshFrameMax = 512;

Uint8List meshFrame(Uint8List payload) {
  if (payload.length > meshFrameMax) {
    throw ArgumentError('Meshtastic-Rahmen zu gross (${payload.length})');
  }
  return Uint8List.fromList([
    0x94,
    0xc3,
    payload.length >> 8,
    payload.length & 0xff,
    ...payload,
  ]);
}

/// Setzt Rahmen aus dem TCP-Strom zusammen. Bytes ausserhalb von Rahmen
/// (Debug-Ausgaben der Node) und kaputte Laengen werden uebersprungen.
class MeshFrameDecoder {
  final List<int> _buffer = <int>[];

  List<Uint8List> add(List<int> data) {
    _buffer.addAll(data);
    final frames = <Uint8List>[];
    while (true) {
      var start = -1;
      for (var i = 0; i + 1 < _buffer.length; i++) {
        if (_buffer[i] == 0x94 && _buffer[i + 1] == 0xc3) {
          start = i;
          break;
        }
      }
      if (start < 0) {
        // Letztes Byte koennte der Anfang eines Rahmens sein
        if (_buffer.length > 1) _buffer.removeRange(0, _buffer.length - 1);
        return frames;
      }
      if (start > 0) _buffer.removeRange(0, start);
      if (_buffer.length < 4) return frames;
      final length = (_buffer[2] << 8) | _buffer[3];
      if (length > meshFrameMax) {
        _buffer.removeRange(0, 2);
        continue;
      }
      if (_buffer.length < 4 + length) return frames;
      frames.add(Uint8List.fromList(_buffer.sublist(4, 4 + length)));
      _buffer.removeRange(0, 4 + length);
    }
  }

  void reset() => _buffer.clear();
}

// ---------------------------------------------------------------------------
// ToRadio (App -> Node)
// ---------------------------------------------------------------------------

const int meshBroadcast = 0xffffffff;
const int meshPortText = 1;
const int meshPortRouting = 5;

/// Maximale Textlaenge in Bytes (DATA_PAYLOAD_LEN)
const int meshMaxTextBytes = 233;

class MeshToRadio {
  MeshToRadio._();

  /// Konfiguration anfordern (lokal, wird nicht gefunkt)
  static Uint8List wantConfig(int nonce) =>
      (ProtoWriter()..uint(3, nonce)).toBytes();

  /// Lebenszeichen an die Node (lokal)
  static Uint8List heartbeat() =>
      (ProtoWriter()..message(7, ProtoWriter())).toBytes();

  /// Sauber abmelden (lokal)
  static Uint8List disconnect() => (ProtoWriter()..boolean(4, true)).toBytes();

  /// Textnachricht an einen Kanal (to = Broadcast) oder eine Station.
  static Uint8List text({
    required String text,
    required int to,
    required int channel,
    required int id,
    bool wantAck = false,
  }) {
    final payload = utf8.encode(text);
    if (payload.length > meshMaxTextBytes) {
      throw ArgumentError('Nachricht zu lang (${payload.length} Bytes)');
    }
    final data = ProtoWriter()
      ..uint(1, meshPortText)
      ..bytes(2, payload);
    final packet = ProtoWriter()
      ..fixed32(2, to)
      ..uint(3, channel)
      ..message(4, data)
      ..fixed32(6, id);
    if (wantAck) packet.boolean(10, true);
    return (ProtoWriter()..message(1, packet)).toBytes();
  }

  /// Zufaellige Paket-ID (ungleich 0)
  static int newPacketId(math.Random random) => 1 + random.nextInt(0x7ffffffe);
}

// ---------------------------------------------------------------------------
// FromRadio (Node -> App)
// ---------------------------------------------------------------------------

sealed class MeshEvent {
  const MeshEvent();
}

class MeshMyInfo extends MeshEvent {
  const MeshMyInfo(this.nodeNum);
  final int nodeNum;
}

class MeshNodeInfo extends MeshEvent {
  const MeshNodeInfo({
    required this.num,
    required this.userId,
    required this.longName,
    required this.shortName,
    this.hopsAway,
    this.lastHeard,
  });
  final int num;
  final String userId;
  final String longName;
  final String shortName;
  final int? hopsAway;

  /// Unix-Sekunden
  final int? lastHeard;
}

class MeshChannelInfo extends MeshEvent {
  const MeshChannelInfo({
    required this.index,
    required this.name,
    required this.role,
    this.psk = const <int>[],
    this.uplink = false,
    this.downlink = false,
  });
  final int index;
  final String name;

  /// 0 = aus, 1 = Hauptkanal, 2 = Zweitkanal
  final int role;

  /// Kanalschluessel (nur fuer "Von Node uebernehmen", nie gefunkt)
  final List<int> psk;

  /// MQTT-Weiterleitung der Node fuer diesen Kanal
  final bool uplink;
  final bool downlink;
}

/// MQTT-Einstellungen der Node (ModuleConfig.mqtt)
class MeshMqttConfig extends MeshEvent {
  const MeshMqttConfig({
    required this.enabled,
    required this.address,
    required this.username,
    required this.password,
    required this.encryption,
    required this.tls,
    required this.root,
  });
  final bool enabled;
  final String address;
  final String username;
  final String password;
  final bool encryption;
  final bool tls;
  final String root;
}

/// Funk-Voreinstellung (LoRa), z. B. LongFast
class MeshLoraPreset extends MeshEvent {
  const MeshLoraPreset({required this.usePreset, required this.preset});
  final bool usePreset;
  final int preset;
}

class MeshConfigComplete extends MeshEvent {
  const MeshConfigComplete(this.nonce);
  final int nonce;
}

class MeshRebooted extends MeshEvent {
  const MeshRebooted();
}

class MeshLockdown extends MeshEvent {
  const MeshLockdown();
}

class MeshTextPacket extends MeshEvent {
  const MeshTextPacket({
    required this.from,
    required this.to,
    required this.channel,
    required this.id,
    required this.text,
    this.rxTime,
    this.snr,
    this.rssi,
  });
  final int from;
  final int to;
  final int channel;
  final int id;
  final String text;
  final int? rxTime;
  final double? snr;
  final int? rssi;
}

/// Andere Pakete (Position, Telemetrie, ...): fuer den Chat ohne Inhalt
class MeshOtherPacket extends MeshEvent {
  const MeshOtherPacket(this.portnum);
  final int portnum;
}

/// Rueckmeldung der Node: Paket in die Sendewarteschlange uebernommen
/// (FromRadio.queueStatus). [result] 0 = angenommen.
class MeshQueueStatus extends MeshEvent {
  const MeshQueueStatus({
    required this.result,
    required this.free,
    required this.maxLength,
    required this.packetId,
  });
  final int result;
  final int free;
  final int maxLength;
  final int packetId;
}

/// Quittung aus dem Mesh (ROUTING_APP mit request_id): [error] 0 = bestaetigt.
/// Bei Kanalnachrichten bedeutet 0, dass eine andere Node sie weitergesendet
/// hat (implizite Quittung), bei Direktnachrichten Bestaetigung vom
/// Empfaenger ([from] == Empfaenger) oder einer Zwischenstation.
class MeshRouting extends MeshEvent {
  const MeshRouting({
    required this.requestId,
    required this.error,
    required this.from,
    this.viaMqtt = false,
  });
  final int requestId;
  final int error;
  final int from;

  /// Quittung stammt vom MQTT-Server der Node (Firmware erzeugt sie, sobald
  /// der Server die eigene Nachricht zurueckspiegelt), nicht von einer
  /// Funk-Node (MeshPacket.transport_mechanism = TRANSPORT_MQTT)
  final bool viaMqtt;
}

/// MeshPacket.transport_mechanism: TRANSPORT_MQTT
const int meshTransportMqtt = 5;

/// Klartext zu Routing.Error
String meshRoutingErrorText(int error) => switch (error) {
  0 => 'bestätigt',
  1 => 'keine Route',
  2 => 'abgelehnt (NAK)',
  3 => 'Zeitüberschreitung',
  4 => 'keine Funkschnittstelle',
  5 => 'keine Bestätigung nach Wiederholungen',
  6 => 'Kanal unbekannt',
  7 => 'zu groß',
  8 => 'keine Antwort',
  9 => 'Sendezeit-Limit (Duty Cycle) erreicht',
  32 => 'ungültige Anfrage',
  33 => 'nicht berechtigt',
  34 => 'Verschlüsselung fehlgeschlagen',
  35 => 'Schlüssel des Empfängers unbekannt',
  38 => 'zu viele Nachrichten (Rate-Limit)',
  _ => 'Fehler $error',
};

class MeshFromRadio {
  MeshFromRadio._();

  /// Liest eine FromRadio-Nachricht. null, wenn fuer den Chat unwichtig.
  static MeshEvent? decode(Uint8List bytes) {
    final fields = readProto(bytes);
    for (final f in fields) {
      switch (f.number) {
        case 2:
          return _packet(f.fields);
        case 3:
          return MeshMyInfo(_field(f.fields, 1)?.value ?? 0);
        case 4:
          return _nodeInfo(f.fields);
        case 5:
          return _config(f.fields);
        case 7:
          return MeshConfigComplete(f.value);
        case 9:
          return _moduleConfig(f.fields);
        case 8:
          return const MeshRebooted();
        case 10:
          return _channel(f.fields);
        case 11:
          return MeshQueueStatus(
            result: _field(f.fields, 1)?.int32 ?? 0,
            free: _field(f.fields, 2)?.value ?? 0,
            maxLength: _field(f.fields, 3)?.value ?? 0,
            packetId: _field(f.fields, 4)?.value ?? 0,
          );
        case 18:
          return const MeshLockdown();
      }
    }
    return null;
  }

  static MeshEvent _packet(List<ProtoField> p) {
    final decoded = _field(p, 4);
    if (decoded == null) return const MeshOtherPacket(-1);
    final data = decoded.fields;
    final portnum = _field(data, 1)?.value ?? 0;
    if (portnum == meshPortRouting) {
      final requestId = _field(data, 6)?.value ?? 0;
      if (requestId == 0) return MeshOtherPacket(portnum);
      final routing = _field(data, 2)?.fields ?? const <ProtoField>[];
      return MeshRouting(
        requestId: requestId,
        error: _field(routing, 3)?.value ?? 0,
        from: _field(p, 1)?.value ?? 0,
        viaMqtt: _field(p, 21)?.value == meshTransportMqtt,
      );
    }
    if (portnum != meshPortText) return MeshOtherPacket(portnum);
    final snr = _field(p, 8);
    return MeshTextPacket(
      from: _field(p, 1)?.value ?? 0,
      to: _field(p, 2)?.value ?? 0,
      channel: _field(p, 3)?.value ?? 0,
      id: _field(p, 6)?.value ?? 0,
      text: _field(data, 2)?.text ?? '',
      rxTime: _field(p, 7)?.value,
      snr: snr?.float32,
      rssi: _field(p, 12)?.int32,
    );
  }

  static MeshNodeInfo _nodeInfo(List<ProtoField> n) {
    final user = _field(n, 2)?.fields ?? const <ProtoField>[];
    return MeshNodeInfo(
      num: _field(n, 1)?.value ?? 0,
      userId: _field(user, 1)?.text ?? '',
      longName: (_field(user, 2)?.text ?? '').trim(),
      shortName: (_field(user, 3)?.text ?? '').trim(),
      hopsAway: _field(n, 9)?.value,
      lastHeard: _field(n, 5)?.value,
    );
  }

  static MeshChannelInfo _channel(List<ProtoField> c) {
    final settings = _field(c, 2)?.fields ?? const <ProtoField>[];
    return MeshChannelInfo(
      index: _field(c, 1)?.int32 ?? 0,
      name: (_field(settings, 3)?.text ?? '').trim(),
      role: _field(c, 3)?.value ?? 0,
      psk: _field(settings, 2)?.data ?? const <int>[],
      uplink: (_field(settings, 5)?.value ?? 0) == 1,
      downlink: (_field(settings, 6)?.value ?? 0) == 1,
    );
  }

  /// ModuleConfig: nur MQTT (Feld 1)
  static MeshEvent? _moduleConfig(List<ProtoField> m) {
    final mqtt = _field(m, 1);
    if (mqtt == null) return null;
    final f = mqtt.fields;
    return MeshMqttConfig(
      enabled: (_field(f, 1)?.value ?? 0) == 1,
      address: (_field(f, 2)?.text ?? '').trim(),
      username: _field(f, 3)?.text ?? '',
      password: _field(f, 4)?.text ?? '',
      encryption: (_field(f, 5)?.value ?? 0) == 1,
      tls: (_field(f, 7)?.value ?? 0) == 1,
      root: (_field(f, 8)?.text ?? '').trim(),
    );
  }

  /// Config: nur die LoRa-Voreinstellung (Config.lora = 6)
  static MeshEvent? _config(List<ProtoField> c) {
    final lora = _field(c, 6);
    if (lora == null) return null;
    final fields = lora.fields;
    return MeshLoraPreset(
      usePreset: (_field(fields, 1)?.value ?? 0) == 1,
      preset: _field(fields, 2)?.value ?? 0,
    );
  }
}

/// Anzeigename einer LoRa-Voreinstellung
String meshPresetName(int preset) => switch (preset) {
  0 => 'LongFast',
  1 => 'LongSlow',
  2 => 'VeryLongSlow',
  3 => 'MediumSlow',
  4 => 'MediumFast',
  5 => 'ShortSlow',
  6 => 'ShortFast',
  7 => 'LongModerate',
  8 => 'ShortTurbo',
  9 => 'LongTurbo',
  10 => 'LiteFast',
  11 => 'LiteSlow',
  12 => 'NarrowFast',
  13 => 'NarrowSlow',
  14 => 'TinyFast',
  15 => 'TinySlow',
  16 => 'MediumTurbo',
  _ => 'Preset $preset',
};

/// Knoten-ID im Meshtastic-Format, z. B. !2ba44630
String meshNodeId(int num) =>
    '!${(num & 0xffffffff).toRadixString(16).padLeft(8, '0')}';
