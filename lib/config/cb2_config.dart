/// CB 2: Die Zugangsdaten (Adresse, Benutzer, Passwort) stehen weder im
/// Quellcode noch im Programm. Der Admin veroeffentlicht sie einmal ueber
/// CB 1, jedes Programm holt sie sich dort selbst (siehe Cb2ConfigStore).
class Cb2Config {
  Cb2Config._();

  /// Schluessel (Base64, 32 Byte), mit dem die veroeffentlichten Daten
  /// verschluesselt sind. Kommt beim Bauen aus secrets/cb2_key.json, siehe
  /// installer/build_installer.bat. Datei gut aufheben: Mit einem anderen
  /// Schluessel koennen aeltere Programme neue Daten nicht mehr lesen.
  static const String key = String.fromEnvironment('CB2_KEY');
}
