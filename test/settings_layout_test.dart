import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/settings_screen.dart';

const _sections = <String>[
  'Rufzeichen & Kanäle',
  'Audio & Schieberegler',
  'Roger-Beep & Zusatzfunktionen',
  'Live-Karte, Standort & CB-APRS',
  'Gateway – echtes CB-Funkgerät',
  'Sendetaste, Mikrofon & Gerätetasten',
];

Map<String, int> _controls() => {
  'Switch': find.byType(Switch).evaluate().length,
  'Slider': find.byType(Slider).evaluate().length,
  'Checkbox': find.byType(Checkbox).evaluate().length,
  'Radio':
      find.byIcon(Icons.radio_button_checked).evaluate().length +
      find.byIcon(Icons.radio_button_unchecked).evaluate().length,
  'Anlernen': find.text('Anlernen').evaluate().length,
  'Geraeteauswahl': find
      .byWidgetPredicate(
        (w) => w.runtimeType.toString().startsWith('DropdownButton<'),
      )
      .evaluate()
      .length,
  'Hilfe': find.text('?').evaluate().length,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (call) async => call.method == 'isRecording' ? false : null,
        );
  });

  Future<(RadioController, BuildContext)> openSettings(
    WidgetTester tester,
    Map<String, Object> stored,
  ) async {
    tester.view.physicalSize = const Size(1200, 40000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(stored);
    final radio = (await tester.runAsync(() async {
      final r = RadioController(MqttService());
      await r.loadSettings();
      return r;
    }))!;
    late BuildContext context;
    await tester.pumpWidget(
      ChangeNotifierProvider<RadioController>.value(
        value: radio,
        child: MaterialApp(
          home: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    showSettings(context);
    await settle(tester);
    return (radio, context);
  }

  testWidgets('Alle Einstellungen sind in den Kästen vollständig vorhanden', (
    tester,
  ) async {
    final (_, context) = await openSettings(tester, {'callSign': 'DK-ALPHA'});
    // Rufzeichen und Kanal immer oben
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('KANAL 11'), findsOneWidget);
    for (final title in _sections) {
      expect(find.text(title), findsOneWidget, reason: title);
    }

    final total = <String, int>{};
    for (final title in _sections) {
      await tester.tap(find.text(title));
      await settle(tester);
      expect(find.text('Zurück'), findsOneWidget);
      // Rufzeichen und Kanal bleiben auch im Kasten sichtbar
      expect(find.widgetWithText(TextField, 'DK-ALPHA'), findsOneWidget);
      expect(find.text('KANAL 11'), findsOneWidget);
      _controls().forEach((k, v) => total[k] = (total[k] ?? 0) + v);
      await tester.tap(find.text('Zurück'));
      await settle(tester);
      expect(find.text(_sections.first), findsOneWidget);
    }
    // Bestand des bisherigen Menues (Windows-Bereiche eingeschlossen), dazu
    // Map User: 1 Haken und 2 Auswahlpunkte, Equalizer: 3 Schieberegler
    expect(total, {
      'Switch': 11,
      'Slider': 9 + 3,
      'Checkbox': 1 + 1,
      'Radio': 17 + 2,
      'Anlernen': 19,
      'Geraeteauswahl': 2,
      'Hilfe': 7,
    });
    Navigator.of(context).pop();
    await settle(tester);
  });

  testWidgets('Neuinstallation: kein Rufzeichen, deutlicher Hinweis', (
    tester,
  ) async {
    final (radio, context) = await openSettings(tester, {});
    expect(radio.callSign, isEmpty);
    expect(find.text('Bitte Rufzeichen eingeben'), findsOneWidget);
    expect(
      find.textContaining('Noch kein Rufzeichen eingetragen'),
      findsOneWidget,
    );
    Navigator.of(context).pop();
    await settle(tester);
  });

  testWidgets('Update: gespeichertes Rufzeichen bleibt erhalten', (
    tester,
  ) async {
    final (radio, context) = await openSettings(tester, {
      'callSign': 'DK-ALPHA',
      'beepMode': 2,
    });
    expect(radio.callSign, 'DK-ALPHA');
    expect(radio.beepMode, 2);
    expect(find.text('DK-ALPHA'), findsOneWidget);
    expect(find.textContaining('Noch kein Rufzeichen'), findsNothing);
    Navigator.of(context).pop();
    await settle(tester);
    // Schliessen speichert, ohne das Rufzeichen zu veraendern
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
    expect(prefs.getString('callSign'), 'DK-ALPHA');
  });
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}
