import 'package:flutter/services.dart';

/// Vollbild unter Android: Status- und Navigationsleiste aus (mit Wischen
/// vom Rand kurz einblendbar) bzw. wieder normal sichtbar.
class AndroidFullscreen {
  AndroidFullscreen._();

  static Future<void> apply(bool on) async {
    try {
      if (on) {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      } else {
        await SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.manual,
          overlays: SystemUiOverlay.values,
        );
      }
    } catch (_) {
      // Ohne Vollbild geht es auch: nur die Leisten bleiben sichtbar
    }
  }
}
