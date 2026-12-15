import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/audio/audio_packet.dart';
import 'package:cb_funk/services/moderation/moderation_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/admin_panel.dart';
import 'package:cb_funk/ui/station_menu.dart';

const _password = 'nur fuer Tests 1';
const _uidA = 'aaaaaaaaaaaaaaaa';
const _uidB = 'bbbbbbbbbbbbbbbb';
const _troll = 4711;

// Einmal erzeugt: scrypt braucht in reinem Dart spuerbar Zeit
final AdminKey _key = AdminKey.generate();
final String _keyText = _key.encrypt(_password);

/// Offener Broker mit gespeicherter Nachricht: jeder darf schreiben
class _FakeBroker {
  Uint8List? retained;
  final List<ModerationService> clients = [];
  int published = 0;

  void connect(ModerationService s) {
    clients.add(s);
    s.publisher = (m) {
      published++;
      publish(m);
      return true;
    };
    s.onConnected();
    final r = retained;
    if (r != null) s.onMessage(r);
  }

  void publish(Uint8List message) {
    retained = message.isEmpty ? null : message;
    for (final c in List.of(clients)) {
      c.onMessage(message);
    }
  }
}

ModerationService _service({DateTime Function()? now}) => ModerationService(
  publicKey: _key.publicKey,
  now: now,
  syncDelay: const Duration(milliseconds: 30),
  restoreInterval: const Duration(milliseconds: 30),
);

Map<String, dynamic> _hb(
  int sid, {
  String? uid,
  String? call,
  bool tx = false,
  bool? ptt,
  int ch = 11,
}) => {
  'sid': sid,
  'ch': ch,
  if (ptt == null) 'hb': true,
  'ptt': ?ptt,
  'tx': tx,
  'uid': ?uid,
  'callsign': ?call,
};

