import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Eine Chat-Nachricht (empfangen oder selbst gesendet)
class MeshMessage {
  const MeshMessage({
    required this.time,
    required this.from,
    required this.to,
    required this.channel,
    required this.text,
    required this.outgoing,
    required this.fromName,
    this.id = 0,
  });

  factory MeshMessage.fromJson(Map<String, dynamic> j) => MeshMessage(
    time: DateTime.fromMillisecondsSinceEpoch((j['t'] as num).toInt()),
    from: (j['f'] as num).toInt(),
    to: (j['to'] as num).toInt(),
    channel: (j['ch'] as num?)?.toInt() ?? 0,
    text: j['x'] as String? ?? '',
    outgoing: j['o'] == true,
    fromName: j['n'] as String? ?? '',
    id: (j['id'] as num?)?.toInt() ?? 0,
  );

  final DateTime time;
  final int from;
  final int to;
  final int channel;
  final String text;
  final bool outgoing;

  /// Name des Absenders zum Zeitpunkt des Empfangs
  final String fromName;
  final int id;

  Map<String, Object> toJson() => {
    't': time.millisecondsSinceEpoch,
    'f': from,
    'to': to,
    'ch': channel,
    'x': text,
    'o': outgoing,
    'n': fromName,
    'id': id,
  };
}

/// Lokaler Chat-Verlauf: eine Nachricht pro Zeile (JSON), begrenzt auf die
/// letzten [limit] Nachrichten. Liegt im App-Datenordner.
class MeshHistory {
  MeshHistory({Directory? directory, this.limit = 1000})
    : _directory = directory;

  final Directory? _directory;
  final int limit;

  /// Ablageordner (null = App-Datenordner)
  Directory? get directory => _directory;
  File? _file;
  int _lines = 0;
  Future<void> _queue = Future<void>.value();

  Future<File> _target() async =>
      _file ??= await _meshFile(_directory, 'chat.jsonl');

  /// Gespeicherte Nachrichten (aelteste zuerst)
  Future<List<MeshMessage>> load() async {
    final file = await _target();
    if (!await file.exists()) return <MeshMessage>[];
    final messages = <MeshMessage>[];
    for (final line in await file.readAsLines()) {
      if (line.trim().isEmpty) continue;
      try {
        messages.add(
          MeshMessage.fromJson(jsonDecode(line) as Map<String, dynamic>),
        );
      } catch (_) {
        // kaputte Zeile ueberspringen
      }
    }
    _lines = messages.length;
    if (messages.length > limit) {
      final kept = messages.sublist(messages.length - limit);
      await _rewrite(kept);
      return kept;
    }
    return messages;
  }

  /// Nachricht anhaengen (der Reihe nach, ohne die Oberflaeche aufzuhalten)
  Future<void> append(MeshMessage message) {
    final next = _queue.then((_) async {
      final file = await _target();
      await file.writeAsString(
        '${jsonEncode(message.toJson())}\n',
        mode: FileMode.append,
        flush: true,
      );
      _lines++;
      // Gelegentlich kuerzen (nicht bei jeder Nachricht)
      if (_lines > limit * 1.5) await load();
    });
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _rewrite(List<MeshMessage> messages) async {
    final file = await _target();
    final buffer = StringBuffer();
    for (final m in messages) {
      buffer.writeln(jsonEncode(m.toJson()));
    }
    await file.writeAsString(buffer.toString(), flush: true);
    _lines = messages.length;
  }
}

/// Datei im Meshtastic-Ordner (Standard: App-Datenordner/meshtastic)
Future<File> _meshFile(Directory? directory, String name) async {
  final base =
      directory ??
      Directory(
        '${(await getApplicationSupportDirectory()).path}'
        '${Platform.pathSeparator}meshtastic',
      );
  await base.create(recursive: true);
  return File('${base.path}${Platform.pathSeparator}$name');
}

/// Ein ueber MQTT bekannt gewordener Teilnehmer
class MeshKnownNode {
  const MeshKnownNode({
    required this.nodeNum,
    required this.longName,
    required this.shortName,
    required this.lastHeard,
  });

  factory MeshKnownNode.fromJson(Map<String, dynamic> j) => MeshKnownNode(
    nodeNum: (j['n'] as num).toInt(),
    longName: j['l'] as String? ?? '',
    shortName: j['s'] as String? ?? '',
    lastHeard: (j['t'] as num?)?.toInt() ?? 0,
  );

  final int nodeNum;
  final String longName;
  final String shortName;

  /// Unix-Sekunden
  final int lastHeard;

  Map<String, Object> toJson() => {
    'n': nodeNum,
    'l': longName,
    's': shortName,
    't': lastHeard,
  };
}

/// Teilnehmer aus dem MQTT-Betrieb (dort gibt es keine Node, die sie
/// mitliefert). Die zuletzt gehoerten [limit] bleiben erhalten.
class MeshNodeCache {
  MeshNodeCache({Directory? directory, this.limit = 1000})
    : _directory = directory;

  final Directory? _directory;
  final int limit;

  Future<File> _target() => _meshFile(_directory, 'nodes_mqtt.json');

  Future<List<MeshKnownNode>> load() async {
    final file = await _target();
    if (!await file.exists()) return <MeshKnownNode>[];
    try {
      final list = jsonDecode(await file.readAsString()) as List<dynamic>;
      return [
        for (final e in list)
          if (e is Map<String, dynamic>) MeshKnownNode.fromJson(e),
      ];
    } catch (_) {
      return <MeshKnownNode>[];
    }
  }

  Future<void> save(Iterable<MeshKnownNode> nodes) async {
    final sorted = nodes.toList()
      ..sort((a, b) => b.lastHeard.compareTo(a.lastHeard));
    final kept = sorted.take(limit).map((n) => n.toJson()).toList();
    final file = await _target();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(kept), flush: true);
    await tmp.rename(file.path);
  }
}
