// Erzeugt einmalig das Schluesselpaar der Admins (Aufruf ueber
// tools\admin-schluessel.bat):
// - geheimer Schluessel, mit dem Passwort verschluesselt:
//   secrets\admin-schluessel.txt (nicht im Git)
// - oeffentlicher Schluessel: lib\config\moderation_config.dart
//
// Das Passwort wird nur hier eingetippt und nirgends gespeichert.
import 'dart:io';

import 'package:cb_funk/services/moderation/admin_key.dart';

const _keyPath = 'secrets/admin-schluessel.txt';
const _configPath = 'lib/config/moderation_config.dart';

String _askPassword(String prompt) {
  stdout.write(prompt);
  var hidden = false;
  try {
    stdin.echoMode = false;
    hidden = true;
  } on StdinException {
    // keine echte Konsole (z. B. Test): Eingabe bleibt sichtbar
  }
  try {
    return stdin.readLineSync() ?? '';
  } finally {
    if (hidden) stdin.echoMode = true;
    stdout.writeln();
  }
}

Never _stop(String text) {
  stdout.writeln(text);
  exit(1);
}

void main() {
  final keyFile = File(_keyPath);
  final config = File(_configPath);
  if (!config.existsSync()) _stop('Nicht gefunden: $_configPath');

  stdout.writeln('Admin-Schluessel fuer CB-Funk erzeugen');
  stdout.writeln('--------------------------------------');
  if (keyFile.existsSync()) {
    stdout.writeln(
      'Es gibt schon einen Admin-Schluessel ($_keyPath).\n'
      'Ein neuer macht den alten ungueltig: Alle Programme brauchen dann ein\n'
      'neues Setup, und bestehende Sperren gelten dort nicht mehr.\n',
    );
    stdout.write('Wirklich ersetzen? Dann NEU eintippen: ');
    if (stdin.readLineSync()?.trim() != 'NEU') _stop('Nichts geaendert.');
  }

  stdout.writeln(
    'Bitte ein Admin-Passwort ausdenken (mindestens '
    '${AdminKey.minPasswordLength} Zeichen, ohne Umlaute).\n'
    'Beim Tippen ist nichts zu sehen.',
  );
  String password;
  while (true) {
    password = _askPassword('Passwort: ');
    if (password.isEmpty) _stop('Abgebrochen, nichts geaendert.');
    if (password.codeUnits.any((c) => c < 32 || c > 126)) {
      stdout.writeln('Bitte nur Buchstaben ohne Umlaute, Ziffern, Zeichen.');
      continue;
    }
    final problem = AdminKey.passwordProblem(password);
    if (problem != null) {
      stdout.writeln(problem);
      continue;
    }
    if (_askPassword('Wiederholen: ') == password) break;
    stdout.writeln('Die Eingaben sind verschieden, bitte noch einmal.');
  }

  final source = config.readAsStringSync();
  final line = RegExp(r"static const String publicKey =\s*'[^']*';");
  if (line.allMatches(source).length != 1) {
    _stop('Zeile "publicKey" in $_configPath nicht gefunden.');
  }
  final key = AdminKey.generate();
  final text = key.encrypt(password);
  // Gegenprobe, bevor etwas geschrieben wird
  if (AdminKey.decrypt(text, password).publicKey != key.publicKey) {
    _stop('Gegenprobe fehlgeschlagen, nichts geaendert.');
  }
  keyFile.parent.createSync(recursive: true);
  if (keyFile.existsSync()) keyFile.copySync('$_keyPath.alt');
  keyFile.writeAsStringSync('$text\r\n');
  config.writeAsStringSync(
    source.replaceFirst(
      line,
      "static const String publicKey =\n      '${key.publicKey}';",
    ),
  );
  stdout.writeln(
    '\nFertig.\n'
    '- Admin-Schluessel (verschluesselt): $_keyPath\n'
    '- Oeffentlicher Schluessel eingetragen: $_configPath\n\n'
    'Weitere Admins brauchen die Zeile aus der Schluessel-Datei und das\n'
    'Passwort. Bitte auf zwei verschiedenen Wegen weitergeben.',
  );
}
