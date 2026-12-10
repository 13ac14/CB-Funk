import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/main.dart' show DesktopCanvas;
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/packet_telnet_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/packet_telnet_panel.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/theme.dart';

/// Nachbau eines TheNetNode-Knotens (Verhalten von MO0NET, geprueft am
/// 07.12.2026): Begruessung "\r\n\nLogin:" ohne Umbruch, Zeilenenden LF CR,
/// Eingabeaufforderung "==>" ohne Umbruch, MH-Liste, BYE trennt.
class _FakeNode {
  _FakeNode._(this._server) {
    _server.listen(_accept);
  }

  static Future<_FakeNode> start({bool answerBye = true}) async {
    final node = _FakeNode._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    node.answerBye = answerBye;
    return node;
  }

  final ServerSocket _server;
  bool answerBye = true;
  Socket? client;
  final List<List<int>> received = <List<int>>[];
  final List<int> raw = <int>[];
  final List<int> _buffer = <int>[];
  int _skip = 0;
  String? call;

  int get port => _server.port;

  /// Empfangene Zeilen (ohne CR), Latin-1 gelesen
  List<String> get lines => received
      .map((b) => latin1.decode(b.where((c) => c != 13).toList()))
      .toList();

  void _accept(Socket s) {
    client = s;
    s.add(latin1.encode('\r\n\nLogin:'));
    s.listen((data) {
      raw.addAll(data);
      for (final b in data) {
        // Telnet-Steuerfolgen (IAC + 2 Bytes) gehoeren nicht zum Text
        if (_skip > 0) {
          _skip--;
          continue;
        }
        if (b == 255) {
          _skip = 2;
          continue;
        }
        _buffer.add(b);
        if (b == 13) {
          final line = List<int>.of(_buffer);
          _buffer.clear();
          received.add(line);
          _answer(latin1.decode(line.where((c) => c != 13).toList()).trim());
        }
      }
    }, onError: (_) {});
  }

  void _answer(String line) {
    final s = client!;
    if (call == null) {
      call = line;
      s.add(
        latin1.encode(
          '\n\rMO0NET - TheNetNode (Linux) (CB)\n\r'
          '(C)onnect, (I)nfo, (MH)eard, (Q)uit\n\r'
          '\n\r*** $line de MO0NET ==>',
        ),
      );
      return;
    }
    final upper = line.toUpperCase();
    if (upper.startsWith('TALK ')) {
      // MO0NET (geprueft am 09.12.2026): "Msg sent" bzw. "No User"
      final to = upper.split(RegExp(r'\s+'))[1];
      s.add(
        latin1.encode(
          'moers:MO0NET> ${to == 'DL1ABC' ? 'Msg sent' : 'No User'}\n\r'
          '*** $call de MO0NET ==>',
        ),
      );
      return;
    }
    switch (upper) {
      case 'U':
        s.add(
          latin1.encode(
            'moers:MO0NET> Users:\n\r'
            'Host(MO0NET)    Circuit(DB0XYZ DO2ABC)\n\r'
            'Uplink(DL1ABC)   P9 198.51.100.7\n\r'
            'Uplink(dl2xyz-3) P9 198.51.100.8\n\r'
            'Uplink($call)   P9 192.0.2.1\n\r'
            '*** $call de MO0NET ==>',
          ),
        );
      case 'MH':
        s.add(
          latin1.encode(
            'moers:MO0NET> MHEARD (50/50)\n\r'
            'DB0ABC      00:01:12  ch24\n\r'
            'DO1XYZ      00:12:40  ch52\n\r'
            '*** $call de MO0NET ==>',
          ),
        );
      case 'BYE':
        if (!answerBye) return;
        s.add(latin1.encode('\n\r73 de MO0NET\n\r'));
        unawaited(s.close());
      default:
        s.add(latin1.encode('Unbekannter Befehl\n\r*** $call de MO0NET ==>'));
    }
  }

