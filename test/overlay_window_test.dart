import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/main.dart' show DesktopCanvas;
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/theme.dart';
import 'package:cb_funk/ui/widgets/overlay_window.dart';

const Size _canvas = Size(1280, 720);
const Rect _initial = Rect.fromLTWH(10, 225, 510, 470);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  void desktopView(WidgetTester tester) {
    tester.view.physicalSize = _canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> pumpWindow(
    WidgetTester tester, {
    bool? resizable = true,
    String key = 'winTest',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              OverlayWindow(
                key: UniqueKey(),
                storageKey: key,
                initial: _initial,
                icon: Icons.forum_outlined,
                title: const Text('TESTFENSTER'),
                closeTooltip: 'Schließen',
                onClose: () {},
                resizable: resizable,
                child: const ColoredBox(color: Colors.black),
              ),
            ],
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Rect windowRect(WidgetTester tester) =>
      tester.getRect(find.byType(OverlayWindow));

  Future<Map<String, dynamic>?> stored(WidgetTester tester, String key) async {
    final raw = await tester.runAsync(() async {
      final p = await SharedPreferences.getInstance();
      return p.getString(key);
    });
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  group('Prüfung gegen die Zeichenfläche', () {
    const min = Size(510, 470);

    test('nie kleiner als normal, nie größer als die Fläche', () {
      expect(
        OverlayWindow.fit(const Rect.fromLTWH(10, 10, 100, 100), min, _canvas),
        const Rect.fromLTWH(10, 10, 510, 470),
      );
      final big = OverlayWindow.fit(
        const Rect.fromLTWH(0, 0, 5000, 5000),
        min,
        _canvas,
      );
      expect(big.size, const Size(1268, 708));
    });

    test('immer vollständig sichtbar', () {
      final r = OverlayWindow.fit(
        const Rect.fromLTWH(1200, 700, 900, 690),
        min,
        _canvas,
      );
      expect(r, const Rect.fromLTWH(380, 30, 900, 690));
      final neg = OverlayWindow.fit(
        const Rect.fromLTWH(-50, -20, 600, 500),
        min,
        _canvas,
      );
      expect(neg.topLeft, Offset.zero);
    });

    test('unsinnige Werte fallen auf die Normalgröße zurück', () {
      final r = OverlayWindow.fit(
        const Rect.fromLTWH(double.nan, 10, double.infinity, double.nan),
        min,
        _canvas,
      );
      expect(r.size, min);
      expect(r.left, 0);
    });

    test('Desktop-Ansicht nur unter Windows mit PC-Zeichenfläche', () {
      expect(OverlayWindow.desktopLayout(_canvas), Platform.isWindows);
      // Handy-Vorschau (PREVIEW_SIZE=393x852) und kleine Displays: aus
      expect(OverlayWindow.desktopLayout(const Size(393, 852)), isFalse);
      expect(OverlayWindow.desktopLayout(const Size(852, 393)), isFalse);
    });
  });

  group('Fensterrahmen am PC', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    testWidgets('Startet in Normalgröße an der bisherigen Stelle', (
      tester,
    ) async {
      desktopView(tester);
      await pumpWindow(tester);
      expect(windowRect(tester), _initial);
      expect(find.byKey(const ValueKey('overlay-size-toggle')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('overlay-resize-corner')),
        findsOneWidget,
      );
    });

    testWidgets('Ziehen an Ecke, rechtem und unterem Rand', (tester) async {
      desktopView(tester);
      await pumpWindow(tester);
      await tester.drag(
        find.byKey(const ValueKey('overlay-resize-corner')),
        const Offset(150, 100),
      );
      await settle(tester);
      var r = windowRect(tester);
      expect(r.topLeft, _initial.topLeft);
      expect(r.width, greaterThan(_initial.width + 100));
      // Unten nur bis zum Rand der Flaeche, Fenster rutscht nicht hoch
      expect(r.height, _canvas.height - _initial.top);

      final before = r;
      await tester.drag(
        find.byKey(const ValueKey('overlay-resize-right')),
        const Offset(80, 0),
      );
      await settle(tester);
      r = windowRect(tester);
      expect(r.width, greaterThan(before.width + 40));
      expect(r.height, before.height);

      await tester.drag(
        find.byKey(const ValueKey('overlay-resize-bottom')),
        const Offset(0, -60),
      );
      await settle(tester);
      expect(windowRect(tester).height, lessThan(r.height - 20));
      // Gespeichert
      final saved = (await stored(tester, 'winTest'))!;
      expect(saved['w'], windowRect(tester).width.roundToDouble());
      expect(saved['h'], windowRect(tester).height.roundToDouble());
    });

    testWidgets('Mindestgröße und Rand der Zeichenfläche', (tester) async {
      desktopView(tester);
      await pumpWindow(tester);
      await tester.drag(
        find.byKey(const ValueKey('overlay-resize-corner')),
        const Offset(-300, -300),
      );
      await settle(tester);
      expect(windowRect(tester), _initial);
      // Weit nach rechts unten: nie ueber die Zeichenflaeche hinaus
      for (var i = 0; i < 3; i++) {
        await tester.drag(
          find.byKey(const ValueKey('overlay-resize-corner')),
          const Offset(900, 900),
        );
        await settle(tester);
      }
      final r = windowRect(tester);
      expect(r.right, lessThanOrEqualTo(_canvas.width));
      expect(r.bottom, lessThanOrEqualTo(_canvas.height));
    });

    testWidgets('Umschalter: Groß (900 × 690) und zurück, sichtbar', (
      tester,
    ) async {
      desktopView(tester);
      await pumpWindow(tester);
      await tester.tap(find.byKey(const ValueKey('overlay-size-toggle')));
      await settle(tester);
      expect(windowRect(tester), const Rect.fromLTWH(10, 30, 900, 690));
      expect(find.byIcon(Icons.close_fullscreen), findsOneWidget);
      expect((await stored(tester, 'winTest')), {
        'x': 10.0,
        'y': 30.0,
        'w': 900.0,
        'h': 690.0,
      });

      await tester.tap(find.byKey(const ValueKey('overlay-size-toggle')));
      await settle(tester);
      expect(windowRect(tester), const Rect.fromLTWH(10, 30, 510, 470));
      expect(find.byIcon(Icons.open_in_full), findsOneWidget);
    });

    testWidgets('Doppelklick auf die Titelleiste schaltet die Größe', (
      tester,
    ) async {
      desktopView(tester);
      await pumpWindow(tester);
      final title = find.text('TESTFENSTER');
      await tester.tap(title);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(title);
      await settle(tester);
      expect(windowRect(tester).size, OverlayWindow.largeSize);
      await tester.tap(title);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(title);
      await settle(tester);
      expect(windowRect(tester).size, _initial.size);
    });

    testWidgets('Verschieben an der Titelleiste wird gespeichert', (
      tester,
    ) async {
      desktopView(tester);
      await pumpWindow(tester);
      await tester.drag(find.text('TESTFENSTER'), const Offset(200, -150));
      await settle(tester);
      final r = windowRect(tester);
      expect(r.left, greaterThan(150));
      expect(r.top, lessThan(120));
      expect(r.size, _initial.size);
      final saved = (await stored(tester, 'winTest'))!;
      expect(saved['x'], r.left.roundToDouble());
      expect(saved['y'], r.top.roundToDouble());
    });

    testWidgets('Gespeicherte Lage wird geladen und geprüft', (tester) async {
      desktopView(tester);
      SharedPreferences.setMockInitialValues({
        'winTest': jsonEncode({'x': 1000, 'y': 600, 'w': 700, 'h': 2000}),
      });
      await pumpWindow(tester);
      // Hoehe auf die Flaeche begrenzt, Lage so verschoben, dass alles sichtbar
      expect(windowRect(tester), const Rect.fromLTWH(580, 12, 700, 708));
    });

    testWidgets('Kaputter Speicherstand: Vorgabe', (tester) async {
      desktopView(tester);
      SharedPreferences.setMockInitialValues({'winTest': '{kaputt'});
      await pumpWindow(tester);
      expect(windowRect(tester), _initial);
    });
  });

  group('Handy-Vorschau / kleine Displays', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    testWidgets('Gesperrt: feste Größe, kein Umschalter, nichts gespeichert', (
      tester,
    ) async {
      desktopView(tester);
      SharedPreferences.setMockInitialValues({
        'winTest': jsonEncode({'x': 300, 'y': 10, 'w': 900, 'h': 690}),
      });
      await pumpWindow(tester, resizable: false);
      // Gespeicherte PC-Groesse wird nicht verwendet
      expect(windowRect(tester), _initial);
      expect(find.byKey(const ValueKey('overlay-size-toggle')), findsNothing);
      expect(find.byKey(const ValueKey('overlay-resize-corner')), findsNothing);
      // Doppelklick aendert nichts
      await tester.tap(find.text('TESTFENSTER'));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('TESTFENSTER'));
      await settle(tester);
      expect(windowRect(tester).size, _initial.size);
      // Verschieben geht weiterhin, wird aber nicht gespeichert
      await tester.drag(find.text('TESTFENSTER'), const Offset(100, -100));
      await settle(tester);
      expect(windowRect(tester).left, greaterThan(_initial.left + 50));
      expect(windowRect(tester).size, _initial.size);
      expect((await stored(tester, 'winTest'))!['w'], 900);
    });

    testWidgets('Automatisch aus bei Handy-Zeichenfläche', (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpWindow(tester, resizable: null);
      expect(find.byKey(const ValueKey('overlay-size-toggle')), findsNothing);
      expect(windowRect(tester).size, _initial.size);
    });
  });

  group('Im Programm', () {
    setUpAll(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => call.method == 'isRecording' ? false : null,
          );
    });

    testWidgets('SSTV, PKT und MESH: je eigene, gespeicherte Größe', (
      tester,
    ) async {
      desktopView(tester);
      final previous = FlutterError.onError;
      FlutterError.onError = (details) {
        if (details.exceptionAsString().contains('overflowed')) return;
        previous?.call(details);
      };
      addTearDown(() => FlutterError.onError = previous);
      SharedPreferences.setMockInitialValues({'channel': 11});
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
      final toggle = find.byKey(const ValueKey('overlay-size-toggle'));

      // PKT: Normalgroesse wie bisher, dann gross
      await tester.tap(find.text('PKT · CH 24'));
      await settle(tester);
      expect(windowRect(tester), _initial);
      await tester.tap(toggle);
      await settle(tester);
      expect(windowRect(tester).size, OverlayWindow.largeSize);
      expect(find.text('FUNK'), findsOneWidget);

      final close = find.descendant(
        of: find.byType(OverlayWindow),
        matching: find.byIcon(Icons.close),
      );
      await tester.tap(close);
      await settle(tester);
      expect(find.byType(OverlayWindow), findsNothing);

      // SSTV hat eigene Groesse
      await tester.tap(find.text('SSTV · CH 25'));
      await settle(tester);
      expect(windowRect(tester), const Rect.fromLTWH(10, 225, 570, 485));
      await tester.tap(close);
      await settle(tester);

      // PKT erneut: Groesse gemerkt
      await tester.tap(find.text('PKT · CH 24'));
      await settle(tester);
      expect(windowRect(tester).size, OverlayWindow.largeSize);
      await tester.tap(close);
      await settle(tester);

      // MESH unveraendert an der bisherigen Stelle
      await tester.tap(find.text('MESH'));
      await settle(tester);
      expect(windowRect(tester), const Rect.fromLTWH(10, 20, 620, 540));
      expect(toggle, findsOneWidget);
      expect((await stored(tester, 'winPacket')), {
        'x': 10.0,
        'y': 30.0,
        'w': 900.0,
        'h': 690.0,
      });
      expect(await stored(tester, 'winSstv'), isNull);
    });
  });
}
