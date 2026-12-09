import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'rtlsdr_bindings.dart';
import 'sdr_dsp.dart';

/// Gemeinsamer Steuerblock (Hauptprogramm schreibt, Empfangs-Isolate liest).
/// Waehrend rtlsdr_read_async laeuft, kann der Isolate keine Nachrichten
/// annehmen - deshalb Werte ueber nativen Speicher.
class SdrControl {
  SdrControl._(this.pointer);

  factory SdrControl.allocate() {
    final p = calloc<Int64>(_slots);
    return SdrControl._(p);
  }

  factory SdrControl.fromAddress(int address) =>
      SdrControl._(Pointer<Int64>.fromAddress(address));

  static const int _slots = 8;
  static const int _gen = 0;
  static const int _channel = 1;
  static const int _mode = 2;
  static const int _correction = 3; // milli-Hz
  static const int _clarifier = 4; // milli-Hz
  static const int _squelch = 5; // centi-dB
  static const int _mute = 6;

  final Pointer<Int64> pointer;
  int get address => pointer.address;

  void write({
    required int channel,
    required SdrDemod mode,
    required double correctionHz,
    required double clarifierHz,
    required double squelchDb,
    required bool mute,
  }) {
    pointer[_channel] = channel;
    pointer[_mode] = mode.index;
    pointer[_correction] = (correctionHz * 1000).round();
    pointer[_clarifier] = (clarifierHz * 1000).round();
    pointer[_squelch] = (squelchDb * 100).round();
    pointer[_mute] = mute ? 1 : 0;
    pointer[_gen] = pointer[_gen] + 1;
  }

  int get generation => pointer[_gen];
  int get channel => pointer[_channel];
  SdrDemod get mode => SdrDemod.values[pointer[_mode].clamp(0, 3)];
  double get correctionHz => pointer[_correction] / 1000;
  double get clarifierHz => pointer[_clarifier] / 1000;
  double get squelchDb => pointer[_squelch] / 100;
  bool get mute => pointer[_mute] != 0;

  void free() => calloc.free(pointer);
}

/// Startwerte fuer den Empfangs-Isolate
class SdrWorkerArgs {
  const SdrWorkerArgs({
    required this.port,
    required this.deviceIndex,
    required this.controlAddress,
    required this.ppm,
    required this.gainTenthDb,
  });

  final SendPort port;
  final int deviceIndex;
  final int controlAddress;
  final int ppm;

  /// null = automatische Verstaerkung
  final int? gainTenthDb;
}

/// Nachrichten an das Hauptprogramm:
/// ['ready', devAddress, tunerName, List<int> gains]
/// ['audio', Float32List]
/// ['levels', Float32List, floor, Float32List noise, channel, squelchOpen,
///   peakHz|NaN, overload]
/// ['error', text]
/// ['closed', reason]
void sdrWorkerMain(SdrWorkerArgs args) {
  final port = args.port;
  final lib = RtlSdrLib.load();
  if (lib == null) {
    port.send(['error', 'rtlsdr.dll fehlt oder lässt sich nicht laden']);
    return;
  }
  final devPtr = calloc<Pointer<Void>>();
  final rc = lib.open(devPtr, args.deviceIndex);
  if (rc != 0) {
    calloc.free(devPtr);
    port.send([
      'error',
      'Stick lässt sich nicht öffnen ($rc) – belegt von einem anderen '
          'Programm oder WinUSB-Treiber fehlt',
    ]);
    return;
  }
  final dev = devPtr.value;
  calloc.free(devPtr);

  var tuner = 'unbekannt';
  final gains = <int>[];
  try {
    lib.setSampleRate(dev, CbReceiverDsp.defaultInputRate);
    lib.setDirectSampling(dev, 0);
    lib.setCenterFreq(dev, CbReceiverDsp.defaultCenterHz);
    if (args.ppm != 0) lib.setFreqCorrection(dev, args.ppm);
    lib.setBiasTee(dev, 0);
    lib.setAgcMode(dev, 0);
    tuner = RtlSdrLib.tunerName(lib.tunerType(dev));
    final count = lib.tunerGains(dev, nullptr);
    if (count > 0) {
      final list = calloc<Int32>(count);
      lib.tunerGains(dev, list);
      for (var i = 0; i < count; i++) {
        gains.add(list[i]);
      }
      calloc.free(list);
    }
    final gain = args.gainTenthDb;
    if (gain == null) {
      lib.setTunerGainMode(dev, 0);
    } else {
      lib.setTunerGainMode(dev, 1);
      lib.setTunerGain(dev, gain);
    }
    lib.resetBuffer(dev);
  } catch (e) {
    lib.close(dev);
    port.send(['error', 'Stick-Einstellung fehlgeschlagen: $e']);
    return;
  }

  final control = SdrControl.fromAddress(args.controlAddress);
  final dsp = CbReceiverDsp();
  var lastGen = -1;
  var mute = false;
  void applyControl() {
    final gen = control.generation;
    if (gen == lastGen) return;
    final channel = control.channel;
    final mode = control.mode;
    final correction = control.correctionHz;
    final clarifier = control.clarifierHz;
    final squelch = control.squelchDb;
    final m = control.mute;
    if (control.generation != gen) return; // gerade geschrieben: spaeter
    lastGen = gen;
    if (channel >= 1 && channel <= 80) dsp.channel = channel;
    dsp.mode = mode;
    dsp.correctionHz = correction;
    dsp.clarifierHz = clarifier;
    dsp.squelchDb = squelch;
    mute = m;
  }

  applyControl();
  dsp.onLevels = (l) => port.send([
    'levels',
    l.channelDb,
    l.floorDb,
    l.noiseDb,
    l.channel,
    l.squelchOpen,
    l.peakOffsetHz ?? double.nan,
    l.overload,
  ]);

  void onSamples(Pointer<Uint8> buf, int len, Pointer<Void> ctx) {
    applyControl();
    final audio = dsp.process(buf.asTypedList(len));
    if (mute) {
      audio.fillRange(0, audio.length, 0);
    }
    port.send(['audio', audio]);
  }

  final callback = NativeCallable<RtlReadCallbackN>.isolateLocal(onSamples);
  port.send(['ready', dev.address, tuner, gains]);
  // Blockiert, bis rtlsdr_cancel_async aufgerufen wird oder der Stick weg ist
  // 12 Puffer a 64 KiB (je ca. 17 ms bei 1,92 MS/s)
  final result = lib.readAsync(
    dev,
    callback.nativeFunction,
    nullptr,
    12,
    65536,
  );
  callback.close();
  lib.close(dev);
  port.send([
    'closed',
    result == 0 ? 'beendet' : 'Verbindung zum Stick verloren ($result)',
  ]);
}
