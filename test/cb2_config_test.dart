import 'dart:convert';
import 'dart:io';

import 'package:cb_funk/services/cb2/cb2_config_message.dart';
import 'package:cb_funk/services/cb2/cb2_config_store.dart';
import 'package:cb_funk/services/cb2/cb2_login_check.dart';
import 'package:cb_funk/services/cb2/cb2_settings.dart';
import 'package:cb_funk/services/moderation/moderation_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/zello/opus_codec.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/cb2_server_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_mqtt_ws_broker.dart';

const _password = 'nur fuer Tests 1';
const _topic = 'cbfunk/cb2/config';
final _cryptKey = base64.encode(List<int>.generate(32, (i) => i * 7 & 0xFF));
final _otherKey = base64.encode(List<int>.filled(32, 9));

Future<void> _until(bool Function() ok, {int seconds = 8}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('Zeit abgelaufen');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _ms(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  final admin = AdminKey.generate();
  final adminText = admin.encrypt(_password);
  const one = Cb2Server(url: 'wss://eins.invalid', user: 'u', password: 'p1');
  const two = Cb2Server(
    url: 'wss://zwei.invalid',
    user: 'ü',
    password: r'p"2\&%ß',
  );

  Uint8List seal(Cb2Server s, int rev, {AdminKey? by, String? key}) =>
      Cb2ConfigMessage.seal(
        server: s,
        rev: rev,
        key: key ?? _cryptKey,
        sign: (by ?? admin).sign,
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final dll =
        '${Directory.current.path}\\build\\windows\\x64\\runner\\Release\\opus.dll';
    OpusLibrary.path = dll;
    MqttService.cb2OpusPath = dll;
  });

  group('Nachricht', () {
    test('Hin und zurueck, nichts davon lesbar, immer gleich lang', () {
      final a = seal(one, 5), b = seal(two, 6);
      final open = Cb2ConfigMessage.open(b, admin.publicKey)!;
      expect((open.rev, open.decrypt(_cryptKey)), (6, two));
      expect(a.length, b.length);
      final data = base64.decode(
        (jsonDecode(utf8.decode(a)) as Map)['data'] as String,
      );
      expect(latin1.decode(data), isNot(contains('eins')));
      expect(open.decrypt(_otherKey), isNull);
      expect(seal(one, 5), isNot(a), reason: 'jedes Mal neu verschluesselt');
    });

    test('Fremde Unterschrift, Veraltetes und Veraendertes gilt nicht', () {
      final key = admin.publicKey;
      expect(
        Cb2ConfigMessage.open(seal(one, 5, by: AdminKey.generate()), key),
        isNull,
      );
      expect(Cb2ConfigMessage.open(seal(one, 5), key, newerThan: 5), isNull);
      final outer = jsonDecode(utf8.decode(seal(one, 5))) as Map;
      final data = base64.decode(outer['data'] as String);
      data[data.length - 10] ^= 1;
      outer['data'] = base64.encode(data);
      expect(
        Cb2ConfigMessage.open(utf8.encode(jsonEncode(outer)), key),
        isNull,
      );
      for (final junk in ['', '{}', 'x' * 9000, '{"v":1,"data":"AA=="}']) {
        expect(Cb2ConfigMessage.open(utf8.encode(junk), key), isNull);
      }
    });

    test('Sperrliste und Serverdaten sind nicht vertauschbar', () {
      final list = const ModerationList(rev: 9).seal(admin);
      expect(Cb2ConfigMessage.open(list, admin.publicKey), isNull);
      expect(ModerationList.open(seal(one, 9), admin.publicKey), isNull);
    });

    test('Flut gefaelschter Nachrichten wird gebremst', () {
      final gate = Cb2ConfigGate(admin.publicKey);
      final good = seal(one, 5);
      expect(gate.check(good), good);
      final answers = [
        for (var i = 0; i < 50; i++)
          gate.check(utf8.encode('{"v":1,"data":"$i"}')),
      ];
      expect(answers.whereType<Uint8List>().length, lessThan(10));
      expect(gate.check(good), good);
      expect(gate.check(Uint8List(0)), isEmpty);
    });
  });

  group('Speicher', () {
    Cb2ConfigStore store({String? key}) => Cb2ConfigStore(
      ModerationService(publicKey: admin.publicKey),
      key: key ?? _cryptKey,
    );

    test('Neueres gilt, bleibt nach Neustart, Altes wird verworfen', () async {
      final a = store();
      expect((await a.current()).complete, isFalse);
      await a.onMessage(seal(one, 5));
      expect(await a.current(), one);
      await a.onMessage(seal(two, 8));
      await a.onMessage(seal(one, 7));
      await a.onMessage(Uint8List(0));
      expect(await a.current(), two);
      await _ms(20);
      final b = store();
      expect(await b.current(), two);
      await b.onMessage(seal(one, 7));
      expect(
        await b.current(),
        two,
        reason: 'auch nach Neustart nicht zurueck',
      );
      final p = await SharedPreferences.getInstance();
      final raw = base64.decode(p.getString('cb2Published')!);
      expect(latin1.decode(raw), isNot(contains('zwei')));
    });

    test('Eigene Daten gelten bis zur naechsten Veroeffentlichung', () async {
      final s = store();
      await s.onMessage(seal(one, 5));
      expect(await s.saveOverride(two), isTrue);
      expect((await s.current(), await s.overridden), (two, true));
      await s.onMessage(seal(one, 6));
      expect((await s.current(), await s.overridden), (one, false));
    });

    test('Ohne oder mit falschem Schluessel verstaendlicher Hinweis', () async {
      final without = store(key: '');
      expect(without.available, isFalse);
      await without.onMessage(seal(one, 5));
      expect((await without.current()).complete, isFalse);
      expect(without.missingText, contains('Programmversion'));
      final wrong = store(key: _otherKey);
      await wrong.onMessage(seal(one, 5));
      expect((await wrong.current()).complete, isFalse);
    });
  });

  group('Ueber CB 1 (nachgebaute Server)', () {
    late FakeMqttWsBroker cb1, cb2;
    final open = <MqttService>[];

    Future<MqttService> client({bool unlocked = false}) async {
      final moderation = ModerationService(publicKey: admin.publicKey);
      if (unlocked) await moderation.unlock(_password, keyText: adminText);
      final m = MqttService(
        moderation: moderation,
        cb2Config: (mod) => Cb2ConfigStore(
          mod,
          key: _cryptKey,
          syncDelay: const Duration(milliseconds: 300),
          restoreInterval: const Duration(milliseconds: 300),
        ),
      );
      open.add(m);
      return m;
    }

    Future<void> online(MqttService m) async {
      await m.connect();
      await _until(() => m.state == LinkState.online);
    }

    Cb2Server server([String password = 'geheim']) =>
        Cb2Server(url: cb2.url, user: 'test', password: password);

    setUp(() async {
      cb1 = await FakeMqttWsBroker.start()
        ..password = '';
      cb2 = await FakeMqttWsBroker.start();
      MqttService.cb1Address = cb1.tcp;
    });

    tearDown(() async {
      for (final m in open) {
        m.dispose();
      }
      open.clear();
      MqttService.cb1Address = null;
      await cb1.stop();
      await cb2.stop();
    });

    test('Veroeffentlichen, abholen, umschalten, Passwort aendern', () async {
      final a = await client(unlocked: true);
      final user = await client();
      await expectLater(
        a.cb2Config.publish(server()),
        throwsA(isA<Cb2ConfigException>()),
      );
      await online(a);
      await online(user);
      await a.cb2Config.publish(server());
      expect(cb1.retained.keys, contains(_topic));
      expect(
        latin1.decode(cb1.retained[_topic]!),
        isNot(contains('127.0.0.1')),
      );
      await _until(() => user.cb2Config.hasPublished);
      expect(await user.cb2Config.current(), server());

      // Wer spaeter startet, bekommt die gespeicherte Nachricht
      SharedPreferences.setMockInitialValues({});
      final late = await client();
      await late.connect();
      await late.cb2Config.settle();
      expect(await late.cb2Config.current(), server());
      await late.switchNetwork(
        FunkNet.cb2,
        server: await late.cb2Config.current(),
      );
      await _until(() => late.state == LinkState.online);
      expect((cb1.online, cb2.online), (2, 1));
      expect(
        await late.cb2Config
            .publish(server())
            .then((_) => 'ok', onError: (Object e) => '$e'),
        contains('nicht freigeschaltet'),
      );

      // Neues Passwort ohne neues Setup
      cb2.password = 'neu';
      await a.cb2Config.publish(server('neu'));
      await _ms(300);
      expect((await user.cb2Config.current()).password, 'neu');

      // Auf CB 2 kann nicht veroeffentlicht werden
      await a.switchNetwork(FunkNet.cb2, server: server('neu'));
      await _until(() => a.state == LinkState.online);
      await expectLater(
        a.cb2Config.publish(server('neu')),
        throwsA(
          isA<Cb2ConfigException>().having(
            (e) => '$e',
            'Text',
            contains('CB 1'),
          ),
        ),
      );
      expect(cb2.published.where((m) => m.$1.startsWith('cbfunk/')), isEmpty);
    });

    test(
      'Geloescht, gefaelscht, veraltet: Admin-PC stellt wieder her',
      () async {
        final a = await client(unlocked: true);
        final user = await client();
        await online(a);
        await online(user);
        await a.cb2Config.publish(server('alt'));
        final old = cb1.retained[_topic]!;
        await a.cb2Config.publish(server());
        final good = cb1.retained[_topic]!;
        for (final bad in [
          Uint8List(0),
          seal(one, 1 << 50, by: AdminKey.generate()),
          old,
        ]) {
          cb1.publish(_topic, bad, retain: true);
          expect(cb1.retained[_topic], isNot(good));
          await _until(() => sameBytes(cb1.retained[_topic], good), seconds: 5);
          expect(await user.cb2Config.current(), server());
        }
      },
    );

    test('Normale PCs stellen nichts ein', () async {
      final user = await client();
      await online(user);
      cb1.publish(_topic, seal(one, 5), retain: true);
      await _until(() => user.cb2Config.hasPublished);
      cb1.publish(_topic, const [], retain: true);
      await _ms(1200);
      expect(cb1.retained, isNot(contains(_topic)));
      expect(await user.cb2Config.current(), one);
    });

    test('Probe-Anmeldung: stimmt, falsches Passwort, nicht erreichbar, '
        'sendet nichts', () async {
      expect(await checkCb2Login(server()), isNull);
      expect(await checkCb2Login(server('falsch')), contains('Passwort'));
      expect(
        await checkCb2Login(
          const Cb2Server(url: 'ws://127.0.0.1:1', user: 'x', password: 'x'),
        ),
        contains('nicht erreichbar'),
      );
      expect(cb2.published, isEmpty);
      await _until(() => cb2.online == 0);
    });

    testWidgets('Dialog: pruefen, veroeffentlichen, CB 2 ist da', (
      tester,
    ) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (_) async => null,
      );
      await tester.runAsync(() async {
        final a = await client(unlocked: true);
        await online(a);
        final radio = RadioController(a);
        expect(await radio.selectNetwork(FunkNet.cb2), contains('CB 1'));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showCb2ServerDialog(context, radio),
                  child: const Text('auf'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('auf'));
        await _ms(100);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.textContaining('noch keine Daten'), findsOneWidget);
        Future<void> enter(String field, String text) =>
            tester.enterText(find.byKey(ValueKey('cb2-$field')), text);
        Future<void> publish(String expected) async {
          await tester.tap(find.text('Für alle veröffentlichen'));
          for (var i = 0; i < 300; i++) {
            await _ms(10);
            await tester.pump(const Duration(milliseconds: 10));
            if (find.textContaining(expected).evaluate().isNotEmpty) return;
          }
          fail('Nicht erschienen: $expected');
        }

        await enter('url', cb2.url);
        await enter('user', 'test');
        await enter('password', 'falsch');
        await publish('nichts veröffentlicht');
        expect(cb1.retained, isNot(contains(_topic)));
        await enter('password', 'geheim');
        await publish('für alle bereit');
        expect(cb1.retained, contains(_topic));
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(Cb2ServerDialog), findsNothing);
        radio.power = true;
        expect(await radio.selectNetwork(FunkNet.cb2), isNull);
        await _until(() => a.state == LinkState.online);
        expect((cb1.online, cb2.online), (0, 1));
      });
    });
  });
}
