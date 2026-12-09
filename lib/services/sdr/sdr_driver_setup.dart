import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Ergebnis von "USB-Treiber jetzt einrichten"
enum ZadigLaunch {
  /// tools\zadig.exe laeuft (Windows hat nach Administratorrechten gefragt)
  started,

  /// Administrator-Abfrage abgelehnt
  cancelled,

  /// zadig.exe fehlt: offizielle Seite im Browser geoeffnet
  website,

  /// Weder Zadig noch Browser liessen sich oeffnen
  failed,
}

/// Startet das mitinstallierte Zadig (WinUSB-Treiber fuer den RTL-SDR).
/// Zadig verlangt Administratorrechte - deshalb ueber ShellExecute, damit
/// Windows die Abfrage (UAC) zeigt. Process.start koennte das nicht.
class SdrDriverSetup {
  SdrDriverSetup({String? programDir, ShellOpen? shellOpen})
    : programDir = programDir ?? File(Platform.resolvedExecutable).parent.path,
      _shellOpen = shellOpen ?? _shellExecute;

  static const String website = 'https://zadig.akeo.ie/';

  /// Ordner von cb_funk.exe
  final String programDir;
  final ShellOpen _shellOpen;

  /// Pfad zu tools\zadig.exe (mitinstalliert)
  String get zadigPath =>
      '$programDir${Platform.pathSeparator}tools'
      '${Platform.pathSeparator}zadig.exe';

  bool get zadigAvailable => File(zadigPath).existsSync();

  ZadigLaunch launch() {
    if (zadigAvailable) {
      final rc = _shellOpen(zadigPath);
      if (rc > 32) return ZadigLaunch.started;
      // SE_ERR_ACCESSDENIED: Administrator-Abfrage abgebrochen
      if (rc == 5) return ZadigLaunch.cancelled;
    }
    return _shellOpen(website) > 32 ? ZadigLaunch.website : ZadigLaunch.failed;
  }

  static int _shellExecute(String target) {
    if (!Platform.isWindows) return 0;
    final shell = DynamicLibrary.open('shell32.dll');
    final exec = shell
        .lookupFunction<
          IntPtr Function(
            IntPtr,
            Pointer<Utf16>,
            Pointer<Utf16>,
            Pointer<Utf16>,
            Pointer<Utf16>,
            Int32,
          ),
          int Function(
            int,
            Pointer<Utf16>,
            Pointer<Utf16>,
            Pointer<Utf16>,
            Pointer<Utf16>,
            int,
          )
        >('ShellExecuteW');
    final verb = 'open'.toNativeUtf16();
    final file = target.toNativeUtf16();
    try {
      const swShowNormal = 1;
      return exec(0, verb, file, nullptr, nullptr, swShowNormal);
    } finally {
      calloc.free(verb);
      calloc.free(file);
    }
  }
}

/// Oeffnet eine Datei oder Adresse; Rueckgabe wie ShellExecuteW (> 32 = ok)
typedef ShellOpen = int Function(String target);
