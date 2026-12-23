import 'dart:io';

import 'package:cb_funk/main.dart' show DesktopCanvas;
import 'package:cb_funk/services/cb2/cb2_settings.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Ohne Netz: der Test darf nie im echten Funknetz auftauchen
class _OfflineMqtt extends MqttService {
  @override
  Future<void> connect() async {}
  @override
  Future<void> reconnectIfDisconnected({bool force = false}) async {}
}

/// Zaehlt Senden/Hoeren, ohne Mikrofon und Netz anzufassen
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
}

void main() {
  setUpAll(() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (call) async => call.method == 'isRecording' ? false : null,
    );
    m.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp.path,
    );
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'Windows-PTT: Maus wackelt oder verlässt die Taste, PTT bleibt bis '
    'zum Loslassen; rechte Maustaste sendet nicht',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final previous = FlutterError.onError;
      FlutterError.onError = (details) {
        // Bekannter Ueberlauf der MIC-Karte in der Testschrift
        if (details.exceptionAsString().contains('overflowed')) return;
        previous?.call(details);
      };
      addTearDown(() => FlutterError.onError = previous);
      SharedPreferences.setMockInitialValues({'channel': 11});
      final radio = (await tester.runAsync(() async {
        final r = _PttProbe(_OfflineMqtt());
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
      final ptt = find.byKey(const ValueKey('desktop-ptt'));
      expect(ptt, findsOneWidget);
      final center = tester.getCenter(ptt);

      final mouse = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(radio.transmitting, isTrue);
      for (final d in const [
        Offset(1, 0),
        Offset(-2, 1),
        Offset(3, -3),
        Offset(0, -200),
        Offset(300, 0),
      ]) {
        await mouse.moveBy(d);
        await tester.pump(const Duration(milliseconds: 100));
        expect(radio.transmitting, isTrue, reason: 'nach Bewegung $d');
      }
      await mouse.up();
      await tester.pump();
      expect(radio.transmitting, isFalse);

      // Rechte Maustaste: kein Senden
      final right = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      expect(radio.transmitting, isFalse);
      await right.up();

      // Kurzer Klick: senden und wieder hoeren
      await tester.tapAt(center, kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(radio.transmitting, isFalse);
      expect(radio.downs, 2);
      expect(radio.ups, 2);
    },
  );

  group('Start in CB 2', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets('Serverdaten vorhanden: gleich in CB 2', (tester) async {
      await tester.runAsync(() async {
        await Cb2Settings.save(
          const Cb2Server(url: 'ws://127.0.0.1:1', user: '', password: ''),
          0,
        );
        final radio = RadioController(_OfflineMqtt());
        expect(radio.network, FunkNet.cb1);
        await radio.startOnCb2();
        expect(radio.network, FunkNet.cb2);
        expect(await radio.selectNetwork(FunkNet.cb1), isNull);
      });
    });

    testWidgets('Keine Serverdaten: bleibt nach der Wartezeit in CB 1', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final radio = RadioController(_OfflineMqtt());
        final started = DateTime.now();
        await radio.startOnCb2(wait: const Duration(milliseconds: 300));
        expect(radio.network, FunkNet.cb1);
        expect(
          DateTime.now().difference(started),
          lessThan(const Duration(seconds: 5)),
        );
      });
    });

    testWidgets('Nutzer wählt während des Wartens selbst: bleibt dabei', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final radio = RadioController(_OfflineMqtt());
        final start = radio.startOnCb2(wait: const Duration(milliseconds: 600));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // Nutzer bestaetigt CB 1, danach kommen Serverdaten
        expect(await radio.selectNetwork(FunkNet.cb1), isNull);
        await Cb2Settings.save(
          const Cb2Server(url: 'ws://127.0.0.1:1', user: '', password: ''),
          0,
        );
        await start;
        expect(radio.network, FunkNet.cb1);
      });
    });
  });
}
