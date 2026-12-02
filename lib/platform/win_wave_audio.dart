// Windows: Soundkarten direkt ueber winmm (waveIn/waveOut) ansprechen.
//
// Fuer SSTV und Packet Radio: Ein- und Ausgang frei waehlbar (auch virtuelle
// Kabel), unabhaengig von der normalen Audio-Ausgabe (SoLoud) und vom
// Mikrofon (record). Windows wandelt das Format (8 kHz, mono, 16 Bit) selbst.
// Gearbeitet wird ohne Rueckruf-Thread: fertige Puffer werden per Timer
// abgefragt (WHDR_DONE).
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Ein Audiogeraet (Name wie in Windows, max. 31 Zeichen)
class WaveDevice {
  const WaveDevice(this.id, this.name);
  final int id;
  final String name;
}

@Packed(1)
final class _WaveFormat extends Struct {
  @Uint16()
  external int formatTag;
  @Uint16()
  external int channels;
  @Uint32()
  external int samplesPerSec;
  @Uint32()
  external int avgBytesPerSec;
  @Uint16()
  external int blockAlign;
  @Uint16()
  external int bitsPerSample;
  @Uint16()
  external int cbSize;
}

final class _WaveHeader extends Struct {
  external Pointer<Uint8> data;
  @Uint32()
  external int bufferLength;
  @Uint32()
  external int bytesRecorded;
  @IntPtr()
  external int user;
  @Uint32()
  external int flags;
  @Uint32()
  external int loops;
  external Pointer<Void> next;
  @IntPtr()
  external int reserved;
}

typedef _NumDevsN = Uint32 Function();
typedef _NumDevsD = int Function();
typedef _CapsN = Uint32 Function(IntPtr, Pointer<Uint8>, Uint32);
typedef _CapsD = int Function(int, Pointer<Uint8>, int);
typedef _OpenN =
    Uint32 Function(
      Pointer<IntPtr>,
      Uint32,
      Pointer<_WaveFormat>,
      IntPtr,
      IntPtr,
      Uint32,
    );
typedef _OpenD =
    int Function(Pointer<IntPtr>, int, Pointer<_WaveFormat>, int, int, int);
typedef _HdrN = Uint32 Function(IntPtr, Pointer<_WaveHeader>, Uint32);
typedef _HdrD = int Function(int, Pointer<_WaveHeader>, int);
typedef _HandleN = Uint32 Function(IntPtr);
typedef _HandleD = int Function(int);

class _WinMm {
  _WinMm._();
  static final DynamicLibrary _lib = DynamicLibrary.open('winmm.dll');

  static final outNumDevs = _lib.lookupFunction<_NumDevsN, _NumDevsD>(
    'waveOutGetNumDevs',
  );
  static final outCaps = _lib.lookupFunction<_CapsN, _CapsD>(
    'waveOutGetDevCapsW',
  );
  static final outOpen = _lib.lookupFunction<_OpenN, _OpenD>('waveOutOpen');
  static final outPrepare = _lib.lookupFunction<_HdrN, _HdrD>(
    'waveOutPrepareHeader',
  );
  static final outUnprepare = _lib.lookupFunction<_HdrN, _HdrD>(
    'waveOutUnprepareHeader',
  );
  static final outWrite = _lib.lookupFunction<_HdrN, _HdrD>('waveOutWrite');
  static final outPause = _lib.lookupFunction<_HandleN, _HandleD>(
    'waveOutPause',
  );
  static final outRestart = _lib.lookupFunction<_HandleN, _HandleD>(
    'waveOutRestart',
  );
  static final outReset = _lib.lookupFunction<_HandleN, _HandleD>(
    'waveOutReset',
  );
  static final outClose = _lib.lookupFunction<_HandleN, _HandleD>(
    'waveOutClose',
  );

  static final inNumDevs = _lib.lookupFunction<_NumDevsN, _NumDevsD>(
    'waveInGetNumDevs',
  );
  static final inCaps = _lib.lookupFunction<_CapsN, _CapsD>(
    'waveInGetDevCapsW',
  );
  static final inOpen = _lib.lookupFunction<_OpenN, _OpenD>('waveInOpen');
  static final inPrepare = _lib.lookupFunction<_HdrN, _HdrD>(
    'waveInPrepareHeader',
  );
  static final inUnprepare = _lib.lookupFunction<_HdrN, _HdrD>(
    'waveInUnprepareHeader',
  );
  static final inAddBuffer = _lib.lookupFunction<_HdrN, _HdrD>(
    'waveInAddBuffer',
  );
  static final inStart = _lib.lookupFunction<_HandleN, _HandleD>('waveInStart');
  static final inReset = _lib.lookupFunction<_HandleN, _HandleD>('waveInReset');
  static final inClose = _lib.lookupFunction<_HandleN, _HandleD>('waveInClose');
}

