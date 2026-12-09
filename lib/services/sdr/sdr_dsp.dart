import 'dart:math' as math;
import 'dart:typed_data';

import 'cb_rf_channels.dart';

/// Betriebsart des SDR-Empfaengers
enum SdrDemod { fm, am, usb, lsb }

/// Pegel aller 80 Kanaele aus einer Bandmessung (FFT)
class SdrLevels {
  const SdrLevels({
    required this.channelDb,
    required this.floorDb,
    required this.noiseDb,
    required this.channel,
    required this.squelchOpen,
    required this.peakOffsetHz,
    required this.overload,
  });

  /// Pegel je Kanal (Index = Kanal - 1), dB (relativ, unkalibriert)
  final Float32List channelDb;

  /// Rauschboden (Median aller Kanaele)
  final double floorDb;

  /// Gelerntes Grundrauschen je Kanal (Index = Kanal - 1): mindestens der
  /// Rauschboden, bei Dauerstoerungen hoeher
  final Float32List noiseDb;

  /// Kanal, auf den der Empfaenger gerade abgestimmt ist
  final int channel;
  final bool squelchOpen;

  /// Lage des staerksten Traegers im eingestellten Kanal relativ zur
  /// Kanalmitte (Hz), oder null ohne deutliches Signal
  final double? peakOffsetHz;

  /// Eingang uebersteuert (Verstaerkung senken)
  final bool overload;

  /// Abstand zum Rauschboden in dB
  double aboveFloor(int ch) => channelDb[ch - 1] - floorDb;

  double get currentAboveFloor => aboveFloor(channel);

  /// Abstand zum gelernten Grundrauschen des Kanals (fuer Squelch und SCAN)
  double aboveNoise(int ch) => channelDb[ch - 1] - noiseDb[ch - 1];

  /// Grobe S-Stufe (1 S = 6 dB ueber dem Rauschboden, ab S9 "+dB")
  static String sLabel(double aboveFloorDb) {
    if (aboveFloorDb < 3) return 'S0';
    final s = (aboveFloorDb / 6).floor() + 1;
    if (s <= 9) return 'S$s';
    return 'S9+${(aboveFloorDb - 48).round()}';
  }
}

/// Empfaenger fuer das CB-Band: nimmt 8-Bit-IQ-Daten eines RTL-SDR
/// (1,92 MS/s, Mittenfrequenz zwischen zwei Kanaelen) und liefert
/// Audio mit 48 kHz fuer den eingestellten Kanal.
class CbReceiverDsp {
  CbReceiverDsp({
    this.inputRate = defaultInputRate,
    this.centerHz = defaultCenterHz,
    ChannelBaseline? baseline,
  }) : baseline = baseline ?? ChannelBaseline(),
       assert(inputRate == audioRate * _cicDecimation * _firDecimation) {
    for (var i = 0; i < 256; i++) {
      _u8[i] = (i - 127.4) / 128.0;
    }
    _stage2Taps = designLowpass(
      _stage2Length,
      8000,
      audioRate * _firDecimation,
    );
    _buildChannelFilter();
    _retune();
    for (var i = 0; i < _fftSize; i++) {
      _window[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / (_fftSize - 1));
    }
    _fft = Fft(_fftSize);
  }

  static const int audioRate = 48000;
  static const int defaultInputRate = 1920000;

  /// 26,995 MHz liegt in der Luecke zwischen Kanal 3 und 4: Der
  /// Gleichspannungsrest des Sticks faellt auf keinen Kanal.
  static const int defaultCenterHz = 26995000;

  static const int _cicDecimation = 8;
  static const int _firDecimation = 5;
  static const int _stage2Length = 47;
  static const int _channelLength = 255;
  static const int _fftSize = 8192;

  /// Bandmessung alle 50 ms
  static const int _fftEvery = defaultInputRate ~/ 20;

  /// Halbe Messbreite je Kanal fuer Pegel/Squelch
  static const double _measureHalfWidth = 4000;

  final int inputRate;
  final int centerHz;

  /// Lernt das Grundrauschen je Kanal
  final ChannelBaseline baseline;

  // --------------------------------------------------------- Einstellungen
  int _channel = 19;
  SdrDemod _mode = SdrDemod.fm;
  double _correctionHz = 0;
  double _clarifierHz = 0;

  /// Squelch-Schwelle in dB ueber dem Rauschboden; <= 0 = immer offen
  double squelchDb = 0;

