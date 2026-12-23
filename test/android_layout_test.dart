import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/platform/app_platform.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/digital_radio_overlay.dart';
import 'package:cb_funk/ui/live_map_screen.dart';
import 'package:cb_funk/ui/meshtastic_overlay.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/theme.dart';
import 'package:cb_funk/ui/user_map_screen.dart';
import 'package:cb_funk/ui/widgets/lcd_display.dart';

/// Ohne Netz: der Test darf nie im echten Funknetz auftauchen
class _OfflineMqtt extends MqttService {
  @override
  Future<void> connect() async {}
  @override
  Future<void> reconnectIfDisconnected({bool force = false}) async {}
}

/// Zaehlt Senden/Hoeren, ohne Mikrofon und Netz anzufassen; POWER schaltet
/// nur um. Halten bzw.
/// Umschalten (pttPress/pttRelease) laufen unveraendert durch.
class _PttProbe extends RadioController {
  _PttProbe(super.mqtt);
  int downs = 0;
  int ups = 0;

  @override
  void pttDown() {
    if (transmitting) return;
    downs++;
    transmitting = true;
    notifyListeners();
  }

  @override
  void pttUp() {
    if (!transmitting) return;
    ups++;
    transmitting = false;
    notifyListeners();
  }

  /// Nur der Schalter selbst (ohne Netz, Audio und Wachhalten)
  @override
  void togglePower() {
    power = !power;
    notifyListeners();
  }
}

