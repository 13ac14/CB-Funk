import 'dart:io';

import 'package:flutter/foundation.dart';

/// Welche Plattform-Variante der App laeuft.
///
/// Windows bleibt die Referenz; Android bekommt dieselben Funktionen (ohne
/// SDR) mit eigener Oberflaeche im Hochformat.
class AppPlatform {
  AppPlatform._();

  /// Nur fuer Tests: Android-Oberflaeche auf dem Entwicklungs-PC zeigen
  @visibleForTesting
  static bool? androidOverride;

  /// Android-App (Hochformat, Funktionen wie Windows ohne SDR)
  static bool get android => androidOverride ?? Platform.isAndroid;

  /// Funktionen, die es unter Windows und Android gibt (CB 2, APRS,
  /// Map User, Standort, SSTV, PKT, MESH)
  static bool get fullFeatures => Platform.isWindows || android;

  /// Name des Systems in Meldungen ("Windows-Standortdienste …")
  static String get systemName => android ? 'Android' : 'Windows';
}