  /// Bytes direkt an den Client
  void push(List<int> bytes) => client!.add(bytes);

  Future<void> dropClient() async => client?.destroy();

  Future<void> close() async {
    client?.destroy();
    await _server.close();
  }
}

Future<void> _until(bool Function() ok, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) {
      throw TimeoutException('Bedingung nicht erreicht');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

List<String> _texts(PacketTelnetService t, [TelnetLineKind? kind]) => t.lines
    .where((l) => kind == null || l.kind == kind)
    .map((l) => l.text)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Zeilen-Decoder', () {
    test('LF CR (TheNetNode), CR LF, CR und LF ergeben je einen Umbruch', () {
      final d = TelnetLineDecoder();
      expect(d.add(latin1.encode('a\n\rb\r\nc\rd\ne')), ['a', 'b', 'c', 'd']);
      expect(d.pending, 'e');
      // Leerzeile bleibt erhalten, Umbruch ueber Paketgrenzen hinweg
      expect(d.add(latin1.encode('\n')), ['e']);
      expect(d.add(latin1.encode('\r\n\r')), ['']);
      expect(d.add(latin1.encode('x')), isEmpty);
      expect(d.pending, 'x');
    });

    test('Begrüßung: Login-Aufforderung bleibt als angefangene Zeile', () {
      final d = TelnetLineDecoder();
      expect(d.add(latin1.encode('\r\n\nLogin:')), ['', '']);
      expect(d.pending, 'Login:');
      expect(PacketTelnetService.loginPrompt.hasMatch(d.pending), isTrue);
      expect(
        PacketTelnetService.loginPrompt.hasMatch('*** 13CT5 de MO0NET ==>'),
        isFalse,
      );
    });

    test('Telnet-Steuerfolgen werden entfernt und abgelehnt', () {
      final replies = <List<int>>[];
      final d = TelnetLineDecoder(reply: replies.add);
      final lines = d.add([
        255, 253, 1, // DO ECHO
        ...latin1.encode('Hal'),
        255, 251, 3, // WILL SUPPRESS-GO-AHEAD
        255, 250, 24, 1, 255, 240, // Unterverhandlung
        ...latin1.encode('lo'),
        255, 255, // maskiertes 255
        13, 10,
      ]);
      expect(lines, ['Halloÿ']);
      expect(replies, [
        [255, 252, 1], // WONT ECHO
        [255, 254, 3], // DONT SGA
      ]);
    });

    test('UTF-8, sonst Latin-1; NUL/Klingel weg, Rücktaste löscht', () {
      final d = TelnetLineDecoder();
      expect(d.add([...utf8.encode('Grüße'), 10]), ['Grüße']);
      expect(d.add([...latin1.encode('Grüße'), 10]), ['Grüße']);
      expect(
        d.add([...latin1.encode('ab'), 0, 7, 8, ...latin1.encode('c\n')]),
        ['ac'],
      );
    });
  });

  group('Einstellungen', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('Vorgabe MO0NET · www.mo1net.de:10023, Rufzeichen aus Programm', () {
      final t = PacketTelnetService(defaultCallSign: () => ' 13ct5 ');
      expect(t.settings, const TelnetSettings());
      expect(t.settings.name, 'MO0NET');
      expect(t.settings.host, 'www.mo1net.de');
      expect(t.settings.port, 10023);
      expect(t.settings.autoLogin, isTrue);
      expect(t.targetLabel, 'MO0NET · www.mo1net.de:10023');
      expect(t.loginCallSign, '13CT5');
      expect(t.defaultLoginCallSign, '13CT5');
      expect(t.mode, PacketMode.radio);
      // Eigener Eintrag ueberschreibt das Programm-Rufzeichen
      t.setSettings(t.settings.copyWith(callSign: 'dl1abc'));
      expect(t.loginCallSign, 'DL1ABC');
      expect(t.defaultLoginCallSign, '13CT5');
      t.dispose();
    });

    test('Speichern und Laden (Einstellungen und Betriebsart)', () async {
      final a = PacketTelnetService(defaultCallSign: () => '13CT5');
      await a.load();
      a.setSettings(
        const TelnetSettings(
          name: 'TEST',
          host: 'node.example.org',
          port: 4711,
          callSign: 'DL1ABC',
          autoLogin: false,
        ),
      );
      a.setMode(PacketMode.telnet);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      a.dispose();

      final b = PacketTelnetService(defaultCallSign: () => '13CT5');
      await b.load();
      expect(b.mode, PacketMode.telnet);
      expect(b.settings.name, 'TEST');
      expect(b.settings.host, 'node.example.org');
      expect(b.settings.port, 4711);
      expect(b.settings.callSign, 'DL1ABC');
      expect(b.settings.autoLogin, isFalse);
      expect(b.targetLabel, 'TEST · node.example.org:4711');
      b.dispose();
    });

    test('Kaputter Speicherstand fällt auf die Vorgabe zurück', () async {
      SharedPreferences.setMockInitialValues({'pktTelnet': '{kaputt'});
      final t = PacketTelnetService(defaultCallSign: () => '13CT5');
      await t.load();
      expect(t.settings, const TelnetSettings());
      t.dispose();
    });

    test('Prüfung der Eingaben', () {
      expect(const TelnetSettings().problem, isNull);
      expect(
        const TelnetSettings(host: ' ').problem,
        'Kein Server eingetragen',
      );
      expect(const TelnetSettings(host: 'a b').problem, 'Server ungültig');
      expect(const TelnetSettings(port: 0).problem, contains('Port'));
      expect(const TelnetSettings(port: 70000).problem, contains('Port'));
      expect(
        const TelnetSettings(callSign: 'DL 1').problem,
        contains('Rufzeichen'),
      );
    });
  });

  group('Verbindung (nachgebauter TheNetNode)', () {
    late _FakeNode node;
    late PacketTelnetService t;

    Future<void> connectTo({
      String call = '13CT5',
      TelnetSettings? settings,
      bool answerBye = true,
    }) async {
      node = await _FakeNode.start(answerBye: answerBye);
      t = PacketTelnetService(
        defaultCallSign: () => call,
        logoutTimeout: const Duration(milliseconds: 300),
      );
      t.settings = (settings ?? const TelnetSettings()).copyWith(
        host: '127.0.0.1',
        port: node.port,
      );
      await t.connect();
    }

    setUp(() => SharedPreferences.setMockInitialValues({}));
    tearDown(() async {
      t.dispose();
      await node.close();
    });

    test('Begrüßung, Auto-Login, Banner, MH-Liste, BYE', () async {
      await connectTo();
      expect(t.state, TelnetState.connected);
      await _until(() => t.pending.endsWith('==>'));
      // Login genau einmal mit dem Programm-Rufzeichen, Abschluss CR
      expect(node.received.first, [...latin1.encode('13CT5'), 13]);
      expect(_texts(t, TelnetLineKind.sent), ['Login: 13CT5']);
      final shown = _texts(t, TelnetLineKind.received);
      expect(shown, contains('MO0NET - TheNetNode (Linux) (CB)'));
      expect(shown, contains('(C)onnect, (I)nfo, (MH)eard, (Q)uit'));
      // LF CR ergibt keine doppelten Leerzeilen
      expect(shown.where((l) => l.isEmpty).length, lessThanOrEqualTo(4));
      expect(t.pending, '*** 13CT5 de MO0NET ==>');

      t.send('MH');
      expect(_texts(t, TelnetLineKind.sent).last, '*** 13CT5 de MO0NET ==>MH');
      expect(t.pending, isEmpty);
      await _until(() => _texts(t).contains('DO1XYZ      00:12:40  ch52'));
      expect(_texts(t), contains('moers:MO0NET> MHEARD (50/50)'));
      expect(_texts(t), contains('DB0ABC      00:01:12  ch24'));
      expect(node.lines.last, 'MH');

      await t.disconnect();
      expect(t.state, TelnetState.off);
      expect(t.status, 'Getrennt');
      expect(node.lines.last, 'BYE');
      expect(_texts(t, TelnetLineKind.sent).last, '*** 13CT5 de MO0NET ==>BYE');
      expect(_texts(t), contains('73 de MO0NET'));
      expect(_texts(t, TelnetLineKind.system).last, 'Verbindung beendet');
    });

    test('Eigenes Login-Rufzeichen statt Programm-Rufzeichen', () async {
      await connectTo(settings: const TelnetSettings(callSign: 'DL1ABC'));
      await _until(() => t.pending.endsWith('==>'));
      expect(node.call, 'DL1ABC');
      expect(t.pending, '*** DL1ABC de MO0NET ==>');
    });

    test('Ohne Auto-Login: Aufforderung bleibt, Anmeldung von Hand', () async {
      await connectTo(settings: const TelnetSettings(autoLogin: false));
      await _until(() => t.pending == 'Login:');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(node.received, isEmpty);
      t.send('13ct5');
      expect(_texts(t, TelnetLineKind.sent), ['Login:13ct5']);
      await _until(() => t.pending.endsWith('==>'));
      expect(node.call, '13ct5');
    });

    test(
      'Umlaute gehen als Latin-1 raus, Zeilenumbrüche im Text nicht',
      () async {
        await connectTo();
        await _until(() => t.pending.endsWith('==>'));
        t.send('Grüße\naus Moers');
        await _until(() => node.received.length >= 2);
        expect(node.received[1], [...latin1.encode('Grüße aus Moers'), 13]);
      },
    );

    test('Telnet-Verhandlung des Servers wird abgelehnt', () async {
      await connectTo();
      await _until(() => t.pending.endsWith('==>'));
      final before = node.raw.length;
      node.push([255, 253, 31, 255, 251, 1]); // DO NAWS, WILL ECHO
      await _until(() => node.raw.length >= before + 6);
      expect(node.raw.sublist(before), [255, 252, 31, 255, 254, 1]);
      // Anzeige bleibt sauber
      expect(t.pending, '*** 13CT5 de MO0NET ==>');
    });

    test('Server beendet die Verbindung: Status und Meldung', () async {
      await connectTo();
      await _until(() => t.pending.endsWith('==>'));
      await node.dropClient();
      await _until(() => t.state == TelnetState.failed);
      expect(t.status, 'Verbindung vom Server beendet');
      // Angefangene Zeile bleibt sichtbar
      expect(_texts(t), contains('*** 13CT5 de MO0NET ==>'));
      expect(() => t.send('MH'), throwsStateError);
    });

    test('Trennen, wenn der Server auf BYE nicht reagiert', () async {
      await connectTo(answerBye: false);
      await _until(() => t.pending.endsWith('==>'));
      final watch = Stopwatch()..start();
      await t.disconnect();
      expect(t.state, TelnetState.off);
      expect(watch.elapsedMilliseconds, lessThan(2000));
      expect(node.lines.last, 'BYE');
    });

    test('Erneut verbinden nach dem Trennen', () async {
      await connectTo();
      await _until(() => t.pending.endsWith('==>'));
      await t.disconnect();
      node.call = null;
      await t.connect();
      expect(t.state, TelnetState.connected);
      await _until(() => t.pending.endsWith('==>'));
      expect(_texts(t, TelnetLineKind.sent).last, 'Login: 13CT5');
    });
  });

  group('Private Nachrichten (TALK) und Nutzerliste', () {
    late _FakeNode node;
    late PacketTelnetService t;
    var alerts = 0;

    Future<void> connectTo() async {
      alerts = 0;
      node = await _FakeNode.start();
      t = PacketTelnetService(
        defaultCallSign: () => '13CT5',
        logoutTimeout: const Duration(milliseconds: 300),
        alert: () => alerts++,
      );
      t.settings = const TelnetSettings().copyWith(
        host: '127.0.0.1',
        port: node.port,
      );
      await t.connect();
      await _until(() => t.pending.endsWith('==>'));
    }

    setUp(() => SharedPreferences.setMockInitialValues({}));
    tearDown(() async {
      t.dispose();
      await node.close();
    });

    test('Nachricht direkt hinter der Eingabeaufforderung (MO0NET)', () async {
      await connectTo();
      // Genau so bei MO0NET angekommen (09.12.2026), ohne neue Aufforderung
      node.push(
        latin1.encode(
          'Msg from 13ct5 (use TALK to reply): Test von 13CT5-1\n\r',
        ),
      );
      await _until(() => _texts(t, TelnetLineKind.talk).isNotEmpty);
      final talk = t.lines.last;
      expect(talk.kind, TelnetLineKind.talk);
      expect(talk.from, '13CT5');
      expect(talk.text, 'Test von 13CT5-1');
      // Die Aufforderung davor bleibt als normale Zeile stehen
      expect(t.lines[t.lines.length - 2].text, '*** 13CT5 de MO0NET ==>');
      expect(t.lines[t.lines.length - 2].kind, TelnetLineKind.received);
      expect(t.lastTalkFrom, '13CT5');
      expect(alerts, 1);
      // Fenster zu: ungelesen; Fenster sichtbar: gelesen
      expect(t.unreadTalk, 1);
      t.setViewVisible(true);
      expect(t.unreadTalk, 0);
      node.push(
        latin1.encode('Msg from dl1abc (use TALK to reply): Hallo\n\r'),
      );
      await _until(() => _texts(t, TelnetLineKind.talk).length == 2);
      expect(t.lines.last.from, 'DL1ABC');
      expect(t.unreadTalk, 0);
      expect(alerts, 2);
      t.setViewVisible(false);
    });

    test(
      'Nachricht als eigene Zeile; Fremdtext wird nicht verwechselt',
      () async {
        await connectTo();
        node.push(
          latin1.encode(
            '\n\rMsg from do2abc-7 (use TALK to reply): 73 und gn8\n\r'
            'DL1ABC: Msg from mir: das ist Chattext\n\r',
          ),
        );
        await _until(
          () => _texts(t).contains('DL1ABC: Msg from mir: das ist Chattext'),
        );
        expect(_texts(t, TelnetLineKind.talk), ['73 und gn8']);
        expect(
          t.lines.firstWhere((l) => l.kind == TelnetLineKind.talk).from,
          'DO2ABC-7',
        );
        expect(alerts, 1);
      },
    );

    test('TALK an nicht angemeldete Station: verständlicher Hinweis', () async {
      await connectTo();
      t.send('TALK CT1NET Hallo');
      await _until(() => _texts(t).contains('moers:MO0NET> No User'));
      expect(
        _texts(t, TelnetLineKind.system).last,
        startsWith('CT1NET ist gerade nicht am Knoten angemeldet'),
      );
      expect(node.lines.last, 'TALK CT1NET Hallo');

      // Zugestellt: kein Hinweis
      final hints = _texts(t, TelnetLineKind.system).length;
      t.send('TALK DL1ABC Hallo');
      await _until(() => _texts(t).contains('moers:MO0NET> Msg sent'));
      expect(_texts(t, TelnetLineKind.system).length, hints);
    });

    test('WER IST DA? (U): Stationen ohne das eigene Rufzeichen', () async {
      await connectTo();
      t.send('U');
      await _until(() => _texts(t).contains('Uplink(13CT5)   P9 192.0.2.1'));
      expect(t.stationsAtNode, ['DL1ABC', 'DL2XYZ-3']);
      // Neue Abfrage beginnt eine neue Liste
      t.send('u');
      expect(t.stationsAtNode, isEmpty);
      await _until(() => t.stationsAtNode.length == 2);
      expect(t.stationsAtNode, ['DL1ABC', 'DL2XYZ-3']);
      expect(alerts, 0);
    });

    testWidgets('Fenster: hervorgehoben, ANTWORTEN, WER IST DA?', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        await connectTo();
        node.push(
          latin1.encode(
            'Msg from 13ct5 (use TALK to reply): Test von 13CT5-1\n\r',
          ),
        );
        await _until(() => t.unreadTalk == 1);
      });
      expect(alerts, 1);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(8),
              child: PacketTelnetView(telnet: t),
            ),
          ),
        ),
      );
      await tester.pump();
      // Sichtbar: gelesen
      expect(t.unreadTalk, 0);
      expect(find.text('13CT5: Test von 13CT5-1'), findsOneWidget);
      expect(find.text('TELNET'), findsOneWidget);

      await tester.tap(find.widgetWithText(OutlinedButton, 'ANTWORTEN'));
      await tester.pump();
      final input = tester.widget<TextField>(find.byType(TextField));
      expect(input.controller!.text, 'TALK 13CT5 ');
      expect(input.controller!.selection.baseOffset, 'TALK 13CT5 '.length);

      await tester.tap(find.widgetWithText(OutlinedButton, 'WER IST DA?'));
      await tester.runAsync(() => _until(() => t.stationsAtNode.length == 2));
      await tester.pump();
      expect(node.lines.last, 'U');
      expect(find.text('AM KNOTEN:'), findsOneWidget);
      await tester.tap(find.widgetWithText(OutlinedButton, 'DL2XYZ-3'));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'TALK DL2XYZ-3 ',
      );

      // Fenster zu: neue Nachricht zaehlt als ungelesen
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        node.push(latin1.encode('Msg from dl1abc (use TALK to reply): Hi\n\r'));
        await _until(() => t.unreadTalk == 1);
      });
      expect(alerts, 2);
    });
  });

  group('Fehler', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('Ohne Rufzeichen kein Auto-Login-Verbindungsversuch', () async {
      final t = PacketTelnetService(defaultCallSign: () => '');
      await t.connect();
      expect(t.state, TelnetState.failed);
      expect(t.status, contains('Kein Rufzeichen'));
      t.dispose();
    });

    test('Ungültige Einstellungen', () async {
      final t = PacketTelnetService(defaultCallSign: () => '13CT5');
      t.settings = const TelnetSettings(port: 0);
      await t.connect();
      expect(t.state, TelnetState.failed);
      expect(t.status, contains('Port'));
      t.dispose();
    });

    test('Port abgelehnt: verständliche Meldung', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final t = PacketTelnetService(defaultCallSign: () => '13CT5');
      t.settings = TelnetSettings(host: '127.0.0.1', port: port);
      await t.connect();
      expect(t.state, TelnetState.failed);
      expect(t.status, anyOf(contains('lehnt Port'), contains('erreichbar')));
      t.dispose();
    });
  });

  group('Fenster', () {
    setUpAll(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => call.method == 'isRecording' ? false : null,
          );
    });

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('PKT: Umschalter FUNK/TELNET, Einstellungen, Funk bleibt', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // Bekannter 5-px-Ueberlauf der MIC-Karte in der Testschrift
      final previous = FlutterError.onError;
      FlutterError.onError = (details) {
        if (details.exceptionAsString().contains('overflowed')) return;
        previous?.call(details);
      };
      addTearDown(() => FlutterError.onError = previous);
      SharedPreferences.setMockInitialValues({
        'channel': 11,
        'callSign': '13CT5',
      });
      final radio = (await tester.runAsync(() async {
        final r = RadioController(MqttService());
        await r.loadSettings();
        return r;
      }))!;
      await tester.pumpWidget(
        ChangeNotifierProvider<RadioController>.value(
          value: radio,
          child: MaterialApp(
            theme: buildTheme(),
            builder: (c, child) => DesktopCanvas(child: child!),
            home: const RadioScreen(),
          ),
        ),
      );
      await settle(tester);
      await tester.tap(find.text('PKT · CH 24'));
      await settle(tester);

      // Funk/Direkt wie bisher, oben der Umschalter
      expect(find.text('FUNK'), findsOneWidget);
      expect(find.text('TELNET'), findsOneWidget);
      expect(find.text('Nur auf Kanal 24 aktiv · 1200 Baud'), findsOneWidget);
      expect(find.text('VORLAUF'), findsWidgets);
      final funkSend = find.widgetWithText(OutlinedButton, 'SENDEN');
      expect(funkSend, findsOneWidget);

      // Telnet-Ansicht
      await tester.tap(find.text('TELNET'));
      await settle(tester);
      expect(find.text('Nur auf Kanal 24 aktiv · 1200 Baud'), findsNothing);
      expect(find.text('MO0NET · www.mo1net.de:10023'), findsOneWidget);
      expect(find.textContaining('Login als 13CT5'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'VERBINDEN'), findsOneWidget);
      // Senden erst nach dem Verbinden
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, 'SENDEN'),
            )
            .onPressed,
        isNull,
      );

      // Einstellungen: Vorgabe vorausgefuellt, aenderbar, speicherbar
      await tester.tap(find.byTooltip('Telnet-Einstellungen'));
      await settle(tester);
      String fieldText(String key) =>
          tester.widget<TextField>(find.byKey(ValueKey(key))).controller!.text;
      expect(fieldText('telnet-name'), 'MO0NET');
      expect(fieldText('telnet-host'), 'www.mo1net.de');
      expect(fieldText('telnet-port'), '10023');
      expect(fieldText('telnet-call'), '');
      expect(find.text('leer = 13CT5 (Einstellungen)'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('telnet-port')), 'abc');
      await tester.tap(find.widgetWithText(OutlinedButton, 'SPEICHERN'));
      await settle(tester);
      expect(find.text('Port ungültig (1–65535)'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('telnet-port')),
        '10024',
      );
      await tester.enterText(
        find.byKey(const ValueKey('telnet-call')),
        'dl1abc',
      );
      await tester.tap(find.widgetWithText(OutlinedButton, 'SPEICHERN'));
      await settle(tester);
      expect(find.text('MO0NET · www.mo1net.de:10024'), findsOneWidget);
      expect(find.textContaining('Login als DL1ABC'), findsOneWidget);
      final stored = (await tester.runAsync(() async {
        final p = await SharedPreferences.getInstance();
        return p.getString('pktTelnet');
      }))!;
      expect(jsonDecode(stored), {
        'name': 'MO0NET',
        'host': 'www.mo1net.de',
        'port': 10024,
        'call': 'DL1ABC',
        'auto': true,
      });

      // STANDARD stellt den Server wieder her, eigenes Rufzeichen bleibt
      await tester.tap(find.byTooltip('Telnet-Einstellungen'));
      await settle(tester);
      await tester.tap(find.widgetWithText(OutlinedButton, 'STANDARD'));
      await tester.pump();
      expect(fieldText('telnet-port'), '10023');
      expect(fieldText('telnet-call'), 'DL1ABC');
      await tester.tap(find.widgetWithText(OutlinedButton, 'SPEICHERN'));
      await settle(tester);
      expect(find.text('MO0NET · www.mo1net.de:10023'), findsOneWidget);

      // Zurueck zu Funk: alles wie vorher, Kanal 24 aktiv
      await tester.tap(find.text('FUNK'));
      await settle(tester);
      expect(find.text('Nur auf Kanal 24 aktiv · 1200 Baud'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'SENDEN'), findsOneWidget);
      expect(radio.channel, 24);
    });
  });
}
