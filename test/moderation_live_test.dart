// Nur von Hand, braucht den echten Broker:
//   flutter test test/moderation_live_test.dart --dart-define=LIVE=true
// Nutzt ein eigenes Test-Thema und einen Wegwerf-Schluessel, die echte
// Sperrliste bleibt unberuehrt.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/services/moderation/moderation_service.dart';
import 'package:cb_funk/services/mqtt_service.dart';

const _live = bool.fromEnvironment('LIVE');
const _topic = 'cbfunk/mod/probe';
const _channel = 63;

Future<void> _until(bool Function() ok, String what) async {
  for (var i = 0; i < 200; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('Nicht erreicht: $what');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Sperren und Freigeben über den echten Broker',
    () async {
      SharedPreferences.setMockInitialValues({});
      final key = AdminKey.generate();
      final text = key.encrypt('nur fuer Tests 1');
      MqttService client(String uid, String call) {
        final m = ModerationService(publicKey: key.publicKey)..uid = uid;
        return MqttService(moderation: m, moderationTopic: _topic)
          ..localCallSign = call
          ..joinChannel(_channel);
      }

      final admin = client('cccccccccccccccc', 'TESTADMIN');
      final other = client('aaaaaaaaaaaaaaaa', 'TESTSTATION');
      var heard = 0;
      admin.audioStream.listen((_) => heard++);
      List<String> seen() =>
          admin.stationEntries('X').map((e) => e.label).toList();
      Uint8List packet() {
        final p = Uint8List(170);
        p[0] = 1;
        p[3] = _channel;
        ByteData.sublistView(p).setUint32(4, other.senderId);
        return p;
      }

      await admin.connect();
      admin.joinChannel(_channel);
      await other.connect();
      other.joinChannel(_channel);
      await _until(() => admin.state == LinkState.online, 'Admin online');
      await _until(() => seen().contains('TESTSTATION'), 'Station sichtbar');
      final sid = other.senderId;
      expect(admin.moderation.hasFixedId(sid), isTrue);
      other.publishAudio(packet());
      await _until(() => heard == 1, 'Ton kommt an');

      await admin.moderation.unlock('nur fuer Tests 1', keyText: text);
      await Future<void>.delayed(const Duration(seconds: 6));
      admin.moderation.restrict(sid, ModerationLevel.mute);
      await _until(() => !other.moderation.mayTransmit, 'Mikro gesperrt');
      expect(other.moderation.banned, isFalse);

      admin.moderation.restrict(sid, ModerationLevel.ban);
      await _until(() => other.moderation.banned, 'gesperrt');
      expect(seen(), isNot(contains('TESTSTATION')));

      // Spaet dazugekommen: bekommt die gespeicherte Liste
      final late_ = client('bbbbbbbbbbbbbbbb', 'TESTSPAET');
      await late_.connect();
      await _until(() => late_.moderation.entries.length == 1, 'gespeichert');

      admin.moderation.release(admin.moderation.entries.single);
      await _until(() => !other.moderation.banned, 'wieder frei');
      await _until(() => seen().contains('TESTSTATION'), 'wieder sichtbar');
      other.publishAudio(packet());
      await _until(() => heard == 2, 'Ton wieder da');

      // Test-Thema aufraeumen (ohne Schluessel stellt niemand wieder her)
      admin.moderation.forgetAdminKey();
      admin.moderation.publisher!(Uint8List(0));
      await Future<void>.delayed(const Duration(seconds: 1));
      for (final s in [admin, other, late_]) {
        s.dispose();
      }
    },
    skip: _live ? false : 'nur mit --dart-define=LIVE=true',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