  /// Bandmessungen an den Aufrufer
  void Function(SdrLevels levels)? onLevels;

  int get channel => _channel;
  SdrDemod get mode => _mode;
  double get correctionHz => _correctionHz;
  double get clarifierHz => _clarifierHz;

  set channel(int ch) {
    CbRfChannels.hz(ch); // prueft 1-80
    if (ch == _channel) return;
    _channel = ch;
    _retune();
    _resetDemod();
    _resetSquelch();
  }

  set mode(SdrDemod m) {
    if (m == _mode) return;
    _mode = m;
    _buildChannelFilter();
    _retune();
    _resetDemod();
    _resetSquelch();
  }

  /// Squelch neu lernen (anderer Kanal / andere Filterbreite)
  void _resetSquelch() {
    _open = false;
    _hangSamples = 0;
    _gate = 0;
    _noiseRefDb = null;
    _fastPow = 0;
    _fastOpen = false;
    _fastHang = 0;
    _openCount = 0;
    _blockPow = 0;
    _blockCount = 0;
    _delay.fillRange(0, _delay.length, 0);
  }

  /// Squelch ist offen (Ton wird durchgelassen)
  bool get squelchOpen => squelchDb <= 0 || _squelchState;

  bool get _squelchState => _noiseRefDb != null
      ? (_fastOpen || _fastHang > 0)
      : (_open || _hangSamples > 0);

  /// Nachlauf nach Signalende: FM/AM haben einen Traeger, der beim Loslassen
  /// der Taste sofort weg ist -> fast sofort zu. SSB hat in Sprechpausen
  /// keinen Traeger -> laengerer Nachlauf, sonst zerhackt es Woerter.
  int get _hangFor => switch (_mode) {
    SdrDemod.fm => audioRate * 20 ~/ 1000,
    SdrDemod.am => audioRate * 30 ~/ 1000,
    SdrDemod.usb || SdrDemod.lsb => audioRate * 8 ~/ 10,
  };

  /// Nachregelung (AFC) in Hz: Ablage des Senders zur Kanalmitte, wird bei
  /// FM und AM automatisch ausgeglichen
  double get afcHz => _afcHz;

  /// AM: Synchrondetektor ist auf den Traeger eingerastet
  bool get amLocked => _amLocked;

  /// Zustand der Demodulatoren loeschen (Kanal- oder Betriebsartwechsel):
  /// kein Knacken, kein Uebernehmen alter Regelwerte
  void _resetDemod() {
    _prevRe = 0;
    _prevIm = 0;
    _amCarrier = 0;
    _amSettle = audioRate ~/ 20;
    _pllPhase = 0;
    _pllFreq = 0;
    _lockAvg = 0;
    _amLocked = false;
    _syncMix = 0;
    _afcHz = 0;
    _afcSignal = false;
    _afcPhase = 0;
    _afcCos = 1;
    _afcSin = 0;
    _agc = 0.05;
    _hpState = 0;
    _lpX1 = _lpX2 = _lpY1 = _lpY2 = 0;
    _gate = 0;
  }

  /// Frequenzkorrektur des Sticks (Hz, wirkt auf die Abstimmung)
  set correctionHz(double hz) {
    _correctionHz = hz.clamp(-20000.0, 20000.0).toDouble();
    _retune();
  }

  /// Clarifier (nur USB/LSB), Hz
  set clarifierHz(double hz) {
    _clarifierHz = hz.clamp(-2000.0, 2000.0).toDouble();
    _retune();
  }

  /// Abstand Kanal - Mittenfrequenz (Hz), ohne Korrekturen
  double get channelOffsetHz =>
      (CbRfChannels.hz(_channel) - centerHz).toDouble();

  // ------------------------------------------------------------- Zustand
  final Float64List _u8 = Float64List(256);
  double _dcI = 0, _dcQ = 0;
  static const double _dcAlpha = 1 / 8192;

  // Oszillator
  double _oc = 1, _os = 0, _rc = 1, _rs = 0;

  // CIC 3. Ordnung (Ganzzahl, Ueberlauf ist bei CIC erlaubt)
  int _i1 = 0, _i2 = 0, _i3 = 0, _q1 = 0, _q2 = 0, _q3 = 0;
  int _di1 = 0, _di2 = 0, _di3 = 0, _dq1 = 0, _dq2 = 0, _dq3 = 0;
  int _cicPhase = 0;
  static const double _cicScale = 4096.0;
  static const double _cicGain = _cicScale * 512; // R^3 = 8^3

