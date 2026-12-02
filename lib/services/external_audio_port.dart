import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../platform/win_wave_audio.dart';
import 'app_logger.dart';

/// Zugriff auf Soundkarten (austauschbar fuer Tests).
abstract class WaveBackend {
  List<WaveDevice> inputs();
  List<WaveDevice> outputs();
  WaveInputHandle openInput(int deviceId);
  WaveOutputHandle openOutput(int deviceId);
}

abstract class WaveInputHandle {
  Stream<Int16List> get samples;
  void close();
}

abstract class WaveOutputHandle {
  void write(Int16List samples);
  Future<void> finish();
  void close();
}

class _WinBackend implements WaveBackend {
  const _WinBackend();
  @override
  List<WaveDevice> inputs() => WinWaveAudio.inputDevices();
  @override
  List<WaveDevice> outputs() => WinWaveAudio.outputDevices();
  @override
  WaveInputHandle openInput(int deviceId) =>
      _WinInput(WaveInput.open(deviceId));
  @override
  WaveOutputHandle openOutput(int deviceId) =>
      _WinOutput(WaveOutput.open(deviceId));
}

class _WinInput implements WaveInputHandle {
  _WinInput(this._input);
  final WaveInput _input;
  @override
  Stream<Int16List> get samples => _input.samples;
  @override
  void close() => _input.close();
}

class _WinOutput implements WaveOutputHandle {
  _WinOutput(this._output);
  final WaveOutput _output;
  @override
  void write(Int16List samples) => _output.write(samples);
  @override
  Future<void> finish() => _output.finish();
  @override
  void close() => _output.close();
}

/// Soundkarten-Anbindung eines Digitalfensters (SSTV oder Packet Radio):
/// gewaehlter Eingang (RX, Empfang) und Ausgang (TX, Senden), gespeichert
/// unter [key] (Geraete werden ueber den Namen wiedergefunden).
class ExternalAudioPort extends ChangeNotifier {
  ExternalAudioPort(this.key, {WaveBackend? backend})
    : _backend = backend ?? const _WinBackend();

  final String key;
  final WaveBackend _backend;

  List<WaveDevice> inputs = const <WaveDevice>[];
  List<WaveDevice> outputs = const <WaveDevice>[];

  /// Gewaehlter Eingang / Ausgang ('' = aus)
  String inputName = '';
  String outputName = '';

  bool get rxActive => _input != null;

  /// Eingangspegel 0..1 (Spitzenwert, abklingend)
  double rxLevel = 0;
  String? error;

  WaveInputHandle? _input;
  StreamSubscription<Int16List>? _inputSub;
  bool _disposed = false;

  bool get available => Platform.isWindows || _backend is! _WinBackend;

  /// Geraeteliste neu einlesen und gespeicherte Auswahl laden.
  Future<void> load() async {
    refreshDevices();
    try {
      final p = await SharedPreferences.getInstance();
      inputName = p.getString('${key}AudioIn') ?? '';
      outputName = p.getString('${key}AudioOut') ?? '';
    } catch (_) {}
    _notify();
  }

  void refreshDevices() {
    if (!available) return;
    try {
      inputs = _backend.inputs();
      outputs = _backend.outputs();
    } catch (e) {
      AppLogger.warn('AUDIO-IO', 'Geräteliste nicht lesbar', e);
    }
    _notify();
  }

  void setInput(String name) {
    if (name == inputName) return;
    inputName = name;
    _persist('${key}AudioIn', name);
    // Laufenden Empfang auf das neue Geraet umstellen
    final listener = _listener;
    if (rxActive && listener != null) {
      stopRx();
      if (name.isNotEmpty) startRx(listener);
    }
    _notify();
  }

  void setOutput(String name) {
    if (name == outputName) return;
    outputName = name;
    _persist('${key}AudioOut', name);
    _notify();
  }

  void _persist(String prefKey, String value) {
    unawaited(
      SharedPreferences.getInstance()
          .then((p) => p.setString(prefKey, value))
          .catchError((Object _) => false),
    );
  }

  int? _deviceId(List<WaveDevice> devices, String name) {
    for (final device in devices) {
      if (device.name == name) return device.id;
    }
    return null;
  }

  void Function(Int16List samples)? _listener;

  /// Empfang am gewaehlten Eingang starten. false, wenn kein Eingang
  /// gewaehlt oder er sich nicht oeffnen laesst (siehe [error]).
  bool startRx(void Function(Int16List samples) onSamples) {
    stopRx();
    _listener = onSamples;
    error = null;
    if (inputName.isEmpty) {
      error = 'Bitte zuerst einen RX-Eingang wählen';
      _notify();
      return false;
    }
    refreshDevices();
    final id = _deviceId(inputs, inputName);
    if (id == null) {
      error = 'Eingang „$inputName“ nicht gefunden';
      _notify();
      return false;
    }
    try {
      final input = _backend.openInput(id);
      _input = input;
      _inputSub = input.samples.listen((block) {
        var peak = 0;
        for (final s in block) {
          final a = s.abs();
          if (a > peak) peak = a;
        }
        rxLevel = math.max(peak / 32768.0, rxLevel * 0.8);
        onSamples(block);
        _notify();
      });
      AppLogger.info('AUDIO-IO', '$key: RX gestartet auf „$inputName“');
    } catch (e) {
      error = '$e';
      AppLogger.warn('AUDIO-IO', '$key: RX-Eingang nicht nutzbar', e);
    }
    _notify();
    return rxActive;
  }

  void stopRx() {
    unawaited(_inputSub?.cancel());
    _inputSub = null;
    _input?.close();
    _input = null;
    rxLevel = 0;
    _notify();
  }

  /// Gibt [frames] unveraendert weiter und spielt sie zusaetzlich auf dem
  /// gewaehlten TX-Ausgang ab (ohne Auswahl: unveraenderter Strom).
  Stream<Int16List> tee(Stream<Int16List> frames) {
    if (outputName.isEmpty || !available) return frames;
    refreshDevices();
    final id = _deviceId(outputs, outputName);
    if (id == null) {
      error = 'Ausgang „$outputName“ nicht gefunden';
      _notify();
      return frames;
    }
    WaveOutputHandle output;
    try {
      output = _backend.openOutput(id);
    } catch (e) {
      error = '$e';
      AppLogger.warn('AUDIO-IO', '$key: TX-Ausgang nicht nutzbar', e);
      _notify();
      return frames;
    }
    error = null;
    AppLogger.info('AUDIO-IO', '$key: TX auf „$outputName“');
    return _teeTo(frames, output);
  }

  Stream<Int16List> _teeTo(
    Stream<Int16List> frames,
    WaveOutputHandle output,
  ) async* {
    var completed = false;
    try {
      await for (final frame in frames) {
        output.write(frame);
        yield frame;
      }
      completed = true;
    } finally {
      if (completed) {
        // Rest (Vorpuffer) noch abspielen, ohne das Senden aufzuhalten
        unawaited(output.finish());
      } else {
        // Abgebrochen: sofort still
        output.close();
      }
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    stopRx();
    _disposed = true;
    super.dispose();
  }
}
