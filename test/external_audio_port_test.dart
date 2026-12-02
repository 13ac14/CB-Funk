import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cb_funk/platform/win_wave_audio.dart';
import 'package:cb_funk/services/external_audio_port.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeBackend backend;
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    backend = _FakeBackend();
  });

  test('Auswahl wird gespeichert und über den Namen wiedergefunden', () async {
    final port = ExternalAudioPort('sstv', backend: backend);
    await port.load();
    expect(port.inputs.map((d) => d.name), ['Mikrofon', 'CABLE Output']);
    expect(port.outputs.map((d) => d.name), ['Lautsprecher', 'CABLE Input']);
    port
      ..setInput('CABLE Output')
      ..setOutput('CABLE Input');
    await Future<void>.delayed(Duration.zero);
    final again = ExternalAudioPort('sstv', backend: backend);
    await again.load();
    expect(again.inputName, 'CABLE Output');
    expect(again.outputName, 'CABLE Input');
    // Getrennt je Fenster
    final packet = ExternalAudioPort('packet', backend: backend);
    await packet.load();
    expect(packet.inputName, '');
  });

  test('RX: ohne Eingang Hinweis, mit Eingang Samples und Pegel', () async {
    final port = ExternalAudioPort('packet', backend: backend);
    await port.load();
    final received = <int>[];
    expect(port.startRx(received.addAll), isFalse);
    expect(port.error, contains('RX-Eingang'));

    port.setInput('CABLE Output');
    expect(port.startRx(received.addAll), isTrue);
    expect(backend.openedInput, 1);
    backend.input!.controller.add(Int16List.fromList([0, 16384, -8192]));
    await Future<void>.delayed(Duration.zero);
    expect(received, [0, 16384, -8192]);
    expect(port.rxLevel, closeTo(0.5, 0.01));

    // Geraetewechsel bei laufendem RX
    port.setInput('Mikrofon');
    expect(backend.openedInput, 0);
    expect(port.rxActive, isTrue);
    port.stopRx();
    expect(port.rxActive, isFalse);
    expect(backend.input!.closed, isTrue);
  });

  test(
    'TX: ohne Ausgang unverändert, mit Ausgang zusätzlich abgespielt',
    () async {
      final port = ExternalAudioPort('sstv', backend: backend);
      await port.load();
      final frames = [
        for (var i = 0; i < 5; i++) Int16List.fromList([i, i]),
      ];
      final source = Stream<Int16List>.fromIterable(frames);
      expect(identical(port.tee(source), source), isTrue);

      port.setOutput('CABLE Input');
      final sent = await port.tee(Stream.fromIterable(frames)).toList();
      expect(sent, frames);
      await Future<void>.delayed(Duration.zero);
      expect(backend.openedOutput, 1);
      expect(backend.output!.written, [for (final f in frames) ...f]);
      expect(backend.output!.finished, isTrue);
    },
  );

  test('TX abgebrochen: Ausgang sofort still', () async {
    final port = ExternalAudioPort('sstv', backend: backend);
    await port.load();
    port.setOutput('CABLE Input');
    final controller = StreamController<Int16List>();
    final iterator = StreamIterator(port.tee(controller.stream));
    controller.add(Int16List(160));
    expect(await iterator.moveNext(), isTrue);
    await iterator.cancel();
    expect(backend.output!.closed, isTrue);
    expect(backend.output!.finished, isFalse);
    await controller.close();
  });
}

class _FakeBackend implements WaveBackend {
  int? openedInput;
  int? openedOutput;
  _FakeInput? input;
  _FakeOutput? output;

  @override
  List<WaveDevice> inputs() => const [
    WaveDevice(0, 'Mikrofon'),
    WaveDevice(1, 'CABLE Output'),
  ];

  @override
  List<WaveDevice> outputs() => const [
    WaveDevice(0, 'Lautsprecher'),
    WaveDevice(1, 'CABLE Input'),
  ];

  @override
  WaveInputHandle openInput(int deviceId) {
    openedInput = deviceId;
    return input = _FakeInput();
  }

  @override
  WaveOutputHandle openOutput(int deviceId) {
    openedOutput = deviceId;
    return output = _FakeOutput();
  }
}

class _FakeInput implements WaveInputHandle {
  final controller = StreamController<Int16List>.broadcast();
  bool closed = false;
  @override
  Stream<Int16List> get samples => controller.stream;
  @override
  void close() => closed = true;
}

class _FakeOutput implements WaveOutputHandle {
  final written = <int>[];
  bool finished = false;
  bool closed = false;
  @override
  void write(Int16List samples) => written.addAll(samples);
  @override
  Future<void> finish() async => finished = true;
  @override
  void close() => closed = true;
}