  // Stufe 2 (240 kHz -> 48 kHz)
  late Float64List _stage2Taps;
  final Float64List _s2Re = Float64List(2 * _stage2Length);
  final Float64List _s2Im = Float64List(2 * _stage2Length);
  int _s2Pos = 0;
  int _s2Phase = 0;

  // Kanalfilter (48 kHz, komplexe Koeffizienten fuer SSB)
  final Float64List _chTapRe = Float64List(_channelLength);
  final Float64List _chTapIm = Float64List(_channelLength);
  bool _chComplex = false;
  final Float64List _chRe = Float64List(2 * _channelLength);
  final Float64List _chIm = Float64List(2 * _channelLength);
  int _chPos = 0;

  // Demodulation
  double _prevRe = 0, _prevIm = 0;
  double _amCarrier = 0;
  int _amSettle = audioRate ~/ 20;
  double _agc = 0.05;

  // AM-Synchrondetektor (PLL 2. Ordnung, ca. 20 Hz Bandbreite)
  double _pllPhase = 0, _pllFreq = 0;
  double _lockAvg = 0;
  bool _amLocked = false;
  double _syncMix = 0;
  static const double _pllWn = 2 * math.pi * 20 / audioRate;
  static const double _pllKp = 2 * 0.707 * _pllWn;
  static const double _pllKi = _pllWn * _pllWn;

  // AFC: feiner Oszillator vor dem Kanalfilter (48 kHz)
  double _afcHz = 0;
  double _afcPhase = 0;
  double _afcCos = 1, _afcSin = 0;
  bool _afcSignal = false;
  static const double _afcLimitHz = 2500;
  // Zeitkonstante ca. 0,15 s
  static const double _afcRate = 1 / (0.15 * audioRate);
  double _hpState = 0;
  // Tiefpass 3,4 kHz (Biquad)
  late final List<double> _lp = _biquadLowpass(
    3400,
    audioRate.toDouble(),
    0.707,
  );
  double _lpX1 = 0, _lpX2 = 0, _lpY1 = 0, _lpY2 = 0;

  // Squelch (Bandmessung, solange noch kein Rauschbezug gelernt ist)
  bool _open = false;
  double _gate = 0;
  int _hangSamples = 0;

  // Schneller Squelch im Kanal: Leistung nach dem Kanalfilter (2 ms) gegen
  // den gelernten Rauschbezug. Schliesst wenige ms nach Signalende.
  double _fastPow = 0;
  static const double _fastAlpha = 1 / (0.002 * audioRate);
  double? _noiseRefDb;
  bool _fastOpen = false;
  int _fastHang = 0;
  int _openCount = 0;
  static const int _openConfirm = audioRate * 4 ~/ 1000;
  double _blockPow = 0;
  int _blockCount = 0;
  double _lastFftAbove = -100;

  // Ton laeuft 50 ms hinter der Squelch-Entscheidung her: wenn der Squelch
  // das Signalende merkt (gut 15 ms + Nachlauf), ist das Rauschen danach
  // noch nicht zu hoeren
  static const int _delayLen = audioRate * 50 ~/ 1000;
  final Float64List _delay = Float64List(_delayLen);
  int _delayPos = 0;

  // Bandmessung
  late final Fft _fft;
  final Float64List _window = Float64List(_fftSize);
  final Float64List _capRe = Float64List(_fftSize);
  final Float64List _capIm = Float64List(_fftSize);
  final Float64List _power = Float64List(_fftSize);
  bool _powerValid = false;
  int _capCount = -1; // -1 = keine Aufnahme
  int _untilCapture = 0;
  int _clipCount = 0;
  int _clipTotal = 0;
  double? _peakAvg;
  SdrLevels? lastLevels;

  // ----------------------------------------------------------- Abstimmen
  void _retune() {
    final ssb = _mode == SdrDemod.usb || _mode == SdrDemod.lsb;
    final f = channelOffsetHz + _correctionHz + (ssb ? _clarifierHz : 0);
    final w = 2 * math.pi * f / inputRate;
    _rc = math.cos(w);
    _rs = -math.sin(w);
  }

