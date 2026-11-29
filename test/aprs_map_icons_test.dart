import 'package:flutter_test/flutter_test.dart';
import 'package:cb_funk/ui/live_map_screen.dart';

void main() {
  test('APRS-Symbolcodes werden den Kartensymbolen zugeordnet', () {
    expect(aprsIconKindFor('-'), AprsIconKind.house);
    expect(aprsIconKindFor('>'), AprsIconKind.vehicle);
    expect(aprsIconKindFor('k'), AprsIconKind.vehicle);
    expect(aprsIconKindFor('#'), AprsIconKind.digipeater);
    expect(aprsIconKindFor('&'), AprsIconKind.digipeater);
    expect(aprsIconKindFor('n'), AprsIconKind.digipeater);
    expect(aprsIconKindFor('^'), AprsIconKind.airplane);
    expect(aprsIconKindFor("'"), AprsIconKind.airplane);
    expect(aprsIconKindFor('X'), AprsIconKind.helicopter);
    expect(aprsIconKindFor('_'), AprsIconKind.weather);
    expect(aprsIconKindFor('?'), AprsIconKind.other);
  });
}