const _keys = [
  'ch-down',
  'ch-up',
  'mode',
  'scan',
  'ch9',
  'ch19',
  'nb',
  'echo',
  'beep',
  'parrot',
  'setup',
  'aprs',
  'sstv',
  'pkt',
  'mesh',
  'map-user',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
    // Kartenkacheln (flutter_map) legen einen Zwischenspeicher an
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => Directory.systemTemp.path,
        );
  });
  setUp(() => AppPlatform.androidOverride = true);
  tearDown(() => AppPlatform.androidOverride = null);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// Startet die App im Hochformat. Ueberlaeufe meldet der Test selbst als
  /// Fehler (FlutterError), dafuer braucht es keine eigene Sammlung.
  Future<RadioController> open(
    WidgetTester tester,
    Size size, {
    RadioController Function(MqttService mqtt)? create,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'channel': 11, 'callSign': 'T1'});
    final radio = (await tester.runAsync(() async {
      final r = (create ?? RadioController.new)(_OfflineMqtt());
      await r.loadSettings();
      return r;
    }))!;
    await tester.pumpWidget(
      ChangeNotifierProvider<RadioController>.value(
        value: radio,
        child: MaterialApp(theme: buildTheme(), home: const RadioScreen()),
      ),
    );
    await settle(tester);
    return radio;
  }

  // Android-7-Handys (mit Status- und Navigationsleiste), groessere Handys
  // und ein POC-Funkgeraet. Bis auf das POC-Display passt alles ohne
  // Schieben auf den Bildschirm.
  for (final (size, fits) in const [
    (Size(360, 568), true),
    (Size(360, 592), true),
    (Size(411, 611), true),
    (Size(360, 640), true),
    (Size(360, 740), true),
    (Size(412, 915), true),
    (Size(480, 854), true),
    (Size(240, 320), false),
  ]) {
    testWidgets(
      'Android ${size.width.round()}x${size.height.round()}: alle Tasten, '
      'PTT sichtbar, nichts läuft über'
      '${fits ? ', alles ohne Schieben sichtbar' : ''}',
      (tester) async {
        await open(tester, size);
        final screen = Offset.zero & size;
        void onScreen(Finder f, String what) {
          final rect = tester.getRect(f);
          expect(
            screen.contains(rect.topLeft) &&
                screen.contains(rect.bottomRight - const Offset(1, 1)),
            isTrue,
            reason: '$what liegt nicht ganz auf dem Bildschirm: $rect',
          );
        }

        expect(find.byKey(const ValueKey('android-layout')), findsOneWidget);
        for (final id in _keys) {
          final key = find.byKey(ValueKey('android-key-$id'));
          expect(key, findsOneWidget, reason: id);
          if (fits) onScreen(key, id);
        }
        for (final id in ['net-cb1', 'net-cb2']) {
          expect(find.byKey(ValueKey(id)), findsOneWidget);
          if (fits) onScreen(find.byKey(ValueKey(id)), id);
        }
        expect(find.byKey(const ValueKey('android-power')), findsOneWidget);
        // SDR gibt es unter Android nicht
        expect(find.text('SDR'), findsNothing);
        // Spektrum vollstaendig in der Breite des Bildschirms
        final spectrum = tester.getRect(
          find.byKey(const ValueKey('android-spectrum')),
        );
        expect(spectrum.left, greaterThanOrEqualTo(0));
        expect(spectrum.right, lessThanOrEqualTo(size.width));
        if (fits) {
          expect(find.byKey(const ValueKey('android-scroll')), findsNothing);
          onScreen(find.byKey(const ValueKey('android-spectrum')), 'Spektrum');
          onScreen(find.byType(LcdDisplay), 'Display');
          onScreen(find.byKey(const ValueKey('android-power')), 'Power');
          onScreen(find.byKey(const ValueKey('android-status')), 'Status');
          expect(spectrum.height, greaterThanOrEqualTo(80));
        }
        // PTT immer ganz auf dem Bildschirm
        final ptt = tester.getRect(find.byKey(const ValueKey('android-ptt')));
        onScreen(find.byKey(const ValueKey('android-ptt')), 'PTT');
        expect(ptt.height, greaterThanOrEqualTo(50));
      },
    );
  }

  testWidgets('Android-PTT: bleibt beim Wackeln gedrückt, löst erst beim '
      'Anheben; Umschalten per Haken', (tester) async {
    final radio =
        await open(tester, const Size(360, 640), create: _PttProbe.new)
            as _PttProbe;
    final ptt = find.byKey(const ValueKey('android-ptt'));
    final rect = tester.getRect(ptt);
    // Deutlich groesser als vorher: volle Breite
    expect(rect.width, greaterThan(300));
    expect(rect.height, greaterThanOrEqualTo(60));

    // Halten: Finger wackelt und rutscht weit von der Taste, bleibt aber
    // auf dem Bildschirm
    final g = await tester.startGesture(rect.center);
    await tester.pump();
    expect(radio.transmitting, isTrue);
    for (final d in const [
      Offset(6, -4),
      Offset(-25, 12),
      Offset(0, -160),
      Offset(140, 0),
    ]) {
      await g.moveBy(d);
      await tester.pump(const Duration(milliseconds: 100));
      expect(radio.transmitting, isTrue, reason: 'nach Bewegung $d');
    }
    expect(find.text('SENDET'), findsOneWidget);
    await g.up();
    await tester.pump();
    expect(radio.transmitting, isFalse);

    // Ein zweiter Finger auf der Taste aendert nichts
    final a = await tester.startGesture(rect.center);
    final b = await tester.startGesture(rect.center + const Offset(40, 0));
    await tester.pump();
    await b.up();
    await tester.pump();
    expect(radio.transmitting, isTrue);
    await a.up();
    await tester.pump();
    expect(radio.transmitting, isFalse);

    // System nimmt den Finger weg (z. B. Benachrichtigungsleiste): loesen
    final c = await tester.startGesture(rect.center);
    await tester.pump();
    await c.cancel();
    await tester.pump();
    expect(radio.transmitting, isFalse);
    expect(find.text('GEDRÜCKT HALTEN'), findsOneWidget);

    // Umschalten: einmal tippen = senden, nochmal tippen = hoeren
    radio.setToggleInsteadOfHold(true);
    await tester.pump();
    expect(find.text('ANTIPPEN ZUM SENDEN'), findsOneWidget);
    final t1 = await tester.startGesture(rect.center);
    await t1.moveBy(const Offset(10, -8));
    await t1.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(radio.transmitting, isTrue);
    expect(find.text('SENDET · ANTIPPEN = AUS'), findsOneWidget);
    await tester.tapAt(rect.center);
    await tester.pump();
    expect(radio.transmitting, isFalse);
    expect(radio.downs, 4);
    expect(radio.ups, 4);
    radio.setToggleInsteadOfHold(false);
    await settle(tester);
  });

  testWidgets('Android: POWER ein = Vollbild, POWER aus = Leisten zurück', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('SystemChrome.setEnabledSystemUI')) {
        calls.add(call);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final radio = await open(
      tester,
      const Size(360, 640),
      create: _PttProbe.new,
    );
    expect(radio.power, isTrue);
    expect(calls.last.method, 'SystemChrome.setEnabledSystemUIMode');
    expect(calls.last.arguments, 'SystemUiMode.immersiveSticky');

    await tester.tap(find.byKey(const ValueKey('android-power')));
    await settle(tester);
    expect(radio.power, isFalse);
    expect(calls.last.method, 'SystemChrome.setEnabledSystemUIOverlays');

    await tester.tap(find.byKey(const ValueKey('android-power')));
    await settle(tester);
    expect(radio.power, isTrue);
    expect(calls.last.arguments, 'SystemUiMode.immersiveSticky');

    // Rueckkehr in die App: Vollbild wird erneut gesetzt
    final n = calls.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.length, n + 1);
    expect(calls.last.arguments, 'SystemUiMode.immersiveSticky');
  });

  testWidgets('Android: SSTV, PKT, MESH, APRS und MAP USER öffnen, '
      'Zurück schließt sie', (tester) async {
    final radio = await open(tester, const Size(360, 740));

    Future<void> press(String id) async {
      final key = find.byKey(ValueKey('android-key-$id'));
      await tester.ensureVisible(key);
      await settle(tester);
      await tester.tap(key);
      await settle(tester);
    }

    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await settle(tester);
    }

    await press('sstv');
    expect(find.byType(DigitalRadioOverlay), findsOneWidget);
    expect(radio.channel, 25);
    await back();
    expect(find.byType(DigitalRadioOverlay), findsNothing);

    await press('pkt');
    expect(find.byType(DigitalRadioOverlay), findsOneWidget);
    expect(radio.channel, 24);
    await back();
    expect(find.byType(DigitalRadioOverlay), findsNothing);

    await press('mesh');
    expect(find.byType(MeshtasticOverlay), findsOneWidget);
    await back();
    expect(find.byType(MeshtasticOverlay), findsNothing);

    await press('map-user');
    expect(find.byType(UserMapScreen), findsOneWidget);
    await back();
    expect(find.byType(UserMapScreen), findsNothing);

    await press('aprs');
    expect(find.byType(LiveMapScreen), findsOneWidget);
    await back();
    expect(find.byType(LiveMapScreen), findsNothing);
    expect(find.byKey(const ValueKey('android-layout')), findsOneWidget);
  });

  // Fenster im Hochformat: alles in der Bildschirmbreite, kein Seitwaerts-
  // Schieben (Ueberlaeufe meldet der Test selbst als Fehler)
  for (final size in const [Size(412, 915), Size(360, 740), Size(240, 320)]) {
    testWidgets('Android ${size.width.round()}x${size.height.round()}: '
        'SSTV, PKT (Funk/Telnet), MESH (Heimnetz/MQTT), APRS, MAP USER '
        'passen in die Breite', (tester) async {
      await open(tester, size);

      Future<void> tapFinder(Finder f) async {
        await tester.ensureVisible(f);
        await settle(tester);
        await tester.tap(f);
        await settle(tester);
      }

      Future<void> press(String id) =>
          tapFinder(find.byKey(ValueKey('android-key-$id')));

      Future<void> back() async {
        await tester.binding.handlePopRoute();
        await settle(tester);
      }

      void noSideways(String where) {
        final sideways = find.byWidgetPredicate(
          (w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal,
        );
        expect(sideways, findsNothing, reason: where);
      }

      await press('sstv');
      expect(find.byType(DigitalRadioOverlay), findsOneWidget);
      noSideways('SSTV');
      await back();

      await press('pkt');
      noSideways('PKT Funk');
      await tapFinder(find.text('TELNET'));
      noSideways('PKT Telnet');
      await tapFinder(find.byTooltip('Telnet-Einstellungen'));
      noSideways('PKT Telnet-Einstellungen');
      await tapFinder(find.text('ABBRECHEN'));
      await tapFinder(find.text('FUNK'));
      await back();

      await press('mesh');
      noSideways('MESH Heimnetz');
      await tapFinder(find.text('MQTT (UNTERWEGS)'));
      noSideways('MESH MQTT');
      await tapFinder(find.text('EINSTELLUNGEN'));
      noSideways('MESH MQTT-Einstellungen');
      await tapFinder(find.text('ABBRECHEN'));
      await tapFinder(find.text('HEIMNETZ (WLAN)'));
      await back();

      await press('aprs');
      expect(find.byType(LiveMapScreen), findsOneWidget);
      noSideways('APRS');
      await back();

      await press('map-user');
      expect(find.byType(UserMapScreen), findsOneWidget);
      noSideways('MAP USER');
      await back();
      expect(find.byKey(const ValueKey('android-layout')), findsOneWidget);
    });
  }
}
