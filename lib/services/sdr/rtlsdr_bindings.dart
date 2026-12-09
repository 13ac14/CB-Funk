import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Rueckruf von rtlsdr_read_async: (Puffer, Laenge, Kontext)
typedef RtlReadCallbackN = Void Function(Pointer<Uint8>, Uint32, Pointer<Void>);

/// Anbindung an rtlsdr.dll (RTL-SDR Blog / osmocom librtlsdr).
/// Wird nur geladen, wenn der SDR-Empfang benutzt wird.
class RtlSdrLib {
  RtlSdrLib._(DynamicLibrary lib)
    : deviceCount = lib.lookupFunction<Uint32 Function(), int Function()>(
        'rtlsdr_get_device_count',
      ),
      deviceName = lib
          .lookupFunction<
            Pointer<Utf8> Function(Uint32),
            Pointer<Utf8> Function(int)
          >('rtlsdr_get_device_name'),
      deviceUsbStrings = lib
          .lookupFunction<
            Int32 Function(Uint32, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
            int Function(int, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
          >('rtlsdr_get_device_usb_strings'),
      open = lib
          .lookupFunction<
            Int32 Function(Pointer<Pointer<Void>>, Uint32),
            int Function(Pointer<Pointer<Void>>, int)
          >('rtlsdr_open'),
      close = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('rtlsdr_close'),
      setCenterFreq = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_center_freq'),
      setSampleRate = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_sample_rate'),
      setFreqCorrection = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_freq_correction'),
      tunerType = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('rtlsdr_get_tuner_type'),
      tunerGains = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Int32>),
            int Function(Pointer<Void>, Pointer<Int32>)
          >('rtlsdr_get_tuner_gains'),
      setTunerGainMode = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_tuner_gain_mode'),
      setTunerGain = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_tuner_gain'),
      setAgcMode = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_agc_mode'),
      setDirectSampling = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_direct_sampling'),
      setBiasTee = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('rtlsdr_set_bias_tee'),
      resetBuffer = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('rtlsdr_reset_buffer'),
      readAsync = lib
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Pointer<NativeFunction<RtlReadCallbackN>>,
              Pointer<Void>,
              Uint32,
              Uint32,
            ),
            int Function(
              Pointer<Void>,
              Pointer<NativeFunction<RtlReadCallbackN>>,
              Pointer<Void>,
              int,
              int,
            )
          >('rtlsdr_read_async'),
      cancelAsync = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('rtlsdr_cancel_async');

  static const String fileName = 'rtlsdr.dll';

  /// Laedt rtlsdr.dll (neben der exe); null, wenn sie fehlt oder unbrauchbar ist
  static RtlSdrLib? load() {
    try {
      return RtlSdrLib._(DynamicLibrary.open(fileName));
    } catch (_) {
      return null;
    }
  }

  final int Function() deviceCount;
  final Pointer<Utf8> Function(int) deviceName;
  final int Function(int, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
  deviceUsbStrings;
  final int Function(Pointer<Pointer<Void>>, int) open;
  final int Function(Pointer<Void>) close;
  final int Function(Pointer<Void>, int) setCenterFreq;
  final int Function(Pointer<Void>, int) setSampleRate;
  final int Function(Pointer<Void>, int) setFreqCorrection;
  final int Function(Pointer<Void>) tunerType;
  final int Function(Pointer<Void>, Pointer<Int32>) tunerGains;
  final int Function(Pointer<Void>, int) setTunerGainMode;
  final int Function(Pointer<Void>, int) setTunerGain;
  final int Function(Pointer<Void>, int) setAgcMode;
  final int Function(Pointer<Void>, int) setDirectSampling;
  final int Function(Pointer<Void>, int) setBiasTee;
  final int Function(Pointer<Void>) resetBuffer;
  final int Function(
    Pointer<Void>,
    Pointer<NativeFunction<RtlReadCallbackN>>,
    Pointer<Void>,
    int,
    int,
  )
  readAsync;
  final int Function(Pointer<Void>) cancelAsync;

  /// Angeschlossene RTL-SDR-Sticks (Index, Name, Hersteller, Produkt, Serie)
  List<RtlStickInfo> sticks() {
    final result = <RtlStickInfo>[];
    final n = deviceCount();
    final m = calloc<Uint8>(256).cast<Utf8>();
    final p = calloc<Uint8>(256).cast<Utf8>();
    final s = calloc<Uint8>(256).cast<Utf8>();
    try {
      for (var i = 0; i < n; i++) {
        final namePtr = deviceName(i);
        final name = namePtr == nullptr ? 'RTL-SDR' : namePtr.toDartString();
        var maker = '', product = '', serial = '';
        if (deviceUsbStrings(i, m, p, s) == 0) {
          maker = m.toDartString().trim();
          product = p.toDartString().trim();
          serial = s.toDartString().trim();
        }
        result.add(RtlStickInfo(i, name, maker, product, serial));
      }
    } finally {
      calloc.free(m);
      calloc.free(p);
      calloc.free(s);
    }
    return result;
  }

  static String tunerName(int type) => switch (type) {
    1 => 'E4000',
    2 => 'FC0012',
    3 => 'FC0013',
    4 => 'FC2580',
    5 => 'R820T/R820T2',
    6 => 'R828D',
    _ => 'unbekannt',
  };
}

class RtlStickInfo {
  const RtlStickInfo(
    this.index,
    this.name,
    this.maker,
    this.product,
    this.serial,
  );
  final int index;
  final String name;
  final String maker;
  final String product;
  final String serial;
}
