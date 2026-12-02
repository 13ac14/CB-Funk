import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/audio/mulaw.dart';
import 'package:cb_funk/platform/win_secret.dart';
import 'package:cb_funk/services/zello/opus_codec.dart';
import 'package:cb_funk/services/zello/zello_protocol.dart';
import 'package:cb_funk/services/zello/zello_service.dart';

/// opus.dll aus dem Windows-Build (liefert flutter_soloud mit)
final String _opusDll =
    '${Directory.current.path}\\build\\windows\\x64\\runner\\Release\\opus.dll';

Int16List _tone(int rate, int samples, double hz, {int start = 0}) =>
    Int16List.fromList([
      for (var i = start; i < start + samples; i++)
        (math.sin(2 * math.pi * hz * i / rate) * 9000).round(),
    ]);

double _energy(List<int> samples, double hz, int rate) {
  final coefficient = 2 * math.cos(2 * math.pi * hz / rate);
  var s1 = 0.0, s2 = 0.0;
  for (final x in samples) {
    final s0 = x + coefficient * s1 - s2;
    s2 = s1;
    s1 = s0;
  }
  return s1 * s1 + s2 * s2 - coefficient * s1 * s2;
}

class _FakeLink extends ChangeNotifier implements ZelloRadioLink {
  @override
  bool power = true;
  @override
  int channel = 11;
  @override
  int modulationIndex = 0;
  @override
  int antennaDb = -2;
  @override
  bool networkOnline = true;
  final StreamController<Uint8List> audio =
      StreamController<Uint8List>.broadcast();
  final List<AudioPacket> published = <AudioPacket>[];

  @override
  Stream<Uint8List> get networkAudio => audio.stream;

