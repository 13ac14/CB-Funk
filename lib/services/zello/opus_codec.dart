import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Opus ueber die opus.dll, die flutter_soloud ohnehin im Programmordner
/// mitliefert (keine zusaetzliche Abhaengigkeit).
class OpusLibrary {
  OpusLibrary._(DynamicLibrary lib)
    : _encoderCreate = lib
          .lookupFunction<
            Pointer<Void> Function(Int32, Int32, Int32, Pointer<Int32>),
            Pointer<Void> Function(int, int, int, Pointer<Int32>)
          >('opus_encoder_create'),
      _encode = lib
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Pointer<Int16>,
              Int32,
              Pointer<Uint8>,
              Int32,
            ),
            int Function(
              Pointer<Void>,
              Pointer<Int16>,
              int,
              Pointer<Uint8>,
              int,
            )
          >('opus_encode'),
      _encoderDestroy = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('opus_encoder_destroy'),
      _encoderControl = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32, VarArgs<(Int32,)>),
            int Function(Pointer<Void>, int, int)
          >('opus_encoder_ctl'),
      _decoderCreate = lib
          .lookupFunction<
            Pointer<Void> Function(Int32, Int32, Pointer<Int32>),
            Pointer<Void> Function(int, int, Pointer<Int32>)
          >('opus_decoder_create'),
      _decode = lib
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Pointer<Uint8>,
              Int32,
              Pointer<Int16>,
              Int32,
              Int32,
            ),
            int Function(
              Pointer<Void>,
              Pointer<Uint8>,
              int,
              Pointer<Int16>,
              int,
              int,
            )
          >('opus_decode'),
      _decoderDestroy = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('opus_decoder_destroy');

  /// Pfad der DLL (Tests koennen einen absoluten Pfad setzen)
  /// Android: libopus.so liefert flutter_soloud mit
  static String path = Platform.isAndroid ? 'libopus.so' : 'opus.dll';
  static OpusLibrary? _instance;

  /// Laedt die Bibliothek; wirft, wenn opus.dll fehlt.
  static OpusLibrary get instance =>
      _instance ??= OpusLibrary._(DynamicLibrary.open(path));

  final Pointer<Void> Function(int, int, int, Pointer<Int32>) _encoderCreate;
  final int Function(Pointer<Void>, Pointer<Int16>, int, Pointer<Uint8>, int)
  _encode;
  final void Function(Pointer<Void>) _encoderDestroy;
  final int Function(Pointer<Void>, int, int) _encoderControl;
  final Pointer<Void> Function(int, int, Pointer<Int32>) _decoderCreate;
  final int Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Int16>,
    int,
    int,
  )
  _decode;
  final void Function(Pointer<Void>) _decoderDestroy;
}

/// Mono-Opus-Encoder fuer Sprache.
class OpusEncoder {
  OpusEncoder(this.sampleRate, {int application = voip, int? bitrate})
    : _opus = OpusLibrary.instance {
    final error = calloc<Int32>();
    try {
      _state = _opus._encoderCreate(sampleRate, 1, application, error);
      if (_state == nullptr || error.value != 0) {
        throw StateError(
          'Opus-Encoder nicht verfügbar (Fehler ${error.value})',
        );
      }
      if (bitrate != null) {
        _opus._encoderControl(_state, _setBitrate, bitrate);
      }
    } finally {
      calloc.free(error);
    }
  }

  static const int voip = 2048;
  static const int _setBitrate = 4002;

  final int sampleRate;
  final OpusLibrary _opus;
  late final Pointer<Void> _state;
  bool _closed = false;

  /// Kodiert genau einen Rahmen (z. B. 960 Samples = 60 ms bei 16 kHz).
  Uint8List encode(Int16List pcm) {
    if (_closed) throw StateError('Opus-Encoder geschlossen');
    final input = calloc<Int16>(pcm.length);
    final output = calloc<Uint8>(4000);
    try {
      input.asTypedList(pcm.length).setAll(0, pcm);
      final bytes = _opus._encode(_state, input, pcm.length, output, 4000);
      if (bytes < 0) throw StateError('Opus-Kodierung fehlgeschlagen ($bytes)');
      return Uint8List.fromList(output.asTypedList(bytes));
    } finally {
      calloc.free(input);
      calloc.free(output);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _opus._encoderDestroy(_state);
  }
}

/// Mono-Opus-Decoder. Opus kann unabhaengig von der Senderate direkt mit
/// 8 kHz dekodieren (passend zum CB-Netz).
class OpusDecoder {
  OpusDecoder(this.sampleRate) : _opus = OpusLibrary.instance {
    final error = calloc<Int32>();
    try {
      _state = _opus._decoderCreate(sampleRate, 1, error);
      if (_state == nullptr || error.value != 0) {
        throw StateError(
          'Opus-Decoder nicht verfügbar (Fehler ${error.value})',
        );
      }
    } finally {
      calloc.free(error);
    }
  }

  final int sampleRate;
  final OpusLibrary _opus;
  late final Pointer<Void> _state;
  bool _closed = false;

  /// Dekodiert ein Opus-Paket (bis 120 ms) zu 16-Bit-PCM.
  Int16List decode(Uint8List packet) {
    if (_closed) throw StateError('Opus-Decoder geschlossen');
    final maxSamples = sampleRate * 120 ~/ 1000;
    final input = calloc<Uint8>(packet.isEmpty ? 1 : packet.length);
    final output = calloc<Int16>(maxSamples);
    try {
      input.asTypedList(packet.length).setAll(0, packet);
      final samples = _opus._decode(
        _state,
        input,
        packet.length,
        output,
        maxSamples,
        0,
      );
      if (samples < 0) {
        throw StateError('Opus-Dekodierung fehlgeschlagen ($samples)');
      }
      return Int16List.fromList(output.asTypedList(samples));
    } finally {
      calloc.free(input);
      calloc.free(output);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _opus._decoderDestroy(_state);
  }
}
