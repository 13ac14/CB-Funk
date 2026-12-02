import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/services/packet_radio_modem.dart';

void main() {
  test('Rufzeichen mit SSID werden erkannt, ungültige abgelehnt', () {
    expect(PacketRadioModem.parseCallSign('dh9yap-2'), ('DH9YAP', 2));
    expect(PacketRadioModem.parseCallSign('DB0XYZ-15'), ('DB0XYZ', 15));
    expect(PacketRadioModem.parseCallSign('CQ'), ('CQ', 0));
    expect(PacketRadioModem.parseCallSign(' 13CB5 '), ('13CB5', 0));
    for (final bad in [
      'DH9YAP-16',
      'ABCDEFG',
      'DK-ALPHA',
      'DH9YAP-',
      '',
      '-2',
    ]) {
      expect(PacketRadioModem.parseCallSign(bad), isNull, reason: bad);
    }
    expect(
      () => PacketRadioModem.encodeFrame(from: 'DK-ALPHA', to: 'CQ', text: 'x'),
      throwsArgumentError,
    );
  });

  test('AX.25-2.0-Adressfeld: Zeichen, SSID, Befehlsbits, Endmarke', () {
    final frame = PacketRadioModem.encodeFrame(
      from: 'DH9YAP-2',
      to: 'CQ',
      text: 'x',
    );
    // Ziel "CQ    ", SSID 0, C=1 (Befehl), nicht letzte Adresse
    expect(frame.sublist(0, 7), [0x86, 0xA2, 0x40, 0x40, 0x40, 0x40, 0xE0]);
    // Absender "DH9YAP", SSID 2, C=0, letzte Adresse (E=1)
    expect(frame.sublist(7, 14), [
      'D'.codeUnitAt(0) << 1,
      'H'.codeUnitAt(0) << 1,
      '9'.codeUnitAt(0) << 1,
      'Y'.codeUnitAt(0) << 1,
      'A'.codeUnitAt(0) << 1,
      'P'.codeUnitAt(0) << 1,
      0x60 | (2 << 1) | 1,
    ]);
    // UI-Rahmen, kein Layer 3
    expect(frame[14], 0x03);
    expect(frame[15], 0xF0);
  });

  test('SSID übersteht Senden und Empfangen', () {
    final pcm = PacketRadioModem.modulate(
      from: 'DH9YAP-2',
      to: 'DB0XYZ-15',
      text: 'Hallo mit SSID',
    );
    final message = PacketRadioModem.decodePcm(pcm)!;
    expect(message.from, 'DH9YAP-2');
    expect(message.to, 'DB0XYZ-15');
    expect(message.text, 'Hallo mit SSID');

    final plain = PacketRadioModem.decodePcm(
      PacketRadioModem.modulate(from: 'DH9YAP', to: 'CQ', text: 'ohne'),
    )!;
    expect(plain.from, 'DH9YAP');
    expect(plain.to, 'CQ');
  });

  test('Vorlauf einstellbar: 300 ms Standard, 500 ms länger', () {
    expect(PacketRadioModem.defaultLeadIn, const Duration(milliseconds: 300));
    // 300 ms * 1200 Bit/s = 360 Bit = 45 Flags; 500 ms = 75 Flags
    expect(PacketRadioModem.leadInFlags(const Duration(milliseconds: 300)), 45);
    expect(PacketRadioModem.leadInFlags(const Duration(milliseconds: 500)), 75);
    Iterable<int> pcm(int ms) => PacketRadioModem.modulate(
      from: 'DH9YAP',
      to: 'CQ',
      text: 'Vorlauf',
      leadIn: Duration(milliseconds: ms),
    );
    // 200 ms mehr Vorlauf = 1600 Samples bei 8 kHz
    expect(pcm(500).length - pcm(300).length, closeTo(1600, 7));
    for (final ms in [300, 400, 500]) {
      final message = PacketRadioModem.decodePcm(
        PacketRadioModem.modulate(
          from: 'DH9YAP',
          to: 'CQ',
          text: 'Vorlauf $ms',
          leadIn: Duration(milliseconds: ms),
        ),
      );
      expect(message?.text, 'Vorlauf $ms');
    }
  });
}