const int _whdrDone = 0x1;
const int _capsBytes = 84;

class WinWaveAudio {
  WinWaveAudio._();

  static List<WaveDevice> outputDevices() =>
      _list(_WinMm.outNumDevs, _WinMm.outCaps);

  static List<WaveDevice> inputDevices() =>
      _list(_WinMm.inNumDevs, _WinMm.inCaps);

  static List<WaveDevice> _list(
    int Function() count,
    int Function(int, Pointer<Uint8>, int) caps,
  ) {
    if (!Platform.isWindows) return const <WaveDevice>[];
    final devices = <WaveDevice>[];
    final buffer = calloc<Uint8>(_capsBytes);
    try {
      final n = count();
      for (var id = 0; id < n; id++) {
        if (caps(id, buffer, _capsBytes) != 0) continue;
        final name = (buffer + 8).cast<Utf16>().toDartString().trim();
        if (name.isNotEmpty) devices.add(WaveDevice(id, name));
      }
    } finally {
      calloc.free(buffer);
    }
    return devices;
  }

  static Pointer<_WaveFormat> _format(int sampleRate) {
    final format = calloc<_WaveFormat>();
    format.ref
      ..formatTag = 1
      ..channels = 1
      ..samplesPerSec = sampleRate
      ..avgBytesPerSec = sampleRate * 2
      ..blockAlign = 2
      ..bitsPerSample = 16
      ..cbSize = 0;
    return format;
  }
}

/// Wiedergabe auf einem bestimmten Ausgabegeraet, mit Vorpuffer.
class WaveOutput {
  WaveOutput._(this._handle, this.sampleRate);

  /// Oeffnet das Geraet [deviceId] (pausiert, bis genug gepuffert ist).
  factory WaveOutput.open(int deviceId, {int sampleRate = 8000}) {
    final handle = calloc<IntPtr>();
    final format = WinWaveAudio._format(sampleRate);
    try {
      final result = _WinMm.outOpen(handle, deviceId, format, 0, 0, 0);
      if (result != 0) {
        throw StateError('Audioausgang lässt sich nicht öffnen ($result)');
      }
      final output = WaveOutput._(handle.value, sampleRate);
      _WinMm.outPause(output._handle);
      return output;
    } finally {
      calloc.free(handle);
      calloc.free(format);
    }
  }

  final int _handle;
  final int sampleRate;
  final List<Pointer<_WaveHeader>> _queued = <Pointer<_WaveHeader>>[];
  final List<int> _pending = <int>[];
  int _queuedSamples = 0;
  bool _paused = true;
  bool _closed = false;
  Timer? _poll;

  /// Vorpuffer, bevor die Wiedergabe startet (0,5 s)
  int get _prebuffer => sampleRate ~/ 2;

  /// Blockgroesse fuer die Uebergabe an Windows (100 ms)
  int get _block => sampleRate ~/ 10;

  void write(Int16List samples) {
    if (_closed) return;
    _pending.addAll(samples);
    while (_pending.length >= _block) {
      _queue(_pending.sublist(0, _block));
      _pending.removeRange(0, _block);
    }
    if (_paused && _queuedSamples >= _prebuffer) _resume();
  }

