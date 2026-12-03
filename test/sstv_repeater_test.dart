import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/services/sstv_modem.dart';
import 'package:cb_funk/services/sstv_repeater.dart';

void main() {
  late DateTime now;
  late bool busy;
  late RepeaterImage? image;
  late List<RepeaterImage> sent;
  late bool fail;
  late SstvRepeater repeater;

  setUp(() {
    now = DateTime(2026, 12, 2, 12, 0);
    busy = false;
    image = (Uint8List.fromList([1, 2, 3]), SstvMode.robot36);
    sent = <RepeaterImage>[];
    fail = false;
    repeater = SstvRepeater(
      isBusy: () => busy,
      lastImage: () => image,
      send: (i) async {
        if (fail) throw StateError('offline');
        sent.add(i);
      },
      clock: () => now,
    );
  });

  Future<void> advance(Duration d) async {
    final end = now.add(d);
    while (now.isBefore(end)) {
      now = now.add(const Duration(seconds: 15));
      await repeater.tick();
    }
  }

  test('Standardmäßig aus: sendet nie', () async {
    expect(repeater.enabled, isFalse);
    await advance(const Duration(hours: 5));
    expect(sent, isEmpty);
  });

  test(
    'Sendet im gewählten Intervall, erst nach einem vollen Intervall',
    () async {
      repeater
        ..setInterval(30)
        ..setEnabled(true);
      await advance(const Duration(minutes: 29));
      expect(sent, isEmpty);
      await advance(const Duration(minutes: 1));
      expect(sent, hasLength(1));
      expect(sent.single.$2, SstvMode.robot36);
      await advance(const Duration(minutes: 60));
      expect(sent, hasLength(3));
    },
  );

  test('Intervalle 1 h und 2 h', () async {
    repeater
      ..setInterval(120)
      ..setEnabled(true);
    await advance(const Duration(hours: 6));
    expect(sent, hasLength(3));
    repeater.setInterval(60);
    await advance(const Duration(hours: 3));
    expect(sent, hasLength(6));
    // Ungueltiges Intervall wird ignoriert
    repeater.setInterval(45);
    expect(repeater.intervalMinutes, 60);
  });

  test('Ohne empfangenes Bild wird nichts gesendet', () async {
    image = null;
    repeater
      ..setInterval(30)
      ..setEnabled(true);
    await advance(const Duration(hours: 2));
    expect(sent, isEmpty);
    expect(repeater.status, contains('noch kein empfangenes Bild'));
    // Sobald ein Bild da ist, beim naechsten Intervall
    image = (Uint8List.fromList([9]), null);
    await advance(const Duration(minutes: 30));
    expect(sent, hasLength(1));
  });

  test('Kanal belegt: wartet, sendet sofort wenn frei', () async {
    repeater
      ..setInterval(30)
      ..setEnabled(true);
    busy = true;
    await advance(const Duration(minutes: 45));
    expect(sent, isEmpty);
    expect(repeater.status, contains('wartet'));
    busy = false;
    await advance(const Duration(seconds: 15));
    expect(sent, hasLength(1));
    // Naechstes Intervall ab dieser Aussendung
    await advance(const Duration(minutes: 29));
    expect(sent, hasLength(1));
    await advance(const Duration(minutes: 1));
    expect(sent, hasLength(2));
  });

  test('Ausschalten stoppt; Fehler wird nach 1 Minute wiederholt', () async {
    repeater
      ..setInterval(30)
      ..setEnabled(true);
    fail = true;
    await advance(const Duration(minutes: 30));
    expect(repeater.status, contains('fehlgeschlagen'));
    fail = false;
    await advance(const Duration(minutes: 1));
    expect(sent, hasLength(1));
    repeater.setEnabled(false);
    await advance(const Duration(hours: 3));
    expect(sent, hasLength(1));
    expect(repeater.status, 'Repeater aus');
  });
}
