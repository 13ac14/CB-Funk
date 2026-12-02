import 'dart:math' as math;
import 'dart:typed_data';

/// Packet-Radio-Empfang von einem Audioeingang: schneidet AFSK-Aussendungen
/// (1200/2200 Hz) aus dem Dauersignal heraus und gibt jede Aussendung als
/// Abschnitt an [onSegment] (zum Dekodieren). Stille und Rauschen werden
/// ignoriert.
class PacketAudioReceiver {
  PacketAudioReceiver({required this.onSegment});

  static const int _rate = 8000;
  static const int _block = 80; // 10 ms
  static const int _preRoll = 10; // Bloecke vor Signalbeginn
  static const int _startBlocks = 3; // Signal mind. 30 ms
  static const int _endBlocks = 15; // 150 ms ohne Signal = Ende
  static const int _maxSamples = 30 * _rate;

  final void Function(Int16List segment) onSegment;

  final List<int> _pending = <int>[];
  final List<Int16List> _history = <Int16List>[];
  final List<int> _segment = <int>[];
  bool _inSignal = false;
  int _above = 0;
  int _below = 0;

  /// Anteil der Energie eines Blocks im AFSK-Band 1000-2400 Hz (0..~1).
  /// Bei 10-ms-Bloecken sind die 100-Hz-Raster orthogonal; AFSK liegt fast
  /// ganz im Band, weisses Rauschen nur zu etwa 0,37, Sprache darunter.
  static double afskRatio(List<int> block) {
    var energy = 0.0;
    for (final x in block) {
      energy += x * x;
    }
    // Zu leise (unter ca. -58 dBFS): kein Signal
    if (energy < block.length * 40.0 * 40.0) return 0;
    var band = 0.0;
    for (var hz = 1000; hz <= 2400; hz += 100) {
      final c = 2 * math.cos(2 * math.pi * hz / _rate);
      var s1 = 0.0, s2 = 0.0;
      for (final x in block) {
        final s0 = x + c * s1 - s2;
        s2 = s1;
        s1 = s0;
      }
      band += s1 * s1 + s2 * s2 - c * s1 * s2;
    }
    return band * 2 / (block.length * energy);
  }

  void add(Int16List samples) {
    _pending.addAll(samples);
    while (_pending.length >= _block) {
      final block = Int16List.fromList(_pending.sublist(0, _block));
      _pending.removeRange(0, _block);
      _process(block);
    }
  }

  void _process(Int16List block) {
    final afsk = afskRatio(block) > 0.7;
    if (!_inSignal) {
      _history.add(block);
      if (_history.length > _preRoll + _startBlocks) _history.removeAt(0);
      _above = afsk ? _above + 1 : 0;
      if (_above >= _startBlocks) {
        _inSignal = true;
        _below = 0;
        _segment.clear();
        for (final b in _history) {
          _segment.addAll(b);
        }
        _history.clear();
      }
      return;
    }
    _segment.addAll(block);
    _below = afsk ? 0 : _below + 1;
    if (_below >= _endBlocks || _segment.length >= _maxSamples) {
      _inSignal = false;
      _above = 0;
      onSegment(Int16List.fromList(_segment));
      _segment.clear();
    }
  }

  void reset() {
    _pending.clear();
    _history.clear();
    _segment.clear();
    _inSignal = false;
    _above = 0;
    _below = 0;
  }
}
