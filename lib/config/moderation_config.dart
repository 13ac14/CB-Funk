/// Oeffentlicher Schluessel der Admins (ECDSA P-256, Base64 des Punktes).
///
/// Er kann nur PRUEFEN, ob eine Sperrliste von einem Admin stammt, und darf
/// deshalb oeffentlich sein. Der geheime Schluessel liegt nur bei den Admins
/// (verschluesselt mit dem Admin-Passwort, siehe tools\admin-schluessel.bat).
/// Leer = Moderation abgeschaltet, Sperrlisten werden ignoriert.
class ModerationConfig {
  ModerationConfig._();

  /// Wird von tools/admin_key.dart eingetragen
  static const String publicKey =
      'Av2eTM0ufGG4EfRXiixluEbAHNsPe5U02fWP56qPrtM1';
}