  @override
  void publishAudio(Uint8List packet) =>
      published.add(AudioPacket.parse(packet)!);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => OpusLibrary.path = _opusDll);
  // opus.dll entsteht mit "flutter build windows" (liefert flutter_soloud)
  final noOpus = File(_opusDll).existsSync()
      ? false
      : 'opus.dll fehlt – zuerst flutter build windows ausführen';

  group('Zello-Protokoll', () {
    test('Codec-Header wie in der Zello-Dokumentation', () {
      expect(ZelloProtocol.parseCodecHeader('gD4BPA=='), (
        sampleRate: 16000,
        framesPerPacket: 1,
        frameMs: 60,
      ));
      expect(
        ZelloProtocol.codecHeader(
          sampleRate: 16000,
          framesPerPacket: 1,
          frameMs: 60,
        ),
        'gD4BPA==',
      );
    });

    test('Audiopaket: Typ, Stream-ID und Paket-ID in Big Endian', () {
      final packet = ZelloProtocol.audioPacket(
        0x01020304,
        Uint8List.fromList([9, 8, 7]),
      );
      expect(packet, [1, 1, 2, 3, 4, 0, 0, 0, 0, 9, 8, 7]);
      final parsed = ZelloProtocol.parseAudioPacket(
        Uint8List.fromList([1, 0, 0, 0, 5, 0, 0, 0, 2, 42]),
      )!;
      expect(parsed.streamId, 5);
      expect(parsed.packetId, 2);
      expect(parsed.data, [42]);
      expect(ZelloProtocol.parseAudioPacket(Uint8List(5)), isNull);
    });

    test('Anmeldung: Token, refresh_token und Zugangsdaten', () {
      final first = ZelloProtocol.logon(
        seq: 1,
        channel: 'CB',
        username: 'u',
        password: 'p',
        authToken: 't',
      );
      expect(first['auth_token'], 't');
      expect(first['username'], 'u');
      expect(first['password'], 'p');
      expect(first['channels'], ['CB']);
      final again = ZelloProtocol.logon(
        seq: 2,
        channel: 'CB',
        authToken: 't',
        refreshToken: 'r',
      );
      expect(again['refresh_token'], 'r');
      expect(again.containsKey('auth_token'), isFalse);
      expect(again.containsKey('username'), isFalse);
      expect(
        ZelloProtocol.describeError('not authorized'),
        contains('Benutzername, Passwort'),
      );
    });
  });

  test('Log-Kopie der Anmeldung verbirgt Passwort und Token', () {
    final logon = ZelloProtocol.logon(
      seq: 1,
      channel: 'Funknetz NRW',
      username: 'DH9YAP-2',
      password: 'geheim',
      authToken: 'eyJ.token.sig',
    );
    final masked = ZelloProtocol.masked(logon);
    expect(masked['username'], 'DH9YAP-2');
    expect(masked['channels'], ['Funknetz NRW']);
    expect(masked['password'], '***');
    expect(masked['auth_token'], '***');
    expect(jsonEncode(masked), isNot(contains('geheim')));
    expect(ZelloProtocol.masked({'password': ''})['password'], '(leer)');
  });

  test(
    'Opus: 16 kHz kodieren, mit 8 kHz dekodieren (opus.dll)',
    skip: noOpus,
    () {
      final encoder = OpusEncoder(16000);
      final decoder = OpusDecoder(8000);
      final decoded = <int>[];
      for (var frame = 0; frame < 10; frame++) {
        final opus = encoder.encode(
          _tone(16000, 960, 1000, start: frame * 960),
        );
        expect(opus.length, greaterThan(2));
        final pcm = decoder.decode(opus);
        expect(pcm.length, 480);
        decoded.addAll(pcm);
      }
      encoder.close();
      decoder.close();
      final tail = decoded.sublist(1600);
      expect(
        _energy(tail, 1000, 8000),
        greaterThan(_energy(tail, 2500, 8000) * 50),
      );
    },
  );

  test('Passwort wird mit DPAPI verschlüsselt', () {
    final stored = WinSecret.protect('geheim123')!;
    expect(stored, startsWith('dpapi:'));
    expect(stored, isNot(contains('geheim123')));
    expect(WinSecret.unprotect(stored), 'geheim123');
    expect(WinSecret.unprotect('kaputt'), '');
  });

  group('Zello-Brücke (lokaler Test-Server)', skip: noOpus, () {
    late HttpServer server;
    late StreamIterator<WebSocket> clients;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      clients = StreamIterator(server.transform(WebSocketTransformer()));
    });

    tearDown(() async => server.close(force: true));

    Future<ZelloService> start(
      _FakeLink link, {
      String token = 'jwt-test',
    }) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'zelloEnabled': true,
        'zelloServer': 'ws://127.0.0.1:${server.port}/ws',
        'zelloUser': 'cbfunk',
        'zelloPassword': WinSecret.protect('pw')!,
        'zelloChannel': 'CB Test',
      });
      final zello = ZelloService(
        link,
        version: '9.9',
        cbSilence: const Duration(milliseconds: 200),
        injectTick: const Duration(milliseconds: 2),
        // Statt des eingebauten Zello-Keys ein fester Test-Token
        tokenProvider: () => token,
      );
      await zello.load();
      return zello;
    }

    Future<void> until(bool Function() done, {int ms = 5000}) async {
      for (var i = 0; i < ms ~/ 10 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('Anmeldung, Zello → CB, CB → Zello, Schleifenschutz, Aus', () async {
      final link = _FakeLink();
      final zello = await start(link);
      expect(await clients.moveNext(), isTrue);
      final socket = clients.current;
      final received = StreamIterator(socket);
      final json = <Map<String, dynamic>>[];
      final binary = <Uint8List>[];
      Future<Map<String, dynamic>> nextJson() async {
        while (await received.moveNext().timeout(const Duration(seconds: 5))) {
          final message = received.current;
          if (message is String) {
            final decoded = jsonDecode(message) as Map<String, dynamic>;
            json.add(decoded);
            return decoded;
          }
          binary.add(Uint8List.fromList(message as List<int>));
        }
        throw StateError('Verbindung zu');
      }

      // Anmeldung
      final logon = await nextJson();
      expect(logon['command'], 'logon');
      expect(logon['auth_token'], 'jwt-test');
      expect(logon['username'], 'cbfunk');
      expect(logon['password'], 'pw');
      expect(logon['channels'], ['CB Test']);
      socket.add(jsonEncode({'seq': logon['seq'], 'success': true}));
      socket.add(
        jsonEncode({
          'command': 'on_channel_status',
          'channel': 'CB Test',
          'status': 'online',
          'users_online': 3,
        }),
      );
      await until(() => zello.channelOnline);
      expect(zello.state, ZelloState.connected);
      expect(zello.status, contains('3 online'));

      // Zello -> CB: 600 ms Ton von "alice"
      socket.add(
        jsonEncode({
          'command': 'on_stream_start',
          'type': 'audio',
          'codec': 'opus',
          'codec_header': 'gD4BPA==',
          'packet_duration': 60,
          'stream_id': 77,
          'channel': 'CB Test',
          'from': 'alice',
        }),
      );
      final encoder = OpusEncoder(16000);
      for (var frame = 0; frame < 10; frame++) {
        socket.add(
          ZelloProtocol.audioPacket(
            77,
            encoder.encode(_tone(16000, 960, 1000, start: frame * 960)),
          ),
        );
      }
      encoder.close();
      await until(() => zello.activeSpeaker != null);
      expect(zello.activeSpeaker, 'alice');
      socket.add(jsonEncode({'command': 'on_stream_stop', 'stream_id': 77}));
      await until(() => link.published.length >= 30);
      // Nach dem Ende der Durchsage wieder Normalzustand
      await until(() => zello.activeSpeaker == null);
      expect(zello.activeSpeaker, isNull);
      expect(link.published.length, 30);
      final first = link.published.first;
      expect(first.sender, zello.bridgeSenderId);
      expect(first.channel, 11);
      expect(first.modulation, 0);
      expect(first.payload.length, 160);
      final heard = [
        for (final p in link.published.skip(5))
          for (final b in p.payload) MuLaw.decode(b),
      ];
      expect(
        _energy(heard, 1000, 8000),
        greaterThan(_energy(heard, 2500, 8000) * 50),
      );

      // Eingespeiste Pakete kommen vom Broker zurueck: nicht an Zello
      for (final p in link.published) {
        link.audio.add(p.toBytes());
      }
      // Anderer Kanal: ebenfalls ignorieren
      link.audio.add(
        AudioPacket(
          sender: 4321,
          channel: 12,
          modulation: 0,
          antennaDb: 0,
          seq: 0,
          payload: Uint8List(160),
        ).toBytes(),
      );

      // CB -> Zello: 1 s Ton einer CB-Station
      for (var i = 0; i < 50; i++) {
        final pcm = _tone(8000, 160, 1000, start: i * 160);
        link.audio.add(
          AudioPacket(
            sender: 1234,
            channel: 11,
            modulation: 0,
            antennaDb: 0,
            seq: i,
            payload: Uint8List.fromList([for (final s in pcm) MuLaw.encode(s)]),
          ).toBytes(),
        );
      }
      final startStream = await nextJson();
      expect(startStream['command'], 'start_stream');
      expect(startStream['codec'], 'opus');
      expect(startStream['codec_header'], 'gD4BPA==');
      expect(startStream['packet_duration'], 60);
      expect(startStream['channel'], 'CB Test');
      socket.add(
        jsonEncode({
          'seq': startStream['seq'],
          'success': true,
          'stream_id': 555,
        }),
      );
      final stop = await nextJson();
      expect(stop['command'], 'stop_stream');
      expect(stop['stream_id'], 555);
      // 1 s = 17 Pakete zu 60 ms (das letzte aufgefuellt)
      expect(binary.length, 17);
      final decoder = OpusDecoder(8000);
      final back = <int>[];
      for (final packet in binary) {
        final parsed = ZelloProtocol.parseAudioPacket(packet)!;
        expect(parsed.streamId, 555);
        back.addAll(decoder.decode(parsed.data));
      }
      decoder.close();
      final middle = back.sublist(1600, 6400);
      expect(
        _energy(middle, 1000, 8000),
        greaterThan(_energy(middle, 2500, 8000) * 50),
      );

      // Aus: Verbindung zu
      zello.setEnabled(false);
      expect(zello.state, ZelloState.off);
      expect(
        await received.moveNext().timeout(const Duration(seconds: 5)),
        isFalse,
      );
      // Gespeichertes Passwort nur verschluesselt
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('zelloPassword'), startsWith('dpapi:'));
      expect(prefs.getBool('zelloEnabled'), isFalse);
      zello.dispose();
    });

    /// Abgelehnte Anmeldung; danach Nur-Token-Pruefung mit [tokenAnswer].
    Future<ZelloService> rejectedLogon(Map<String, Object?> tokenAnswer) async {
      final zello = await start(_FakeLink(), token: 'jwt-test');
      expect(await clients.moveNext(), isTrue);
      final socket = clients.current;
      final messages = StreamIterator(socket);
      expect(await messages.moveNext(), isTrue);
      final logon = jsonDecode(messages.current as String);
      expect(logon['username'], 'cbfunk');
      socket.add(jsonEncode({'seq': logon['seq'], 'error': 'not authorized'}));

      // Pruefverbindung: nur Token, kein Benutzerkonto, nur hoeren
      expect(
        await clients.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      final check = clients.current;
      final checkMessages = StreamIterator(check);
      expect(await checkMessages.moveNext(), isTrue);
      final checkLogon =
          jsonDecode(checkMessages.current as String) as Map<String, dynamic>;
      expect(checkLogon['auth_token'], 'jwt-test');
      expect(checkLogon['listen_only'], isTrue);
      expect(checkLogon['channels'], ['CB Test']);
      expect(checkLogon.containsKey('username'), isFalse);
      expect(checkLogon.containsKey('password'), isFalse);
      check.add(jsonEncode({'seq': 1, ...tokenAnswer}));
      // Pruefverbindung wird sofort beendet
      expect(
        await checkMessages.moveNext().timeout(const Duration(seconds: 5)),
        isFalse,
      );
      await until(() => !zello.status.contains('prüfe Ursache'));
      return zello;
    }

    test(
      'Abgelehnt, Token in Ordnung: Benutzername/Passwort genannt',
      () async {
        final zello = await rejectedLogon({'success': true});
        expect(zello.state, ZelloState.failed);
        expect(zello.status, contains('Benutzername oder Passwort'));
        expect(zello.status, contains('App-Zugang ist in Ordnung'));
        expect(zello.status, contains('Zello: not authorized'));
        // Kein Dauer-Neuversuch
        await expectLater(
          clients.moveNext().timeout(const Duration(seconds: 7)),
          throwsA(isA<TimeoutException>()),
        );
        zello.dispose();
      },
    );

    test('Abgelehnt, Token abgelehnt: App-Zugang genannt', () async {
      final zello = await rejectedLogon({'error': 'not authorized'});
      expect(zello.state, ZelloState.failed);
      expect(zello.status, contains('lehnt den App-Zugang (Token) ab'));
      expect(zello.status, contains('Uhrzeit'));
      zello.dispose();
    });

    test('Benutzername ohne Passwort: Hinweis, keine Anmeldung', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'zelloEnabled': true,
        'zelloServer': 'ws://127.0.0.1:${server.port}/ws',
        'zelloUser': 'cbfunk',
        'zelloChannel': 'CB Test',
      });
      final zello = ZelloService(_FakeLink(), tokenProvider: () => 'jwt-test');
      await zello.load();
      await until(() => zello.state == ZelloState.failed);
      expect(zello.status, contains('Zello-Passwort eintragen'));
      await expectLater(
        clients.moveNext().timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      zello.dispose();
    });

    test(
      'Ohne eingebauten Zello-Zugang: klare Meldung, kein Verbindungsversuch',
      () async {
        final zello = await start(_FakeLink(), token: '');
        await until(() => zello.state == ZelloState.failed);
        expect(zello.status, contains('Zello-Zugang fehlt'));
        await expectLater(
          clients.moveNext().timeout(const Duration(seconds: 2)),
          throwsA(isA<TimeoutException>()),
        );
        zello.dispose();
      },
    );

    test('Funkgerät aus pausiert Zello, an verbindet wieder', () async {
      final link = _FakeLink();
      final zello = await start(link);
      expect(await clients.moveNext(), isTrue);
      link
        ..power = false
        ..notifyListeners();
      expect(zello.state, ZelloState.off);
      expect(zello.status, contains('ausgeschaltet'));
      link
        ..power = true
        ..notifyListeners();
      expect(
        await clients.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      zello.dispose();
    });
  });
}