  void _buildChannelFilter() {
    switch (_mode) {
      case SdrDemod.fm:
      case SdrDemod.am:
        // +-4,4 kHz mit steiler Flanke (255 Taps): FM (2 kHz Hub, Carson
        // +-3 kHz) und AM (Sprache bis 3 kHz) passieren unbeschnitten, der
        // Nachbarkanal (10 kHz) liegt im Sperrbereich
        final lp = designLowpass(_channelLength, 4400, audioRate);
        _chTapRe.setAll(0, lp);
        _chTapIm.fillRange(0, _channelLength, 0);
        _chComplex = false;
      case SdrDemod.usb:
      case SdrDemod.lsb:
        // Bandpass 300-3000 Hz: Tiefpass 1350 Hz, verschoben auf +-1650 Hz
        final lp = designLowpass(_channelLength, 1350, audioRate);
        final sign = _mode == SdrDemod.usb ? 1.0 : -1.0;
        const mid = (_channelLength - 1) / 2;
        for (var n = 0; n < _channelLength; n++) {
          final a = sign * 2 * math.pi * 1650 * (n - mid) / audioRate;
          _chTapRe[n] = lp[n] * math.cos(a);
          _chTapIm[n] = lp[n] * math.sin(a);
        }
        _chComplex = true;
    }
  }

  // ------------------------------------------------------------ Eingang

  /// Verarbeitet IQ-Bytes (I, Q, I, Q ...), liefert Audio (48 kHz, -1..1)
  Float32List process(Uint8List iq) {
    final n = iq.length ~/ 2;
    final out = Float32List(n ~/ (_cicDecimation * _firDecimation) + 2);
    var outCount = 0;

    final u8 = _u8;
    var dcI = _dcI, dcQ = _dcQ;
    var oc = _oc, os = _os;
    final rc = _rc, rs = _rs;
    var i1 = _i1, i2 = _i2, i3 = _i3, q1 = _q1, q2 = _q2, q3 = _q3;
    var cicPhase = _cicPhase;
    var clips = 0;

    for (var k = 0; k < n; k++) {
      final bi = iq[2 * k], bq = iq[2 * k + 1];
      // Uebersteuerung: Wandler am Anschlag (oder eine Stufe davor)
      if (bi <= 1 || bi >= 254 || bq <= 1 || bq >= 254) clips++;
      final x = u8[bi] - dcI;
      final y = u8[bq] - dcQ;
      dcI += x * _dcAlpha;
      dcQ += y * _dcAlpha;

      // Bandmessung
      if (_capCount >= 0) {
        _capRe[_capCount] = x;
        _capIm[_capCount] = y;
        if (++_capCount == _fftSize) {
          _capCount = -1;
          _analyze();
        }
      } else if (--_untilCapture <= 0) {
        _capCount = 0;
        _untilCapture = _fftEvery;
      }

      // Kanal in die Basisband-Lage mischen
      final mr = x * oc - y * os;
      final mi = x * os + y * oc;
      final t = oc * rc - os * rs;
      os = oc * rs + os * rc;
      oc = t;

      // CIC-Integratoren
      i1 += (mr * _cicScale).round();
      i2 += i1;
      i3 += i2;
      q1 += (mi * _cicScale).round();
      q2 += q1;
      q3 += q2;
      if (++cicPhase == _cicDecimation) {
        cicPhase = 0;
        final ci1 = i3 - _di1;
        _di1 = i3;
        final ci2 = ci1 - _di2;
        _di2 = ci1;
        final ci3 = ci2 - _di3;
        _di3 = ci2;
        final cq1 = q3 - _dq1;
        _dq1 = q3;
        final cq2 = cq1 - _dq2;
        _dq2 = cq1;
        final cq3 = cq2 - _dq3;
        _dq3 = cq2;
        final a = _stage2(ci3 / _cicGain, cq3 / _cicGain);
        if (a != null) out[outCount++] = a;
      }
    }
    // Oszillator-Betrag nachfuehren
    final mag = math.sqrt(oc * oc + os * os);
    _oc = oc / mag;
    _os = os / mag;
    _dcI = dcI;
    _dcQ = dcQ;
    _i1 = i1;
    _i2 = i2;
    _i3 = i3;
    _q1 = q1;
    _q2 = q2;
    _q3 = q3;
    _cicPhase = cicPhase;
    _clipCount += clips;
    _clipTotal += n;
    return Float32List.sublistView(out, 0, outCount);
  }

