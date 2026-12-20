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

/// Ohne Netz: der Test darf nie im echten Funknetz auftauchen
class _OfflineMqtt extends MqttService {
  @override
  Future<void> connect() async {}
  @override
  Future<void> reconnectIfDisconnected({bool force = false}) async {}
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
  Future<RadioController> open(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'channel': 11, 'callSign': 'T1'});
    final radio = (await tester.runAsync(() async {
      final r = RadioController(_OfflineMqtt());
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

  // Smartphone, kleines Handy, POC-Funkgeraet, mittleres Handy
  for (final size in const [
    Size(412, 915),
    Size(360, 640),
    Size(240, 320),
    Size(480, 854),
  ]) {
    testWidgets(
      'Android ${size.width.round()}x${size.height.round()}: alle Tasten, '
      'PTT sichtbar, nichts läuft über',
      (tester) async {
        await open(tester, size);
        expect(find.byKey(const ValueKey('android-layout')), findsOneWidget);
        for (final id in _keys) {
          expect(
            find.byKey(ValueKey('android-key-$id')),
            findsOneWidget,
            reason: id,
          );
        }
        for (final id in ['android-net-cb1', 'android-net-cb2']) {
          expect(find.byKey(ValueKey(id)), findsOneWidget);
        }
        expect(find.byKey(const ValueKey('android-power')), findsOneWidget);
        // SDR gibt es unter Android nicht
        expect(find.text('SDR'), findsNothing);
        // PTT immer ganz auf dem Bildschirm
        final screen = Offset.zero & size;
        final ptt = tester.getRect(find.byKey(const ValueKey('android-ptt')));
        expect(screen.contains(ptt.topLeft), isTrue);
        expect(screen.contains(ptt.bottomRight - const Offset(1, 1)), isTrue);
        expect(ptt.height, greaterThanOrEqualTo(50));
      },
    );
  }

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
}
