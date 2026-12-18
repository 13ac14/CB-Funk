import 'dart:convert';
import 'dart:io';

import 'package:cb_funk/services/cb2/cb2_settings.dart';
import 'package:cb_funk/services/moderation/moderation_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/services/user_map/map_user_location.dart';
import 'package:cb_funk/services/user_map/user_map_service.dart';
import 'package:cb_funk/services/zello/opus_codec.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/map_user_settings.dart';
import 'package:cb_funk/ui/user_map_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_mqtt_ws_broker.dart';

class _OfflineMqtt extends MqttService {
  _OfflineMqtt({super.moderation});
  @override
  Future<void> connect() async {}
  @override
  Future<void> reconnectIfDisconnected({bool force = false}) async {}
}

Future<void> _until(bool Function() ok, {int seconds = 8}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('Zeit abgelaufen');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _ms(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final dll =
        '${Directory.current.path}\\build\\windows\\x64\\runner\\Release\\opus.dll';
    OpusLibrary.path = dll;
    MqttService.cb2OpusPath = dll;
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (_) async => null,
        );
  });

  List<UserMapStation> list(UserMapService map, {bool talking = false}) => map
      .stations(ownName: '13OWN', ownChannel: 11, ownTalking: talking)
      .toList();

  group('Stationen', () {
    late _OfflineMqtt mqtt;
    late UserMapService map;
    late DateTime now;

    setUp(() {
      now = DateTime(2026, 12, 17, 12);
      mqtt = _OfflineMqtt()..state = LinkState.online;
      map = UserMapService(mqtt, now: () => now);
    });

    Future<void> feed(Map<String, dynamic> data) async {
      mqtt.debugHandleMessage({'kind': 'ctl', 'data': data});
      await _ms(1);
    }

    UserMapStation? find(int sid) =>
        list(map).where((s) => s.sid == sid).firstOrNull;

    test('CB 1: Standort, Name, Kanal und Sprechen', () async {
      await feed({
        'sid': 5,
        'ch': 19,
        'hb': true,
        'callsign': '13CT5',
        'loc': true,
        'lat': 51.5,
        'lon': 7.5,
        'tx': false,
      });
      final s = find(5)!;
      expect(
        (s.label, s.position, s.talking),
        ('13CT5 · Kanal 19', (51.5, 7.5), false),
      );
      await feed({'sid': 5, 'ch': 20, 'ptt': true});
      expect((find(5)!.channel, find(5)!.talking), (20, true));
      expect(list(map).last.sid, 5, reason: 'Sprechende liegen oben');
      // Reiner Herzschlag ohne Angaben aendert nichts
      await feed({'sid': 5, 'ch': 20, 'hb': true});
      expect((find(5)!.position, find(5)!.talking), ((51.5, 7.5), true));
      await feed({'sid': 5, 'ch': 20, 'ptt': false, 'loc': false});
      expect((find(5)!.position, find(5)!.talking), (null, false));
    });

    test('Haengende Sendung endet, verschwundene Station geht', () async {
      await feed({'sid': 5, 'ch': 19, 'ptt': true});
      var changes = 0;
      map.addListener(() => changes++);
      now = now.add(const Duration(seconds: 25));
      map.refresh();
      expect((find(5)!.talking, changes), (false, 1));
      now = now.add(const Duration(seconds: 60));
      map.refresh();
      expect((find(5), changes), (null, 2));
      map.refresh();
      expect(changes, 2);
    });

    test('Unsinnige Koordinaten werden verworfen', () {
      for (final (lat, lon) in [
        (91, 0),
        (0, 181),
        (0, 0),
        (double.nan, 1),
        ('51', 7),
        (null, null),
      ]) {
        expect(UserMapService.validPosition(lat, lon), isNull);
      }
      expect(UserMapService.validPosition(-33, 18.4), (-33.0, 18.4));
    });

    test('Offline leer, eigene Station steht immer dabei', () async {
      expect(list(map, talking: true).single.own, isTrue);
      expect(list(map, talking: true).single.talking, isTrue);
      expect(list(map).single.position, isNull);
      mqtt.setLocationCoordinates(
        latitude: 51.16571,
        longitude: 10.45151,
        precise: false,
        enabled: true,
      );
      mqtt.joinChannel(11);
      expect(list(map).single.position, (51.17, 10.45));
      mqtt.state = LinkState.offline;
      expect(list(map), isEmpty);
    });

    test('Vom Admin gesperrte Station fehlt', () async {
      final key = AdminKey.generate();
      final moderation = ModerationService(publicKey: key.publicKey);
      final m = _OfflineMqtt(moderation: moderation)..state = LinkState.online;
      final banned = UserMapService(m);
      m.debugHandleMessage({
        'kind': 'ctl',
        'data': {'sid': 7, 'ch': 3, 'hb': true, 'callsign': 'STOER'},
      });
      await _ms(1);
      expect(list(banned).length, 2);
      moderation.onMessage(
        const ModerationList(
          rev: 1,
          entries: [
            const ModerationEntry(
              uid: '',
              call: 'STOER',
              sid: 7,
              level: ModerationLevel.ban,
              until: null,
              by: 'ADMIN',
              at: 1,
            ),
          ],
        ).seal(key),
      );
      expect(list(banned).length, 1);
    });
  });

  group('Ueber nachgebaute Server', () {
    late FakeMqttWsBroker cb1, cb2;
    late MqttService mqtt;
    late RadioController radio;
    late UserMapService map;

    Map<String, dynamic>? lastCtl() {
      for (final (topic, data, _) in cb1.published.reversed) {
        if (!topic.endsWith('/ctl')) continue;
        final j = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
        if (j['sid'] == mqtt.senderId && j.containsKey('loc')) return j;
      }
      return null;
    }

    setUp(() async {
      cb1 = await FakeMqttWsBroker.start()
        ..password = '';
      cb2 = await FakeMqttWsBroker.start();
      MqttService.cb1Address = cb1.tcp;
      mqtt = MqttService()..joinChannel(11);
      map = UserMapService(mqtt);
      radio = RadioController(mqtt);
      radio.mapUser.addListener(() {});
      await radio.loadSettings();
    });

    tearDown(() async {
      map.dispose();
      mqtt.dispose();
      MqttService.cb1Address = null;
      await cb1.stop();
      await cb2.stop();
    });

    test('Freigabe sendet auf CB 1, auf CB 2 nie', () async {
      await mqtt.connect();
      await _until(() => mqtt.state == LinkState.online);
      await radio.mapUser.setManual('51,16571', '10.45151');
      await _ms(150);
      expect(lastCtl()?['lat'], isNull, reason: 'ohne Haken nichts senden');
      await radio.mapUser.setShare(true);
      await _until(() => lastCtl()?['lat'] == 51.17);
      expect((lastCtl()!['loc'], lastCtl()!['lon']), (true, 10.45));
      await radio.mapUser.setPrecise(true);
      await _until(() => lastCtl()?['lat'] == 51.16571);
      // APRS bekommt davon nichts, die alte Freigabe bleibt aus
      expect(radio.shareLocation, isFalse);
      await radio.mapUser.setShare(false);
      await _until(() => lastCtl()?['loc'] == false);
      expect(lastCtl()!.containsKey('lat'), isFalse);

      await radio.mapUser.setShare(true);
      cb2.publish(
        'chwi/p/fremd1',
        utf8.encode('{"ch":19,"name":"Nord","lat":53.5,"lon":10,"tx":false}'),
        retain: true,
      );
      cb2.publish(
        'chwi/p/fremd2',
        utf8.encode('{"ch":40,"name":"Station","lat":null,"lon":null}'),
        retain: true,
      );
      await mqtt.switchNetwork(
        FunkNet.cb2,
        server: Cb2Server(url: cb2.url, user: 'x', password: 'geheim'),
      );
      await _until(() => list(map).length == 3);
      final nord = list(map).firstWhere((s) => s.name == 'Nord');
      expect((nord.position, nord.channel), ((53.5, 10.0), 19));
      expect(list(map).where((s) => s.position != null).length, 2);

      // Andere spricht auf fremdem Kanal, dann ohne Standort
      cb2.publish(
        'chwi/p/fremd2',
        utf8.encode('{"ch":40,"name":"Station","tx":true}'),
        retain: true,
      );
      await _until(() => list(map).any((s) => s.label == 'Station · Kanal 40'));
      await _until(() => list(map).last.talking);
      cb2.publish(
        'chwi/p/fremd1',
        utf8.encode('{"ch":19,"name":"Nord","lat":null,"lon":null}'),
        retain: true,
      );
      await _until(
        () => list(map).firstWhere((s) => s.name == 'Nord').position == null,
      );

      mqtt.publishPtt(11, true, 0);
      await _ms(200);
      mqtt.publishPtt(11, false, 0);
      await radio.mapUser.setPrecise(false);
      await _ms(700);
      expect((cb1.online, cb2.clients.length), (0, 1));
      final own = cb2.published.where(
        (m) => m.$1.startsWith('chwi/p/') && !m.$1.contains('fremd'),
      );
      expect(own, isNotEmpty);
      for (final (_, data, _) in own) {
        final text = utf8.decode(data);
        if (text.isEmpty) continue;
        final j = jsonDecode(text) as Map;
        expect((j['lat'], j['lon']), (null, null));
      }
      for (final (_, data, _) in cb2.published) {
        expect(latin1.decode(data), isNot(contains('51.1')));
      }

      // Zurueck auf CB 1: keine Stationen des anderen Netzes
      await mqtt.switchNetwork(FunkNet.cb1);
      await _until(() => mqtt.state == LinkState.online);
      expect(list(map).single.own, isTrue);
      await radio.mapUser.setShare(false);
    });
  });

  group('Standort', () {
    test('Eingabe, Abruf, Speichern', () async {
      final a = MapUserLocation(locate: () async => (51.123456, 7.5, 2400.0));
      await a.load();
      expect((a.share, a.precise, a.hasPosition), (false, false, false));
      expect(await a.setManual('abc', '7'), contains('Breitengrad'));
      expect(await a.setManual('NaN', '7'), contains('Breitengrad'));
      expect(await a.setManual('51', '200'), contains('Längengrad'));
      expect(await a.setManual('0', '0'), isNotNull);
      expect(a.hasPosition, isFalse);
      expect(await a.setManual(' 48,5° ', '-3.25'), isNull);
      expect((a.latitude, a.longitude), (48.5, -3.25));
      await a.fetch();
      expect((a.latitude, a.longitude), (51.12346, 7.5));
      expect(a.message, contains('2 km'));
      await a.setShare(true);
      await a.setPrecise(true);
      final b = MapUserLocation();
      await b.load();
      expect((b.active, b.precise, b.latitude), (true, true, 51.12346));
    });

    test('Abruf klappt nicht: bisherige Koordinaten bleiben', () async {
      for (final error in [
        const LocationServiceDisabledException(),
        const PermissionDeniedException('x'),
        Exception('x'),
      ]) {
        final a = MapUserLocation(locate: () async => throw error);
        await a.setManual('48,5', '9');
        await a.fetch();
        expect(a.message, contains('eintragen'));
        expect((a.latitude, a.busy), (48.5, false));
      }
    });

    testWidgets('Einstellungen bedienen', (tester) async {
      final location = MapUserLocation(locate: () async => (52.5, 13.4, 30.0));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MapUserSettings(location: location, liveMapShared: true),
            ),
          ),
        ),
      );
      expect(find.textContaining('Achtung'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('map-user-share')));
      await tester.pump();
      expect(find.textContaining('fehlen noch Koordinaten'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('map-user-fetch')));
      await tester.pumpAndSettle();
      expect(find.text('52,5'), findsOneWidget);
      expect(location.active, isTrue);
      await tester.tap(find.text('Genauer Standort'));
      await tester.enterText(find.byKey(const ValueKey('map-user-lat')), 'x');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('map-user-apply')));
      await tester.pumpAndSettle();
      expect(find.textContaining('als Zahl'), findsOneWidget);
      expect(location.latitude, 52.5);
      await tester.enterText(
        find.byKey(const ValueKey('map-user-lat')),
        '50.25',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('map-user-apply')));
      await tester.pumpAndSettle();
      expect((location.latitude, location.precise), (50.25, true));
      expect(find.text('50,25'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('Karte: Marker rot beim Sprechen, rote Zeile, Schliessen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final cache = Directory.systemTemp.createTempSync('cbfunk_map');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => cache.path,
    );
    await tester.runAsync(() async {
      final mqtt = _OfflineMqtt()..state = LinkState.online;
      final radio = RadioController(mqtt)..channel = 11;
      final map = UserMapService(mqtt);
      var closed = false;
      await tester.pumpWidget(
        ChangeNotifierProvider<RadioController>.value(
          value: radio,
          child: MaterialApp(
            home: UserMapScreen(service: map, onBack: () => closed = true),
          ),
        ),
      );
      Future<void> feed(Map<String, dynamic> data) async {
        mqtt.debugHandleMessage({'kind': 'ctl', 'data': data});
        await _ms(5);
        await tester.pump();
      }

      UserMapMarker marker() => tester.widget(find.byType(UserMapMarker).first);
      await feed({
        'sid': 5,
        'ch': 19,
        'callsign': '13CT5',
        'loc': true,
        'lat': 51.5,
        'lon': 9.5,
      });
      expect(find.text('13CT5'), findsOneWidget);
      expect(find.text(' · Kanal 19'), findsOneWidget);
      expect(find.textContaining('CB 1 · 1 auf der Karte'), findsOneWidget);
      expect(marker().station.talking, isFalse);
      await feed({'sid': 5, 'ch': 19, 'ptt': true});
      expect(marker().station.talking, isTrue);
      expect(find.textContaining('Spricht:'), findsNothing);
      await feed({'sid': 6, 'ch': 31, 'ptt': true});
      expect(find.text('Spricht: Station · Kanal 31'), findsOneWidget);
      await feed({'sid': 6, 'ch': 31, 'ptt': false});
      expect(find.textContaining('Spricht:'), findsNothing);
      // Eigene Sendung ohne Standort
      radio.transmitting = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      radio.notifyListeners();
      await tester.pump();
      expect(find.text('Spricht: Eigene Station · Kanal 11'), findsOneWidget);
      radio.transmitting = false;
      await tester.tap(find.text('Schließen'));
      expect(closed, isTrue);
      await tester.pumpWidget(const SizedBox());
      map.dispose();
    });
  });
}