  /// 240 kHz -> 48 kHz; liefert ein Audiosample oder null
  double? _stage2(double re, double im) {
    _s2Pos = (_s2Pos == 0 ? _stage2Length : _s2Pos) - 1;
    _s2Re[_s2Pos] = re;
    _s2Re[_s2Pos + _stage2Length] = re;
    _s2Im[_s2Pos] = im;
    _s2Im[_s2Pos + _stage2Length] = im;
    if (++_s2Phase < _firDecimation) return null;
    _s2Phase = 0;
    var sr = 0.0, si = 0.0;
    final taps = _stage2Taps;
    for (var k = 0; k < _stage2Length; k++) {
      final h = taps[k];
      sr += h * _s2Re[_s2Pos + k];
      si += h * _s2Im[_s2Pos + k];
    }
    // AFC: Senderablage herausdrehen (nur FM/AM, sonst 0 Hz)
    if (_afcHz != 0) {
      _afcPhase -= 2 * math.pi * _afcHz / audioRate;
      if (_afcPhase < -math.pi) _afcPhase += 2 * math.pi;
      if (_afcPhase > math.pi) _afcPhase -= 2 * math.pi;
      _afcCos = math.cos(_afcPhase);
      _afcSin = math.sin(_afcPhase);
      final r = sr * _afcCos - si * _afcSin;
      si = sr * _afcSin + si * _afcCos;
      sr = r;
    }
    return _channelSample(sr, si);
  }

  double _channelSample(double re, double im) {
    _chPos = (_chPos == 0 ? _channelLength : _chPos) - 1;
    _chRe[_chPos] = re;
    _chRe[_chPos + _channelLength] = re;
    _chIm[_chPos] = im;
    _chIm[_chPos + _channelLength] = im;
    var yr = 0.0, yi = 0.0;
    if (_chComplex) {
      for (var k = 0; k < _channelLength; k++) {
        final hr = _chTapRe[k], hi = _chTapIm[k];
        final xr = _chRe[_chPos + k], xi = _chIm[_chPos + k];
        yr += hr * xr - hi * xi;
        yi += hr * xi + hi * xr;
      }
    } else {
      for (var k = 0; k < _channelLength; k++) {
        final h = _chTapRe[k];
        yr += h * _chRe[_chPos + k];
        yi += h * _chIm[_chPos + k];
      }
    }
    _fastSquelch(yr * yr + yi * yi);
    return _demodulate(yr, yi);
  }

  void _fastSquelch(double p) {
    _fastPow += (p - _fastPow) * _fastAlpha;
    _blockPow += p;
    _blockCount++;
    final ref = _noiseRefDb;
    if (ref == null || squelchDb <= 0) return;
    final above = 10 * math.log(_fastPow + 1e-30) / math.ln10 - ref;
    if (above >= squelchDb && _lastFftAbove >= squelchDb - 6) {
      // kurz bestaetigen, damit einzelne Rauschspitzen nicht oeffnen
      if (_fastOpen || ++_openCount >= _openConfirm) {
        _fastOpen = true;
        _fastHang = _hangFor;
      }
    } else {
      _openCount = 0;
      if (above < squelchDb - 3) {
        _fastOpen = false;
        if (_fastHang > 0) _fastHang--;
      } else if (_fastOpen) {
        _fastHang = _hangFor;
      }
    }
  }

  double _demodulate(double re, double im) {
    double a;
    switch (_mode) {
      case SdrDemod.fm:
        final hz = _instantHz(re, im);
        _trackAfc(hz);
        // 2 kHz Hub (CB-Norm) -> etwa 0,8
        a = hz / 2500;
      case SdrDemod.am:
        _trackAfc(_instantHz(re, im));
        a = _demodAm(re, im);
      case SdrDemod.usb:
      case SdrDemod.lsb:
        final v = re;
        final env = v.abs();
        if (env > _agc) {
          _agc += (env - _agc) * 0.05;
        } else {
          _agc *= 0.99995;
        }
        if (_agc < 1e-7) _agc = 1e-7;
        a = v / _agc * 0.35;
    }
    // Gleichanteil weg, Tiefpass 3,4 kHz
    _hpState += (a - _hpState) * 0.002;
    a -= _hpState;
    final c = _lp;
    final y =
        c[0] * a + c[1] * _lpX1 + c[2] * _lpX2 - c[3] * _lpY1 - c[4] * _lpY2;
    _lpX2 = _lpX1;
    _lpX1 = a;
    _lpY2 = _lpY1;
    _lpY1 = y;
    // Ton verzoegern (50 ms), Squelch mit kurzer Rampe (4 ms)
    final delayed = _delay[_delayPos];
    _delay[_delayPos] = y;
    if (++_delayPos == _delayLen) _delayPos = 0;
    final target = squelchOpen ? 1.0 : 0.0;
    if (_hangSamples > 0) _hangSamples--;
    _gate += (target - _gate) * 0.005;
    final s = delayed * _gate;
    return s > 1 ? 1 : (s < -1 ? -1 : s);
  }