Uint8List _audio(int sender) => AudioPacket(
  sender: sender,
  channel: 11,
  modulation: 0,
  antennaDb: 0,
  seq: 1,
  payload: Uint8List(160),
).toBytes();

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('Admin-Schlüssel', () {
    test('Öffnen nur mit richtigem Passwort', () {
      expect(_keyText, startsWith(AdminKey.prefix));
      expect(AdminKey.looksValid(_keyText), isTrue);
      expect(
        AdminKey.decrypt(' $_keyText\r\n', _password).publicKey,
        _key.publicKey,
      );
      expect(
        () => AdminKey.decrypt(_keyText, 'falsches Passwort'),
        throwsA(
          isA<AdminKeyException>().having(
            (e) => e.message,
            'message',
            'Passwort falsch',
          ),
        ),
      );
      expect(
        () => AdminKey.decrypt('irgendwas', _password),
        throwsA(isA<AdminKeyException>()),
      );
      expect(() => _key.encrypt('kurz'), throwsA(isA<AdminKeyException>()));
    });

    test('Unterschrift: verändert oder fremd wird abgelehnt', () {
      final data = Uint8List.fromList(utf8.encode('Sperrliste'));
      final sig = _key.sign(data);
      expect(AdminKey.verify(_key.publicKey, data, sig), isTrue);
      final other = Uint8List.fromList(utf8.encode('Sperrlistf'));
      expect(AdminKey.verify(_key.publicKey, other, sig), isFalse);
      final stranger = AdminKey.generate();
      expect(
        AdminKey.verify(_key.publicKey, data, stranger.sign(data)),
        isFalse,
      );
      expect(AdminKey.verify(_key.publicKey, data, 'Unsinn'), isFalse);
      expect(AdminKey.verify('', data, sig), isFalse);
    });
  });

  group('Sperrliste', () {
    const entry = ModerationEntry(
      uid: _uidA,
      call: 'TROLL1',
      level: ModerationLevel.mute,
      at: 1,
    );

    test('Nur gültig unterschriebene und neuere Listen', () {
      final bytes = const ModerationList(rev: 5, entries: [entry]).seal(_key);
      final list = ModerationList.open(bytes, _key.publicKey)!;
      expect(list.rev, 5);
      expect(list.entries.single.uid, _uidA);
      expect(list.entries.single.level, ModerationLevel.mute);
      expect(ModerationList.open(bytes, _key.publicKey, newerThan: 5), isNull);
      // Ohne hinterlegten Schluessel (leer) gilt keine Liste
      expect(ModerationList.open(bytes, ''), isNull);

      // Inhalt ausgetauscht, alte Unterschrift behalten
      final outer = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      outer['data'] = base64.encode(utf8.encode('{"rev":9,"entries":[]}'));
      expect(
        ModerationList.open(
          Uint8List.fromList(utf8.encode(jsonEncode(outer))),
          _key.publicKey,
        ),
        isNull,
      );
      // Von jemand anderem unterschrieben
      expect(
        ModerationList.open(
          const ModerationList(rev: 9).seal(AdminKey.generate()),
          _key.publicKey,
        ),
        isNull,
      );
      for (final junk in ['', '{}', '[1]', '{"v":1}', 'ÄÖ']) {
        expect(
          ModerationList.open(
            Uint8List.fromList(latin1.encode(junk)),
            _key.publicKey,
          ),
          isNull,
        );
      }
    });

    test('Flut gefälschter Listen wird begrenzt geprüft', () {
      var now = DateTime(2026, 12, 10, 12);
      final gate = ModerationGate(_key.publicKey, perSecond: 2, now: () => now);
      final good = const ModerationList(rev: 5, entries: [entry]).seal(_key);
      final stranger = AdminKey.generate();
      Uint8List forged(int rev) => ModerationList(rev: rev).seal(stranger);
      expect(gate.check(good), good);
      expect(gate.check(forged(10)), isEmpty);
      expect(gate.check(forged(11)), isNull);
      // Bekannte Liste und Loeschung kosten keine Pruefung
      expect(gate.check(good), good);
      expect(gate.check(Uint8List(0)), isEmpty);
      now = now.add(const Duration(seconds: 1));
      final next = const ModerationList(rev: 6).seal(_key);
      expect(gate.check(next), next);
      // Aeltere echte Liste gilt nicht mehr
      expect(gate.check(good), isEmpty);
    });

    test('Wen ein Eintrag trifft', () {
      // Feste ID: neues Rufzeichen hilft nicht
      expect(entry.matches(uid: _uidA, call: 'NEU', sid: 1), isTrue);
      // Echter Inhaber des missbrauchten Rufzeichens bleibt frei
      expect(entry.matches(uid: _uidB, call: 'TROLL1', sid: 2), isFalse);
      // Rueckkehr mit altem Programm ohne feste ID
      expect(entry.matches(uid: '', call: 'TROLL1', sid: 3), isTrue);
      expect(entry.matches(uid: '', call: '', sid: 4), isFalse);

      const byCall = ModerationEntry(
        call: 'TROLL1',
        level: ModerationLevel.ban,
        at: 1,
      );
      expect(byCall.matches(uid: _uidB, call: 'TROLL1', sid: 1), isTrue);
      const bySid = ModerationEntry(sid: 7, level: ModerationLevel.ban, at: 1);
      expect(bySid.matches(uid: '', call: '', sid: 7), isTrue);
      expect(bySid.matches(uid: '', call: '', sid: 8), isFalse);
    });
  });

  group('Admin und Nutzer über den offenen Broker', () {
    late _FakeBroker broker;
    late ModerationService admin;
    late ModerationService troll;
    late ModerationService user;

    setUp(() async {
      broker = _FakeBroker();
      admin = _service();
      troll = _service();
      user = _service();
      await admin.load();
      await troll.load();
      await user.load();
      // Gemeinsamer Test-Speicher: jeder bekommt seine eigene ID
      admin.uid = 'cccccccccccccccc';
      troll.uid = _uidA;
      user.uid = _uidB;
      admin.setOwn(call: '13CT5', sid: 1);
      troll.setOwn(call: 'TROLL1', sid: _troll);
      user.setOwn(call: 'LEN1VH', sid: 3);
      for (final s in [admin, user]) {
        s.observe(_hb(_troll, uid: _uidA, call: 'troll1'));
      }
      for (final s in [admin, troll, user]) {
        broker.connect(s);
      }
      await admin.unlock(_password, keyText: _keyText);
      await _wait(60);
    });

    tearDown(() {
      for (final s in [admin, troll, user]) {
        s.dispose();
      }
    });

    test('Mikro sperren und freigeben wirkt bei allen', () {
      admin.restrict(_troll, ModerationLevel.mute);
      expect(user.levelOf(_troll), ModerationLevel.mute);
      expect(user.mayTransmit, isTrue);
      expect(troll.mayTransmit, isFalse);
      expect(troll.banned, isFalse);
      expect(troll.ownNotice, contains('Mikrofon vom Admin gesperrt'));
      expect(admin.entries.single.by, '13CT5');

      // Hochstufen ersetzt den Eintrag
      admin.restrict(_troll, ModerationLevel.ban);
      expect(admin.entries.length, 1);
      expect(troll.banned, isTrue);
      expect(troll.ownNotice, contains('Zugang gesperrt'));

      admin.release(admin.entries.single);
      expect(troll.ownLevel, ModerationLevel.none);
      expect(troll.ownNotice, isNull);
      expect(user.levelOf(_troll), ModerationLevel.none);
    });

    test('Neues Rufzeichen und Neustart helfen nicht', () {
      admin.restrict(_troll, ModerationLevel.ban);
      troll.setOwn(call: 'UNSCHULDIG', sid: 999);
      expect(troll.banned, isTrue);
      user.observe(_hb(999, uid: _uidA, call: 'UNSCHULDIG'));
      expect(user.levelOf(999), ModerationLevel.ban);
    });

    test('Ohne Freischaltung geht nichts', () {
      expect(
        () => user.restrict(_troll, ModerationLevel.ban),
        throwsStateError,
      );
      admin.lock();
      expect(admin.isAdmin, isFalse);
      expect(
        () => admin.restrict(_troll, ModerationLevel.ban),
        throwsStateError,
      );
      expect(broker.published, 0);
    });

    test('Falsches Passwort und fremder Schlüssel', () async {
      await expectLater(
        user.unlock('ganz falsches Passwort', keyText: _keyText),
        throwsA(isA<AdminKeyException>()),
      );
      final foreign = AdminKey.generate().encrypt(_password);
      await expectLater(
        user.unlock(_password, keyText: foreign),
        throwsA(isA<AdminKeyException>()),
      );
      expect(user.isAdmin, isFalse);
      expect(user.hasAdminKey, isFalse);
    });

    test('Gefälschte und alte Listen ändern nichts', () async {
      admin.restrict(_troll, ModerationLevel.mute);
      final muted = broker.retained!;
      admin.releaseStation(_troll);
      final current = broker.retained!;
      // Alter, echter Befehl wird wiederholt
      user.onMessage(muted);
      expect(user.levelOf(_troll), ModerationLevel.none);
      // Faelschung mit eigenem Schluessel und hoher Nummer
      admin.restrict(_troll, ModerationLevel.ban);
      final forged = const ModerationList(
        rev: 1 << 50,
      ).seal(AdminKey.generate());
      broker.publish(forged);
      expect(user.levelOf(_troll), ModerationLevel.ban);
      expect(troll.banned, isTrue);
      expect(current, isNot(forged));
      // Der Admin-PC stellt die echte Liste wieder ein
      await _wait(150);
      expect(
        ModerationList.open(broker.retained!, _key.publicKey)!.entries,
        hasLength(1),
      );
    });

    test('Gelöschte Liste: gilt weiter und wird wiederhergestellt', () async {
      admin.restrict(_troll, ModerationLevel.ban);
      broker.publish(Uint8List(0));
      expect(broker.retained, isNull);
      expect(troll.banned, isTrue);
      expect(user.levelOf(_troll), ModerationLevel.ban);
      await _wait(150);
      expect(broker.retained, isNotNull);
    });

    test('Wiederherstellen auch ohne Passwort (nur Schlüssel am PC)', () async {
      admin.restrict(_troll, ModerationLevel.ban);
      admin.lock();
      broker.publish(Uint8List(0));
      await _wait(150);
      expect(broker.retained, isNotNull);
    });

    test('Nach Neustart gilt die gemerkte Liste sofort', () async {
      admin.restrict(_troll, ModerationLevel.ban);
      await _wait(20);
      final again = _service();
      await again.load();
      again.uid = _uidA;
      again.setOwn(call: 'TROLL1', sid: 5);
      expect(again.banned, isTrue);
      again.dispose();
    });

    test('Kein Befehl, solange die Liste nicht geladen ist', () async {
      admin.onDisconnected();
      expect(
        () => admin.restrict(_troll, ModerationLevel.ban),
        throwsStateError,
      );
      admin.onConnected();
      expect(
        () => admin.restrict(_troll, ModerationLevel.ban),
        throwsStateError,
      );
      await _wait(60);
      admin.restrict(_troll, ModerationLevel.ban);
      expect(troll.banned, isTrue);
    });

    test('Altes Programm ohne feste ID: Sperre über das Rufzeichen', () {
      admin.observe(_hb(50, call: 'ALT1'));
      user.observe(_hb(50, call: 'ALT1'));
      expect(admin.hasFixedId(50), isFalse);
      admin.restrict(50, ModerationLevel.mute);
      expect(user.levelOf(50), ModerationLevel.mute);
      // nach dessen Neustart (neue Kennung)
      user.observe(_hb(51, call: 'ALT1'));
      expect(user.levelOf(51), ModerationLevel.mute);
    });

    test('Passwort ändern', () async {
      await admin.changePassword(_password, 'ein neues Passwort');
      final text = admin.adminKeyText;
      expect(text, isNot(_keyText));
      admin.lock();
      await expectLater(
        admin.unlock(_password),
        throwsA(isA<AdminKeyException>()),
      );
      await admin.unlock('ein neues Passwort');
      expect(admin.isAdmin, isTrue);
    });
  });

  test('Zeitlich begrenzte Sperre endet von selbst', () async {
    final start = DateTime.now();
    final s = _service()..uid = _uidA;
    s.setOwn(call: 'TROLL1', sid: _troll);
    var notified = 0;
    s.addListener(() => notified++);
    s.onMessage(
      ModerationList(
        rev: 1,
        entries: [
          ModerationEntry(
            uid: _uidA,
            level: ModerationLevel.ban,
            until: start.millisecondsSinceEpoch + 300,
            at: 1,
          ),
        ],
      ).seal(_key),
    );
    expect(s.banned, isTrue);
    expect(s.ownNotice, contains('bis '));
    final before = notified;
    await _wait(500);
    expect(s.banned, isFalse);
    expect(notified, greaterThan(before));
    s.dispose();
  });

  test('Ignorieren: nur lokal, bleibt gespeichert', () async {
    final s = _service();
    await s.load();
    expect(s.uid, matches(RegExp(r'^[0-9a-f]{16}$')));
    s.observe(_hb(5, uid: _uidA, call: 'LAUT1'));
    s.setIgnored(5, true);
    expect(s.isIgnored(5), isTrue);
    expect(s.levelOf(5), ModerationLevel.none);
    await _wait(20);
    final again = _service();
    await again.load();
    expect(again.uid, s.uid);
    again.observe(_hb(77, uid: _uidA, call: 'LAUT2'));
    expect(again.isIgnored(77), isTrue);
    again.setIgnored(77, false);
    expect(again.isIgnored(77), isFalse);
    s.dispose();
    again.dispose();
  });

  group('MqttService', () {
    late MqttService mqtt;
    late ModerationService m;
    late List<Uint8List> audio;
    late List<Map<String, dynamic>> ctl;

    void receive(Map<String, dynamic> data) =>
        mqtt.debugHandleMessage({'kind': 'ctl', 'data': data});
    void receiveAudio(int sender) => mqtt.debugHandleMessage({
      'kind': 'audio',
      'packet': TransferableTypedData.fromList([_audio(sender)]),
    });
    void list(int rev, List<ModerationEntry> entries) =>
        mqtt.debugHandleMessage({
          'kind': 'mod',
          'message': ModerationList(rev: rev, entries: entries).seal(_key),
        });
    ModerationEntry entry(String uid, ModerationLevel level) =>
        ModerationEntry(uid: uid, level: level, at: 1);

    setUp(() {
      m = _service()..uid = _uidB;
      mqtt = MqttService(moderation: m);
      audio = [];
      ctl = [];
      mqtt.audioStream.listen(audio.add);
      mqtt.ctlStream.listen(ctl.add);
      mqtt.joinChannel(11);
      mqtt.debugHandleMessage({'kind': 'state', 'connected': true});
      receive(_hb(mqtt.senderId, uid: _uidB));
      receive(_hb(_troll, uid: _uidA, call: 'TROLL1'));
    });
    tearDown(() => mqtt.dispose());

    List<String> labels() =>
        mqtt.stationEntries('13CT5').map((e) => e.label).toList();

    test('Ohne Sperre unverändert', () async {
      receiveAudio(_troll);
      receiveAudio(_troll | 0x80000000);
      await _wait(1);
      expect(audio, hasLength(2));
      expect(labels(), ['13CT5', 'TROLL1']);
      expect(labels(), mqtt.stationCallSigns('13CT5'));
      expect(mqtt.stationEntries('13CT5').first.own, isTrue);
      expect(m.isGateway(_troll), isTrue);
    });

    test('Mikro gesperrt: kein Ton, bleibt in der Liste', () async {
      receive(_hb(_troll, uid: _uidA, ptt: true, tx: true));
      expect(mqtt.activeTalkerCallSign, 'TROLL1');
      list(1, [entry(_uidA, ModerationLevel.mute)]);
      expect(mqtt.activeTalkerCallSign, isNull);
      await _wait(1);
      // Laufende Wiedergabe wird beendet
      expect(ctl.last, {'sid': _troll, 'ch': 11, 'ptt': false});
      audio.clear();
      receiveAudio(_troll);
      receiveAudio(_troll | 0x80000000);
      receive(_hb(_troll, uid: _uidA, ptt: true, tx: true));
      await _wait(1);
      expect(audio, isEmpty);
      expect(mqtt.activeTalkerCallSign, isNull);
      expect(labels(), ['13CT5', 'TROLL1']);

      list(2, []);
      receiveAudio(_troll);
      await _wait(1);
      expect(audio, hasLength(1));
    });

    test('Gesperrt: verschwindet aus der Liste', () async {
      list(1, [entry(_uidA, ModerationLevel.ban)]);
      expect(labels(), ['13CT5']);
      receive(_hb(_troll, uid: _uidA, call: 'ANDERS'));
      receiveAudio(_troll);
      await _wait(1);
      expect(labels(), ['13CT5']);
      expect(audio, isEmpty);
      list(2, []);
      receive(_hb(_troll, uid: _uidA, call: 'ANDERS'));
      expect(labels(), ['13CT5', 'ANDERS']);
    });

    test('Selbst gesperrt: hört nichts, Liste kommt weiter an', () async {
      list(1, [entry(_uidB, ModerationLevel.ban)]);
      receiveAudio(_troll);
      receive(_hb(_troll, uid: _uidA));
      await _wait(1);
      expect(audio, isEmpty);
      expect(m.banned, isTrue);
      expect(mqtt.stationEntries('13CT5').single.own, isTrue);
      list(2, []);
      receiveAudio(_troll);
      await _wait(1);
      expect(m.banned, isFalse);
      expect(audio, hasLength(1));
    });
  });

  group('Funkgerät', () {
    setUpAll(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => call.method == 'isRecording' ? false : null,
          );
    });

    test('Gesperrtes Mikro: PTT bleibt aus, laufende Sendung endet', () async {
      final m = _service();
      final mqtt = MqttService(moderation: m);
      final radio = RadioController(mqtt);
      await m.load();
      List<ModerationEntry> own(ModerationLevel level) => [
        ModerationEntry(uid: m.uid, level: level, at: 1),
      ];

      radio.pttDown();
      expect(radio.transmitting, isTrue);
      m.onMessage(
        ModerationList(rev: 1, entries: own(ModerationLevel.mute)).seal(_key),
      );
      expect(radio.transmitting, isFalse);
      expect(radio.statusDetail, contains('Mikrofon vom Admin gesperrt'));
      radio.pttDown();
      expect(radio.transmitting, isFalse);

      m.onMessage(const ModerationList(rev: 2).seal(_key));
      radio.pttDown();
      expect(radio.transmitting, isTrue);
      radio.pttUp();
      await _wait(50);
    });
  });

  group('Oberfläche', () {
    Future<void> show(WidgetTester tester, Widget child) async {
      tester.view.physicalSize = const Size(900, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(width: 520, child: child),
            ),
          ),
        ),
      );
    }

    Widget tile(ModerationService m) => ListenableBuilder(
      listenable: m,
      builder: (_, _) => StationTile(
        station: const StationEntry(sid: _troll, label: 'TROLL1'),
        moderation: m,
      ),
    );

    testWidgets('Normaler Nutzer: nur Ignorieren', (tester) async {
      final m = _service();
      m.observe(_hb(_troll, uid: _uidA, call: 'TROLL1'));
      await show(tester, tile(m));
      await tester.tap(find.text('TROLL1'));
      await tester.pumpAndSettle();
      expect(find.text('Ignorieren (nur für mich)'), findsOneWidget);
      expect(find.text('Mikro sperren (für alle)'), findsNothing);
      expect(find.text('Rauswerfen / Sperren'), findsNothing);
      await tester.tap(find.text('Ignorieren (nur für mich)'));
      await tester.pumpAndSettle();
      expect(m.isIgnored(_troll), isTrue);
      expect(find.byIcon(Icons.volume_off), findsOneWidget);
      m.dispose();
    });

    testWidgets('Admin: freischalten, sperren, freigeben', (tester) async {
      final m = _service();
      final broker = _FakeBroker();
      m.setOwn(call: '13CT5', sid: 1);
      m.observe(_hb(_troll, uid: _uidA, call: 'TROLL1'));
      await tester.runAsync(() async {
        broker.connect(m);
        await _wait(60);
      });

      await show(tester, AdminPanel(moderation: m));
      await tester.enterText(find.byKey(const ValueKey('admin-key')), _keyText);
      await tester.enterText(
        find.byKey(const ValueKey('admin-password')),
        'falsches Passwort',
      );
      Future<void> unlock() async {
        await tester.tap(find.text('Freischalten'));
        await tester.runAsync(() async {
          for (var i = 0; i < 400; i++) {
            await _wait(25);
            await tester.pump();
            if (find.text('Prüfe …').evaluate().isEmpty) break;
          }
        });
        await tester.pump();
      }

      await unlock();
      expect(find.text('Passwort falsch'), findsOneWidget);
      expect(m.isAdmin, isFalse);
      await tester.enterText(
        find.byKey(const ValueKey('admin-password')),
        _password,
      );
      await unlock();
      expect(m.isAdmin, isTrue);
      expect(find.text('Zurzeit ist niemand gesperrt.'), findsOneWidget);

      // Stationsliste: Admin-Befehle
      await show(tester, tile(m));
      await tester.tap(find.text('TROLL1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rauswerfen / Sperren'));
      await tester.pumpAndSettle();
      expect(find.text('TROLL1 sperren?'), findsOneWidget);
      await tester.tap(find.text('Dauerhaft'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Sperren'));
      await tester.pumpAndSettle();
      expect(m.levelOf(_troll), ModerationLevel.ban);
      expect(m.entries.single.until, isNull);
      expect(broker.retained, isNotNull);

      // Uebersicht: wieder freigeben
      await show(tester, AdminPanel(moderation: m));
      expect(find.text('Gesperrte Stationen (1)'), findsOneWidget);
      await tester.tap(find.text('Entsperren'));
      await tester.pumpAndSettle();
      expect(m.entries, isEmpty);
      expect(find.text('TROLL1 ist wieder frei'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    });
  });
}
