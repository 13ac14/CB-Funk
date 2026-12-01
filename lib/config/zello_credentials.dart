/// Zello-Entwicklerzugang fuer zello.io (Issuer und RS256-Private-Key).
///
/// Die Werte stehen bewusst NICHT im Quellcode/Git: Sie werden beim Bauen
/// aus secrets/zello.json eingebunden (siehe installer/build_installer.bat,
/// --dart-define-from-file) und sind damit fest im Programm enthalten.
class ZelloCredentials {
  ZelloCredentials._();

  /// "Issuer" aus dem Zello-Entwicklerportal
  static const String issuer = String.fromEnvironment('ZELLO_ISSUER');

  /// Private Key (PKCS#8, Base64-Inhalt der PEM-Datei)
  static const String privateKey = String.fromEnvironment('ZELLO_PRIVATE_KEY');

  static bool get available => issuer.isNotEmpty && privateKey.isNotEmpty;
}
