/// Echte Funkfrequenzen der 80 deutschen CB-Kanaele fuer den SDR-Empfang.
///
/// Kanal 1-40: CEPT-Raster 26,965-27,405 MHz mit den bekannten Luecken
/// (u. a. 26,995/27,045/27,095 ... und der Tausch 23/24/25).
/// Kanal 41-80: nationale Kanaele lueckenlos im 10-kHz-Raster
/// 26,565-26,955 MHz (Allgemeinzuteilung Vfg. 21/2021).
///
/// Bewusst getrennt von `CbChannels` (Anzeige im Internet-Funkbetrieb), damit
/// sich dort nichts aendert.
class CbRfChannels {
  CbRfChannels._();

  static const int count = 80;

  static const List<int> _cept = [
    26965000, 26975000, 26985000, 27005000, 27015000, //  1- 5
    27025000, 27035000, 27055000, 27065000, 27075000, //  6-10
    27085000, 27105000, 27115000, 27125000, 27135000, // 11-15
    27155000, 27165000, 27175000, 27185000, 27205000, // 16-20
    27215000, 27225000, 27255000, 27235000, 27245000, // 21-25
    27265000, 27275000, 27285000, 27295000, 27305000, // 26-30
    27315000, 27325000, 27335000, 27345000, 27355000, // 31-35
    27365000, 27375000, 27385000, 27395000, 27405000, // 36-40
  ];

  /// Unterste und oberste Kanalfrequenz (Kanal 41 bzw. 40)
  static const int lowestHz = 26565000;
  static const int highestHz = 27405000;

  /// Frequenz in Hz fuer Kanal 1-80; ausserhalb: ArgumentError
  static int hz(int channel) {
    if (channel < 1 || channel > count) {
      throw ArgumentError.value(channel, 'channel', 'nur Kanal 1-80');
    }
    if (channel <= 40) return _cept[channel - 1];
    return lowestHz + (channel - 41) * 10000;
  }

  /// "27,185 MHz"
  static String label(int channel) {
    final khz = hz(channel) ~/ 1000;
    final mhz = khz ~/ 1000;
    return '$mhz,${(khz % 1000).toString().padLeft(3, '0')} MHz';
  }

  /// Alle Kanaele nach Frequenz sortiert (41 ... 80, 1 ... 40)
  static List<int> get byFrequency {
    final list = List<int>.generate(count, (i) => i + 1);
    list.sort((a, b) => hz(a).compareTo(hz(b)));
    return list;
  }

  /// Auf Kanal 41-80 ist nur FM zugelassen (AM/SSB nur auf 1-40).
  /// Fuer den Empfang ohne Bedeutung; Grundlage fuer eine spaetere Sendesperre.
  static bool amSsbAllowed(int channel) => channel >= 1 && channel <= 40;
}
