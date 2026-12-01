// Windows: Geheimnisse (Passwort, Token) mit DPAPI verschluesseln.
// Nur das eigene Windows-Benutzerkonto kann sie wieder entschluesseln.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptNative =
    Int32 Function(
      Pointer<_DataBlob>,
      Pointer<Utf16>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_DataBlob>,
    );
typedef _CryptDart =
    int Function(
      Pointer<_DataBlob>,
      Pointer<Utf16>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_DataBlob>,
    );
typedef _UnprotectNative =
    Int32 Function(
      Pointer<_DataBlob>,
      Pointer<Pointer<Utf16>>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_DataBlob>,
    );
typedef _UnprotectDart =
    int Function(
      Pointer<_DataBlob>,
      Pointer<Pointer<Utf16>>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_DataBlob>,
    );

class WinSecret {
  WinSecret._();

  static const String _prefix = 'dpapi:';
  static const int _uiForbidden = 0x1;

  static final DynamicLibrary _crypt32 = DynamicLibrary.open('crypt32.dll');
  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _CryptDart _protect = _crypt32
      .lookupFunction<_CryptNative, _CryptDart>('CryptProtectData');
  static final _UnprotectDart _unprotect = _crypt32
      .lookupFunction<_UnprotectNative, _UnprotectDart>('CryptUnprotectData');
  static final int Function(Pointer<Void>) _localFree = _kernel32
      .lookupFunction<
        IntPtr Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('LocalFree');

  /// Verschluesselt einen Text; null, wenn das nicht moeglich ist (dann
  /// soll der Wert nicht gespeichert werden).
  static String? protect(String plain) {
    if (!Platform.isWindows) return null;
    if (plain.isEmpty) return '';
    final bytes = utf8.encode(plain);
    final result = _run(Uint8List.fromList(bytes), encrypt: true);
    return result == null ? null : '$_prefix${base64Encode(result)}';
  }

  /// Entschluesselt einen mit [protect] gespeicherten Wert; '' bei Fehler.
  static String unprotect(String stored) {
    if (!Platform.isWindows || !stored.startsWith(_prefix)) return '';
    try {
      final data = base64Decode(stored.substring(_prefix.length));
      final result = _run(data, encrypt: false);
      return result == null ? '' : utf8.decode(result);
    } catch (_) {
      return '';
    }
  }

  static Uint8List? _run(Uint8List data, {required bool encrypt}) {
    final input = calloc<_DataBlob>();
    final output = calloc<_DataBlob>();
    final buffer = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    try {
      buffer.asTypedList(data.length).setAll(0, data);
      input.ref
        ..cbData = data.length
        ..pbData = buffer;
      final ok = encrypt
          ? _protect(
              input,
              nullptr,
              nullptr,
              nullptr,
              nullptr,
              _uiForbidden,
              output,
            )
          : _unprotect(
              input,
              nullptr,
              nullptr,
              nullptr,
              nullptr,
              _uiForbidden,
              output,
            );
      if (ok == 0) return null;
      final result = Uint8List.fromList(
        output.ref.pbData.asTypedList(output.ref.cbData),
      );
      _localFree(output.ref.pbData.cast());
      return result;
    } finally {
      calloc.free(buffer);
      calloc.free(input);
      calloc.free(output);
    }
  }
}