  /// Momentanfrequenz (Hz) aus der Phasendifferenz zweier Abtastwerte
  double _instantHz(double re, double im) {
    final dr = re * _prevRe + im * _prevIm;
    final di = im * _prevRe - re * _prevIm;
    _prevRe = re;
    _prevIm = im;
    return math.atan2(di, dr) * audioRate / (2 * math.pi);
  }

  /// AFC nachfuehren - nur bei deutlichem Signal, sonst Wert halten
  void _trackAfc(double residualHz) {
    if (!_afcSignal) return;
    final r = residualHz.clamp(-4000.0, 4000.0);
    _afcHz = (_afcHz + r * _afcRate).clamp(-_afcLimitHz, _afcLimitHz);
  }

  /// AM: Synchrondetektor (PLL auf den Traeger). Solange die PLL nicht
  /// eingerastet ist (sehr schwaches Signal, Einschwingen), Huellkurve.
  /// Ergebnis normiert auf den Traeger: 100 % Modulation -> 0,8.
  double _demodAm(double re, double im) {
    final m = math.sqrt(re * re + im * im);
    // Traeger der PLL abziehen
    final c = math.cos(_pllPhase), s = math.sin(_pllPhase);
    final ir = re * c + im * s;
    final qi = im * c - re * s;

    // Traegerpegel: Start sofort, steigt schnell (Signal kommt), faellt
    // langsam (Modulation soll nicht mitgeregelt werden)
    if (_amCarrier <= 0) {
      _amCarrier = m;
    } else if (_amSettle > 0) {
      // Einschwingen nach Kanal-/Betriebsartwechsel (50 ms)
      _amSettle--;
      _amCarrier += (m - _amCarrier) * 0.004;
    } else if (m > 3 * _amCarrier) {
      _amCarrier += (m - _amCarrier) * 0.02;
    } else {
      _amCarrier += (m - _amCarrier) * 0.0005;
    }
    final carrier = _amCarrier > 1e-9 ? _amCarrier : 1e-9;

    // Phasenfehler linear (Q/Traeger) statt atan2: Uebermodulation mit
    // Phasensprung bringt die PLL nicht aus dem Tritt
    final err = (qi / carrier).clamp(-1.0, 1.0);
    _pllFreq = (_pllFreq + _pllKi * err).clamp(-0.05, 0.05);
    _pllPhase += _pllFreq + _pllKp * err;
    if (_pllPhase > math.pi) _pllPhase -= 2 * math.pi;
    if (_pllPhase < -math.pi) _pllPhase += 2 * math.pi;

    // Einrasten: mittlerer cos(2 x Phasenfehler) nahe 1 - unempfindlich
    // gegen Phasenspruenge bei Uebermodulation
    final m2 = re * re + im * im;
    final cos2 = m2 > 1e-24 ? (ir * ir - qi * qi) / m2 : 0.0;
    _lockAvg += (cos2 - _lockAvg) * 0.002;
    if (_lockAvg > 0.9) {
      _amLocked = true;
    } else if (_lockAvg < 0.7) {
      _amLocked = false;
    }
    // Weich ueberblenden (ca. 20 ms)
    _syncMix += ((_amLocked ? 1.0 : 0.0) - _syncMix) * 0.001;
    final d = _syncMix * ir + (1 - _syncMix) * m;
    return (d - carrier) / carrier * 0.8;
  }

