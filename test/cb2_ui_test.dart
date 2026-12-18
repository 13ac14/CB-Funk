import 'package:cb_funk/services/cb2/cb2_settings.dart';
import 'package:cb_funk/services/moderation/moderation_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';
import 'package:cb_funk/state/radio_controller.dart';
import 'package:cb_funk/ui/cb2_server_dialog.dart';
import 'package:cb_funk/ui/widgets/net_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _password = 'nur fuer Tests 1';

class _OfflineMqtt extends MqttService {
  _OfflineMqtt({super.moderation});
  @override
  Future<void> connect() async {}
  @override
  Future<void> reconnectIfDisconnected({bool force = false}) async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // Kein Mikrofon in der Testumgebung
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (_) async => null,
        );
  });

  testWidgets('NETZ: beide Tasten melden ihr Netz', (tester) async {
    final chosen = <FunkNet>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 154,
            child: NetSwitch(
              network: FunkNet.cb1,
              link: LinkState.online,
              power: true,
              onSelect: chosen.add,
            ),
          ),
        ),
      ),
    );
    expect(find.text('NETZ'), findsOneWidget);
    await tester.tap(find.text('CB 2'));
    await tester.tap(find.text('CB 1'));
    expect(chosen, [FunkNet.cb2, FunkNet.cb1]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('CB 2 ohne Serverdaten: Hinweis, CB 1 bleibt', (tester) async {
    await tester.runAsync(() async {
      final radio = RadioController(_OfflineMqtt());
      expect(await radio.selectNetwork(FunkNet.cb2), contains('Serverdaten'));
      expect(radio.network, FunkNet.cb1);
    });
  });

  testWidgets('Umschalten beendet die Sendung, SSTV/PKT nur auf CB 1', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await Cb2Settings.save(
        const Cb2Server(url: 'ws://127.0.0.1:1', user: '', password: ''),
        0,
      );
      final radio = RadioController(_OfflineMqtt())..channel = 25;
      radio.transmitting = true;
      expect(await radio.selectNetwork(FunkNet.cb2), isNull);
      expect(radio.transmitting, isFalse);
      expect(radio.network, FunkNet.cb2);
      expect(radio.channel, 25);
      await expectLater(
        radio.transmitDigitalAudio(
          mode: 6,
          requiredChannel: 25,
          frames: const Stream.empty(),
        ),
        throwsA(
          isA<StateError>().having((e) => e.message, 'Text', contains('CB 1')),
        ),
      );
      expect(await radio.selectNetwork(FunkNet.cb1), isNull);
      expect(radio.network, FunkNet.cb1);
    });
  });

  testWidgets('Serverdaten nur nach Admin-Freischaltung', (tester) async {
    late RadioController radio;
    await tester.runAsync(() async {
      final key = AdminKey.generate();
      final moderation = ModerationService(publicKey: key.publicKey);
      radio = RadioController(_OfflineMqtt(moderation: moderation));
      await Cb2Settings.save(
        const Cb2Server(url: 'wss://alt.invalid', user: 'u', password: 'altes'),
        0,
      );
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
      Future<void> open() async {
        await tester.tap(find.text('auf'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await open();
      expect(find.byType(Cb2ServerDialog), findsNothing);

      await moderation.unlock(_password, keyText: key.encrypt(_password));
      await open();
      expect(find.byType(Cb2ServerDialog), findsOneWidget);
      expect(find.text('altes'), findsNothing, reason: 'Passwort verdeckt');

      await tester.enterText(
        find.byKey(const ValueKey('cb2-url')),
        'https://falsch.invalid',
      );
      await tester.tap(find.text('Nur auf diesem PC'));
      await tester.pump();
      expect(find.textContaining('wss://'), findsWidgets);
      expect(find.byType(Cb2ServerDialog), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('cb2-url')),
        'wss://neu.invalid/mqtt',
      );
      await tester.tap(find.text('Nur auf diesem PC'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      final saved = (await Cb2Settings.load(0))!;
      expect((saved.url, saved.password), ('wss://neu.invalid/mqtt', 'altes'));
    });
  });
}
