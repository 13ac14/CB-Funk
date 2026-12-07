import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/main.dart' show DesktopCanvas;
import 'package:cb_funk/services/meshtastic/mesh_history.dart';
import 'package:cb_funk/services/meshtastic/mesh_mqtt.dart';
import 'package:cb_funk/services/meshtastic/mesh_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/meshtastic_overlay.dart';
import 'package:cb_funk/ui/radio_screen.dart';
import 'package:cb_funk/ui/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  testWidgets('Taste MESH öffnet/schließt das Fenster, Funkkanal bleibt', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Bekannter 5-px-Ueberlauf der MIC-Karte in der Testschrift (besteht
    // unabhaengig von Meshtastic) soll diesen Test nicht stoeren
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
    // Bestehende Tasten weiterhin da
    expect(find.text('SSTV · CH 25'), findsOneWidget);
    expect(find.text('PKT · CH 24'), findsOneWidget);
    expect(find.text('MESH'), findsOneWidget);
    expect(find.byType(MeshtasticOverlay), findsNothing);

    await tester.tap(find.text('MESH'));
    await settle(tester);
    expect(find.byType(MeshtasticOverlay), findsOneWidget);
    // Fenster verdeckt die Tastenreihe nicht
    expect(
      tester
          .getRect(find.byType(MeshtasticOverlay))
          .overlaps(tester.getRect(find.text('MESH'))),
      isFalse,
    );
    expect(find.text('Noch keine Node-IP eingetragen'), findsOneWidget);
    // Funkbetrieb unberuehrt (kein Kanalwechsel wie bei SSTV/Packet)
    expect(radio.channel, 11);

    await tester.tap(find.text('MESH'));
    await settle(tester);
    expect(find.byType(MeshtasticOverlay), findsNothing);
    expect(radio.channel, 11);
  });

  testWidgets('Fenster: Eingabe, Bytezähler, Senden erst mit Verbindung', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('cbfunk_meshui_'),
    ))!;
    final mesh = MeshService(history: MeshHistory(directory: dir));
    await tester.runAsync(mesh.load);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [MeshtasticOverlay(service: mesh, onClose: () {})],
          ),
        ),
      ),
    );
    await settle(tester);
    expect(find.text('Erst mit der Node verbinden'), findsOneWidget);
    // Ohne IP ist VERBINDEN gesperrt
    final connect = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'VERBINDEN'),
    );
    expect(connect.onPressed, isNull);
    await tester.enterText(find.byType(TextField).first, '192.168.178.135');
    await tester.pump();
    expect(mesh.host, '192.168.178.135');
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'VERBINDEN'),
          )
          .onPressed,
      isNotNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'SENDEN'))
          .onPressed,
      isNull,
    );
    mesh.dispose();
    await tester.runAsync(() => dir.delete(recursive: true));
  });

  testWidgets('Umschalten auf MQTT: Broker, Einstellungen, Prüfung', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'callSign': 'DO1ABC'});
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('cbfunk_meshui_'),
    ))!;
    final mesh = MeshService(
      history: MeshHistory(directory: dir),
      protectSecret: (s) => 'p:$s',
      unprotectSecret: (s) => s.startsWith('p:') ? s.substring(2) : '',
    );
    await tester.runAsync(mesh.load);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [MeshtasticOverlay(service: mesh, onClose: () {})],
          ),
        ),
      ),
    );
    await settle(tester);
    expect(find.text('IM NETZ SUCHEN'), findsOneWidget);
    expect(find.text('NODE'), findsOneWidget);

    await tester.tap(find.text('MQTT (UNTERWEGS)'));
    await settle(tester);
    expect(mesh.mode, MeshMode.mqtt);
    expect(find.text('BROKER'), findsOneWidget);
    expect(find.text('IM NETZ SUCHEN'), findsNothing);
    expect(find.text(MeshMqttSettings.defaultHost), findsOneWidget);
    expect(find.textContaining('MESHTASTIC · MQTT'), findsOneWidget);
    // Mit dem oeffentlichen LongFast ist alles fuer VERBINDEN da
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'VERBINDEN'),
          )
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.text('EINSTELLUNGEN'));
    await settle(tester);
    expect(find.text('HAUPTTHEMA'), findsOneWidget);
    expect(find.textContaining('!'), findsWidgets); // eigene Kennung
    // Kanal hinzufuegen, ungueltigen Schluessel eintragen
    await tester.tap(find.text('+ KANAL'));
    await settle(tester);
    final name1 = find.byKey(const ValueKey('mqtt-channel-name-1'));
    final psk1 = find.byKey(const ValueKey('mqtt-channel-psk-1'));
    // Einstellungsliste scrollt; Zeile erst sichtbar machen
    await tester.dragUntilVisible(
      psk1,
      find.byType(ListView),
      const Offset(0, -60),
    );
    await settle(tester);
    await tester.enterText(name1, 'Funknetz-d');
    await tester.enterText(psk1, 'kein base64!');
    await tester.tap(find.text('SPEICHERN'));
    await settle(tester);
    expect(find.textContaining('kein gültiges Base64'), findsOneWidget);
    expect(mesh.mqtt.channels, hasLength(1)); // nichts uebernommen

    await tester.enterText(
      psk1,
      'ZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXp7fH1+f4CBgoM=',
    );
    await tester.tap(find.text('SPEICHERN'));
    await settle(tester);
    expect(find.text('SPEICHERN'), findsNothing); // Feld geschlossen
    expect(mesh.mqtt.channels.map((c) => c.name), ['LongFast', 'Funknetz-d']);
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
    expect(prefs.getString('meshMqtt'), contains('p:ZGVmZ2'));

    // Zurueck ins Heimnetz
    await tester.tap(find.text('HEIMNETZ (WLAN)'));
    await settle(tester);
    expect(mesh.mode, MeshMode.wlan);
    expect(find.text('IM NETZ SUCHEN'), findsOneWidget);
    mesh.dispose();
    await tester.runAsync(() => dir.delete(recursive: true));
  });
}