  // -------------------------------------------------------- Bandmessung
  void _analyze() {
    final re = _capRe, im = _capIm;
    for (var i = 0; i < _fftSize; i++) {
      re[i] *= _window[i];
      im[i] *= _window[i];
    }
    _fft.transform(re, im);
    for (var i = 0; i < _fftSize; i++) {
      final p = re[i] * re[i] + im[i] * im[i];
      _power[i] = _powerValid ? _power[i] * 0.5 + p * 0.5 : p;
    }
    _powerValid = true;

    final binHz = inputRate / _fftSize;
    final half = (_measureHalfWidth / binHz).round();
    final levels = Float32List(CbRfChannels.count);
    for (var ch = 1; ch <= CbRfChannels.count; ch++) {
      final bin = _binFor(CbRfChannels.hz(ch) - centerHz, binHz);
      var sum = 0.0;
      for (var b = bin - half; b <= bin + half; b++) {
        sum += _power[b & (_fftSize - 1)];
      }
      levels[ch - 1] = 10 * math.log(sum + 1e-20) / math.ln10;
    }
    final sorted = Float32List.fromList(levels)..sort();
    final floor = (sorted[39] + sorted[40]) / 2;
    final noise = baseline.update(levels, floor);

    // Squelch ueber die Bandmessung (Hysterese 2 dB) - nur bis der schnelle
    // Squelch seinen Rauschbezug gelernt hat
    final above = levels[_channel - 1] - noise[_channel - 1];
    _lastFftAbove = above;
    // AFC nur bei deutlichem Signal (sonst laeuft sie im Rauschen weg)
    _afcSignal = above >= 8;
    if (squelchDb <= 0) {
      _open = true;
    } else if (above >= squelchDb) {
      _open = true;
      _hangSamples = _hangFor;
    } else if (above < squelchDb - 2) {
      _open = false;
    }
    // Rauschbezug des schnellen Squelchs: Leistung im Kanal, solange die
    // Bandmessung den Kanal als ruhig sieht (umgerechnet auf "Rauschen")
    if (_blockCount > 0) {
      final blockDb =
          10 * math.log(_blockPow / _blockCount + 1e-30) / math.ln10;
      if (above < 6) {
        final ref = blockDb - (above > 0 ? above : 0);
        final old = _noiseRefDb;
        // grosser Sprung (z. B. Verstaerkung geaendert): sofort uebernehmen
        _noiseRefDb = old == null || (ref - old).abs() > 3
            ? ref
            : old * 0.8 + ref * 0.2;
      }
      _blockPow = 0;
      _blockCount = 0;
    }

    // Traegerlage im eingestellten Kanal (fuer den Abgleich)
    double? peak;
    if (above >= 10) {
      final center = _binFor(CbRfChannels.hz(_channel) - centerHz, binHz);
      var best = center;
      for (var b = center - half; b <= center + half; b++) {
        if (_power[b & (_fftSize - 1)] > _power[best & (_fftSize - 1)]) {
          best = b;
        }
      }
      final l = _power[(best - 1) & (_fftSize - 1)];
      final c = _power[best & (_fftSize - 1)];
      final r = _power[(best + 1) & (_fftSize - 1)];
      final den = l - 2 * c + r;
      final delta = den.abs() < 1e-30 ? 0.0 : 0.5 * (l - r) / den;
      final hz =
          (best + delta) * binHz - (CbRfChannels.hz(_channel) - centerHz);
      _peakAvg = _peakAvg == null ? hz : _peakAvg! * 0.8 + hz * 0.2;
      peak = _peakAvg;
    } else {
      _peakAvg = null;
    }

    // Schon wenige Spitzen am Anschlag verzerren AM hoerbar (FM merkt davon
    // kaum etwas): ab 0,02 % der Abtastwerte melden
    final overload = _clipTotal > 0 && _clipCount / _clipTotal > 0.0002;
    _clipCount = 0;
    _clipTotal = 0;
    final result = SdrLevels(
      channelDb: levels,
      floorDb: floor,
      noiseDb: noise,
      channel: _channel,
      squelchOpen: squelchOpen,
      peakOffsetHz: peak,
      overload: overload,
    );
    lastLevels = result;
    onLevels?.call(result);
  }

  /// FFT-Bin fuer eine Frequenzlage relativ zur Mitte (negativ = unten)
  static int _binFor(int offsetHz, double binHz) => (offsetHz / binHz).round();

  // ---------------------------------------------------------- Werkzeuge

  /// Tiefpass als gefensterter Sinc (Blackman), Verstaerkung 1
  static Float64List designLowpass(int length, double cutoffHz, int rate) {
    final h = Float64List(length);
    final fc = cutoffHz / rate;
    final mid = (length - 1) / 2;
    var sum = 0.0;
    for (var n = 0; n < length; n++) {
      final x = n - mid;
      final sinc = x == 0
          ? 2 * fc
          : math.sin(2 * math.pi * fc * x) / (math.pi * x);
      final w =
          0.42 -
          0.5 * math.cos(2 * math.pi * n / (length - 1)) +
          0.08 * math.cos(4 * math.pi * n / (length - 1));
      h[n] = sinc * w;
      sum += h[n];
    }
    for (var n = 0; n < length; n++) {
      h[n] /= sum;
    }
    return h;
  }

