import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Winziger MQTT-3.1.1-Server ueber WebSocket (CB 2) und TCP (CB 1), nur fuer
/// Tests (QoS 0/1, gespeicherte Nachrichten, Testament, Platzhalter "+").
class FakeMqttWsBroker {
  FakeMqttWsBroker._(this._http, this._tcp);

  final HttpServer _http;
  final ServerSocket _tcp;
  final List<FakeClient> clients = [];
  final Map<String, Uint8List> retained = {};
  final List<(String, Uint8List, bool)> published = [];
  final List<String> logins = [];
  String password = 'geheim';
  bool needsKeepAlive = true;

  static Future<FakeMqttWsBroker> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final tcp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final broker = FakeMqttWsBroker._(http, tcp);
    tcp.listen((socket) {
      socket.done.ignore();
      broker.clients.add(
        FakeClient(broker, socket, socket.add, () async => socket.destroy()),
      );
    });
    http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (p) => p.contains('mqtt') ? 'mqtt' : p.first,
      );
      broker.clients.add(
        FakeClient(broker, socket.cast<List<int>>(), (data) {
          if (socket.readyState == WebSocket.open) socket.add(data);
        }, socket.close),
      );
    });
    return broker;
  }

  String get url => 'ws://127.0.0.1:${_http.port}/mqtt';

  /// Adresse fuer den TCP-Zugang
  (String, int) get tcp => ('127.0.0.1', _tcp.port);

  int get online => clients.where((c) => c.open).length;

  void publish(String topic, List<int> data, {bool retain = false}) {
    final bytes = Uint8List.fromList(data);
    published.add((topic, bytes, retain));
    if (retain) {
      bytes.isEmpty ? retained.remove(topic) : retained[topic] = bytes;
    }
    for (final c in clients) {
      if (c.open && c.filters.any((f) => _matches(f, topic))) {
        c.send(topic, bytes, retain: false);
      }
    }
  }

  static bool _matches(String filter, String topic) {
    final f = filter.split('/'), t = topic.split('/');
    if (f.length != t.length) return false;
    for (var i = 0; i < f.length; i++) {
      if (f[i] != '+' && f[i] != t[i]) return false;
    }
    return true;
  }

  Future<void> stop() async {
    for (final c in clients) {
      c.open = false;
      await c.close();
    }
    await _tcp.close();
    await _http.close(force: true);
  }
}

class FakeClient {
  FakeClient(this.broker, Stream<List<int>> input, this._add, this.close) {
    input.listen(
      (d) {
        _buffer.addAll(d);
        _parse();
      },
      onDone: _gone,
      onError: (_) => _gone(),
    );
  }

  final FakeMqttWsBroker broker;
  final void Function(List<int> data) _add;
  final Future<void> Function() close;
  final Set<String> filters = {};
  final List<int> _buffer = [];
  bool open = false;
  (String, List<int>, bool)? _will;

  void _gone() {
    open = false;
    final will = _will;
    _will = null;
    if (will != null) broker.publish(will.$1, will.$2, retain: will.$3);
  }

  void _parse() {
    while (_buffer.length >= 2) {
      var length = 0, shift = 0, at = 1;
      while (true) {
        if (at >= _buffer.length) return;
        final b = _buffer[at++];
        length |= (b & 0x7F) << shift;
        shift += 7;
        if (b & 0x80 == 0) break;
      }
      if (_buffer.length < at + length) return;
      final head = _buffer[0];
      final body = _buffer.sublist(at, at + length);
      _buffer.removeRange(0, at + length);
      _packet(head, body);
    }
  }

  void _packet(int head, List<int> b) {
    var i = 0;
    int u16() => b[i++] << 8 | b[i++];
    List<int> field() {
      final n = u16();
      i += n;
      return b.sublist(i - n, i);
    }

    switch (head >> 4) {
      case 1: // CONNECT
        field();
        i++; // Version
        final flags = b[i++];
        final keepAlive = u16();
        field(); // Kennung
        if (flags & 0x04 != 0) {
          _will = (utf8.decode(field()), field(), flags & 0x20 != 0);
        }
        final user = flags & 0x80 != 0 ? utf8.decode(field()) : '';
        final pass = flags & 0x40 != 0 ? utf8.decode(field()) : '';
        broker.logins.add(user);
        // Wie der echte CB-2-Server: ohne Lebenszeichen-Intervall abgelehnt
        final refused = broker.needsKeepAlive && keepAlive == 0;
        final ok = !refused && pass == broker.password;
        open = ok;
        if (!ok) _will = null;
        _add([0x20, 2, 0, refused ? 2 : (ok ? 0 : 5)]);
      case 3: // PUBLISH
        final topic = utf8.decode(field());
        if ((head >> 1) & 3 > 0) _add([0x40, 2, b[i++], b[i++]]);
        broker.publish(topic, b.sublist(i), retain: head & 1 == 1);
      case 8: // SUBSCRIBE
        final id = [b[i++], b[i++]];
        while (i < b.length) {
          final filter = utf8.decode(field());
          i++;
          filters.add(filter);
          _add([0x90, 3, ...id, 0]);
          for (final MapEntry(:key, :value) in broker.retained.entries) {
            if (FakeMqttWsBroker._matches(filter, key)) {
              send(key, value, retain: true);
            }
          }
        }
      case 10: // UNSUBSCRIBE
        final id = [b[i++], b[i++]];
        while (i < b.length) {
          filters.remove(utf8.decode(field()));
        }
        _add([0xB0, 2, ...id]);
      case 12: // PING
        _add([0xD0, 0]);
      case 14: // DISCONNECT
        _will = null;
        open = false;
    }
  }

  void send(String topic, List<int> data, {required bool retain}) {
    final t = utf8.encode(topic);
    var length = 2 + t.length + data.length;
    final size = <int>[];
    do {
      var b = length & 0x7F;
      length >>= 7;
      if (length > 0) b |= 0x80;
      size.add(b);
    } while (length > 0);
    _add([
      retain ? 0x31 : 0x30,
      ...size,
      t.length >> 8,
      t.length & 0xFF,
      ...t,
      ...data,
    ]);
  }
}