  /// Rest ausgeben und warten, bis alles abgespielt ist; danach schliessen.
  Future<void> finish() async {
    if (_closed) return;
    if (_pending.isNotEmpty) {
      _queue(List<int>.of(_pending));
      _pending.clear();
    }
    if (_paused) _resume();
    final limit = DateTime.now().add(
      Duration(milliseconds: _queuedSamples * 1000 ~/ sampleRate + 2000),
    );
    while (!_closed && _queued.isNotEmpty && DateTime.now().isBefore(limit)) {
      _reclaim();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    close();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _poll?.cancel();
    _WinMm.outReset(_handle);
    for (final header in _queued) {
      _WinMm.outUnprepare(_handle, header, sizeOf<_WaveHeader>());
      calloc.free(header.ref.data);
      calloc.free(header);
    }
    _queued.clear();
    _WinMm.outClose(_handle);
  }

  void _resume() {
    _paused = false;
    _WinMm.outRestart(_handle);
  }

  void _queue(List<int> samples) {
    final header = calloc<_WaveHeader>();
    final data = calloc<Uint8>(samples.length * 2);
    data.cast<Int16>().asTypedList(samples.length).setAll(0, samples);
    header.ref
      ..data = data
      ..bufferLength = samples.length * 2
      ..flags = 0;
    _WinMm.outPrepare(_handle, header, sizeOf<_WaveHeader>());
    _WinMm.outWrite(_handle, header, sizeOf<_WaveHeader>());
    _queued.add(header);
    _queuedSamples += samples.length;
    _poll ??= Timer.periodic(const Duration(milliseconds: 50), (_) {
      _reclaim();
    });
  }

  void _reclaim() {
    while (_queued.isNotEmpty && (_queued.first.ref.flags & _whdrDone) != 0) {
      final header = _queued.removeAt(0);
      _queuedSamples -= header.ref.bufferLength ~/ 2;
      _WinMm.outUnprepare(_handle, header, sizeOf<_WaveHeader>());
      calloc.free(header.ref.data);
      calloc.free(header);
    }
  }
}

/// Aufnahme von einem bestimmten Eingabegeraet als Strom von Bloecken.
class WaveInput {
  WaveInput._(this._handle, this.sampleRate);

  static const int _buffers = 8;

  /// Oeffnet das Geraet [deviceId] und startet die Aufnahme (50-ms-Bloecke).
  factory WaveInput.open(int deviceId, {int sampleRate = 8000}) {
    final handle = calloc<IntPtr>();
    final format = WinWaveAudio._format(sampleRate);
    try {
      final result = _WinMm.inOpen(handle, deviceId, format, 0, 0, 0);
      if (result != 0) {
        throw StateError('Audioeingang lässt sich nicht öffnen ($result)');
      }
      final input = WaveInput._(handle.value, sampleRate);
      input._start();
      return input;
    } finally {
      calloc.free(handle);
      calloc.free(format);
    }
  }

  final int _handle;
  final int sampleRate;
  final List<Pointer<_WaveHeader>> _headers = <Pointer<_WaveHeader>>[];
  final StreamController<Int16List> _controller =
      StreamController<Int16List>.broadcast();
  Timer? _poll;
  int _next = 0;
  bool _closed = false;

  Stream<Int16List> get samples => _controller.stream;

  void _start() {
    final samplesPerBuffer = sampleRate ~/ 20;
    for (var i = 0; i < _buffers; i++) {
      final header = calloc<_WaveHeader>();
      header.ref
        ..data = calloc<Uint8>(samplesPerBuffer * 2)
        ..bufferLength = samplesPerBuffer * 2
        ..flags = 0;
      _WinMm.inPrepare(_handle, header, sizeOf<_WaveHeader>());
      _WinMm.inAddBuffer(_handle, header, sizeOf<_WaveHeader>());
      _headers.add(header);
    }
    _WinMm.inStart(_handle);
    _poll = Timer.periodic(const Duration(milliseconds: 20), (_) => _drain());
  }

  /// Fertige Puffer in Reihenfolge abholen und neu einreihen.
  void _drain() {
    if (_closed) return;
    for (var n = 0; n < _buffers; n++) {
      final header = _headers[_next];
      if ((header.ref.flags & _whdrDone) == 0) break;
      final count = header.ref.bytesRecorded ~/ 2;
      if (count > 0) {
        final block = Int16List.fromList(
          header.ref.data.cast<Int16>().asTypedList(count),
        );
        if (!_controller.isClosed) _controller.add(block);
      }
      _WinMm.inUnprepare(_handle, header, sizeOf<_WaveHeader>());
      header.ref
        ..flags = 0
        ..bytesRecorded = 0;
      _WinMm.inPrepare(_handle, header, sizeOf<_WaveHeader>());
      _WinMm.inAddBuffer(_handle, header, sizeOf<_WaveHeader>());
      _next = (_next + 1) % _buffers;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _poll?.cancel();
    _WinMm.inReset(_handle);
    for (final header in _headers) {
      _WinMm.inUnprepare(_handle, header, sizeOf<_WaveHeader>());
      calloc.free(header.ref.data);
      calloc.free(header);
    }
    _headers.clear();
    _WinMm.inClose(_handle);
    unawaited(_controller.close());
  }
}