  static List<double> _biquadLowpass(double f, double rate, double q) {
    final w = 2 * math.pi * f / rate;
    final alpha = math.sin(w) / (2 * q);
    final cw = math.cos(w);
    final a0 = 1 + alpha;
    return [
      (1 - cw) / 2 / a0,
      (1 - cw) / a0,
      (1 - cw) / 2 / a0,
      -2 * cw / a0,
      (1 - alpha) / a0,
    ];
  }
}

/// Lernt je Kanal das Grundrauschen: niedriges Perzentil (20 %) der Pegel
/// der letzten Zeit (Standard: 1 Wert pro Sekunde, 2 Minuten). Dauerstoerungen
/// (z. B. erhoehtes Rauschen am Bandrand) gelten so nicht als belegt,
/// Sprache mit Pausen hebt den Wert kaum an.
class ChannelBaseline {
  ChannelBaseline({
    this.framesPerSample = 20,
    this.history = 120,
    this.minHistory = 10,
    this.percentile = 0.2,
  });

  final int framesPerSample;
  final int history;
  final int minHistory;
  final double percentile;

  final List<Float32List> _samples = <Float32List>[];
  Float32List? _noise;
  int _frames = 0;

  /// Neue Messung; liefert das Grundrauschen je Kanal (>= Rauschboden)
  Float32List update(Float32List levels, double floor) {
    if (_frames++ % framesPerSample == 0) {
      _samples.add(Float32List.fromList(levels));
      if (_samples.length > history) _samples.removeAt(0);
      if (_samples.length >= minHistory) _noise = _compute();
    }
    final out = Float32List(levels.length);
    final learned = _noise;
    for (var i = 0; i < levels.length; i++) {
      final n = learned == null ? floor : learned[i];
      out[i] = n > floor ? n : floor;
    }
    return out;
  }

  Float32List _compute() {
    final channels = _samples.first.length;
    final result = Float32List(channels);
    final column = Float32List(_samples.length);
    final index = ((_samples.length - 1) * percentile).floor();
    for (var c = 0; c < channels; c++) {
      for (var i = 0; i < _samples.length; i++) {
        column[i] = _samples[i][c];
      }
      column.sort();
      result[c] = column[index];
    }
    return result;
  }
}

/// Radix-2-FFT (in place)
class Fft {
  Fft(this.size)
    : assert(size > 1 && (size & (size - 1)) == 0),
      _cos = Float64List(size ~/ 2),
      _sin = Float64List(size ~/ 2),
      _rev = Int32List(size) {
    for (var i = 0; i < size ~/ 2; i++) {
      _cos[i] = math.cos(2 * math.pi * i / size);
      _sin[i] = -math.sin(2 * math.pi * i / size);
    }
    var bits = 0;
    while ((1 << bits) < size) {
      bits++;
    }
    for (var i = 0; i < size; i++) {
      var r = 0;
      for (var b = 0; b < bits; b++) {
        if ((i >> b) & 1 == 1) r |= 1 << (bits - 1 - b);
      }
      _rev[i] = r;
    }
  }

  final int size;
  final Float64List _cos;
  final Float64List _sin;
  final Int32List _rev;

  void transform(Float64List re, Float64List im) {
    for (var i = 0; i < size; i++) {
      final j = _rev[i];
      if (j > i) {
        final tr = re[i];
        re[i] = re[j];
        re[j] = tr;
        final ti = im[i];
        im[i] = im[j];
        im[j] = ti;
      }
    }
    for (var len = 2; len <= size; len <<= 1) {
      final half = len >> 1;
      final step = size ~/ len;
      for (var start = 0; start < size; start += len) {
        for (var k = 0; k < half; k++) {
          final wr = _cos[k * step], wi = _sin[k * step];
          final a = start + k, b = a + half;
          final xr = re[b] * wr - im[b] * wi;
          final xi = re[b] * wi + im[b] * wr;
          re[b] = re[a] - xr;
          im[b] = im[a] - xi;
          re[a] += xr;
          im[a] += xi;
        }
      }
    }
  }
}
