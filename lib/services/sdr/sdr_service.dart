import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/enums.dart';
import '../../platform/win_wave_audio.dart';
import '../../state/radio_controller.dart';
import '../app_logger.dart';
import 'rtlsdr_bindings.dart';
import 'sdr_devices.dart';
import 'sdr_driver_setup.dart';
import 'sdr_dsp.dart';
import 'sdr_worker.dart';

enum SdrState { off, starting, on, failed }

/// SDR-Bandbild fuer das Spektrum im Hauptfenster (Index = Kanal - 1)
class SdrSpectrum {
  const SdrSpectrum({required this.bars, required this.busy});

  /// Balkenhoehe 0..1 (0-50 dB ueber dem Rauschboden, wie im SDR-Fenster)
  final List<double> bars;

  /// Kanal belegt (wie im SDR-Fenster: Signal ueber Squelch, mind. 8 dB)
  final List<bool> busy;
}

/// Gespeicherte SDR-Einstellungen
class SdrSettings {
  const SdrSettings({
    this.gainAuto = false,
    this.gainTenthDb = 297,
    this.volume = 0.8,
    this.outputDevice = '',
    this.ppm = 0,
    this.correctionHz = 0,
    this.squelchTrimDb = 0,
  });

  factory SdrSettings.fromJson(Map<String, dynamic> j) => SdrSettings(
    gainAuto: j['gainAuto'] as bool? ?? false,
    gainTenthDb: (j['gain'] as num?)?.toInt() ?? 297,
    volume: ((j['vol'] as num?)?.toDouble() ?? 0.8).clamp(0.0, 1.0),
    outputDevice: j['out'] as String? ?? '',
    ppm: ((j['ppm'] as num?)?.toInt() ?? 0).clamp(-200, 200),
    correctionHz: ((j['hz'] as num?)?.toDouble() ?? 0).clamp(-20000.0, 20000.0),
    squelchTrimDb: ((j['sqlTrim'] as num?)?.toDouble() ?? 0).clamp(
      -squelchTrimLimit,
      squelchTrimLimit,
    ),
  );

  /// Grenze der Squelch-Feinjustierung (dB)
  static const double squelchTrimLimit = 10;

  /// Automatische Verstaerkung (Tuner-AGC) statt fester Stufe
  final bool gainAuto;

  /// Feste Verstaerkung in 1/10 dB (Stufen des Tuners)
  final int gainTenthDb;

  /// Lautstaerke des SDR-Tons (zusaetzlich zum LAUTST.-Regler)
  final double volume;

  /// Ausgabegeraet (Name), leer = Windows-Standard
  final String outputDevice;

  /// Quarzkorrektur des Sticks
  final int ppm;

  /// Feinabgleich in Hz
  final double correctionHz;

  /// Squelch-Feinjustierung: verschiebt die Schwelle des SQUELCH-Reglers
  /// fuer den SDR-Empfang (dB, + = spaeter oeffnen)
  final double squelchTrimDb;

  SdrSettings copyWith({
    bool? gainAuto,
    int? gainTenthDb,
    double? volume,
    String? outputDevice,
    int? ppm,
    double? correctionHz,
    double? squelchTrimDb,
  }) => SdrSettings(
    gainAuto: gainAuto ?? this.gainAuto,
    gainTenthDb: gainTenthDb ?? this.gainTenthDb,
    volume: volume ?? this.volume,
    outputDevice: outputDevice ?? this.outputDevice,
    ppm: ppm ?? this.ppm,
    correctionHz: correctionHz ?? this.correctionHz,
    squelchTrimDb: (squelchTrimDb ?? this.squelchTrimDb).clamp(
      -squelchTrimLimit,
      squelchTrimLimit,
    ),
  );

  Map<String, Object> toJson() => {
    'gainAuto': gainAuto,
    'gain': gainTenthDb,
    'vol': volume,
    'out': outputDevice,
    'ppm': ppm,
    'hz': correctionHz,
    'sqlTrim': squelchTrimDb,
  };
}

/// SDR-Empfang (Phase 1: nur Empfang, RTL-SDR). Folgt Kanal, MODE,
/// Clarifier, Squelch und Lautstaerke des Funkgeraets, ohne dort etwas zu
/// veraendern. Senden ist gesperrt.
class SdrService extends ChangeNotifier {
  SdrService(
    this.radio, {
    SdrDriverSetup? driverSetup,
    List<SdrUsbDevice> Function()? scanDevices,
  }) : driverSetup = driverSetup ?? SdrDriverSetup(),
       _scanDevices = scanDevices ?? SdrDeviceScanner.scan {
    radio.addListener(_onRadio);
  }

  /// Startet das mitinstallierte Zadig (USB-Treiber einrichten)
  final SdrDriverSetup driverSetup;

  /// Geraeteliste von Windows (fuer Tests austauschbar)
  final List<SdrUsbDevice> Function() _scanDevices;

  static const String _prefsKey = 'sdr';

  final RadioController radio;

  SdrState state = SdrState.off;
  String status = 'Aus';
  SdrSettings settings = const SdrSettings();

  /// Erkannte Geraete (Windows-Geraeteliste)
  List<SdrUsbDevice> devices = const [];

  /// Von rtlsdr.dll gefundene Sticks
  List<RtlStickInfo> sticks = const [];
  bool libraryAvailable = false;
  int selectedStick = 0;

  /// Laufender Stick
  String tuner = '';
  List<int> gains = const [];
  SdrLevels? levels;
  DateTime? _levelsAt;

  /// Hinweis, wenn die Verstaerkung wegen Uebersteuerung gesenkt wurde
  String gainNote = '';
  DateTime? _lastGainDrop;

  RtlSdrLib? _lib;
  Isolate? _isolate;
  ReceivePort? _port;
  SdrControl? _control;
  Pointer<Void>? _dev;
  WaveOutput? _out;
  Completer<void>? _closed;
  int _written = 0;
  DateTime? _audioStart;
  bool _disposed = false;

  bool get running => state == SdrState.on;

  /// Squelch-Schwelle aus dem SQUELCH-Regler (0 = offen, sonst 3-30 dB),
  /// verschoben um die Feinjustierung im SDR-Fenster (mind. 1 dB)
  static double squelchDbFor(double knob, [double trimDb = 0]) {
    if (knob <= 0.03) return 0;
    return (3 + knob * 27 + trimDb).clamp(1.0, 40.0).toDouble();
  }

  double get squelchDb => squelchDbFor(radio.squelch, settings.squelchTrimDb);

  /// Signal auf dem Kanal (fuer SCAN): mindestens 8 dB ueber dem Rauschen
  /// bzw. ueber der Squelch-Schwelle, und Messung nicht aelter als 1 s
  bool carrierOn(int channel) {
    final l = levels;
    final at = _levelsAt;
    if (!running || l == null || at == null) return false;
    if (DateTime.now().difference(at) > const Duration(seconds: 1)) {
      return false;
    }
    final threshold = squelchDb < 8 ? 8.0 : squelchDb;
    return l.aboveNoise(channel) >= threshold;
  }

  /// Bandbild fuer das Haupt-Spektrum; null, solange der Empfang aus ist
  /// oder keine aktuelle Messung vorliegt (dann bleibt alles wie bisher)
  SdrSpectrum? get spectrum {
    final l = levels;
    final at = _levelsAt;
    if (!running || l == null || at == null) return null;
    if (DateTime.now().difference(at) > const Duration(seconds: 1)) {
      return null;
    }
    final threshold = squelchDb < 8 ? 8.0 : squelchDb;
    return SdrSpectrum(
      bars: [
        for (var ch = 1; ch <= 80; ch++) l.aboveFloor(ch).clamp(0.0, 50.0) / 50,
      ],
      busy: [for (var ch = 1; ch <= 80; ch++) l.aboveNoise(ch) >= threshold],
    );
  }

  /// RTL-SDR steckt, aber ohne WinUSB-Treiber (null = alles in Ordnung)
  SdrUsbDevice? get driverMissingDevice {
    for (final d in devices) {
      if (d.hardware == SdrHardware.rtlSdr && !d.driverOk) return d;
    }
    return null;
  }

  /// "USB-Treiber jetzt einrichten": Zadig starten (sonst Webseite)
  ZadigLaunch openDriverSetup() {
    final result = driverSetup.launch();
    AppLogger.info('SDR', 'Treiber-Einrichtung: ${result.name}');
    return result;
  }

  // ---------------------------------------------- S-Meter Hauptoberflaeche

  /// Signal (dB ueber dem Rauschboden bei Bezugsverstaerkung) -> S-Meter
  /// der Hauptoberflaeche (0..1). Die Anzeige hat 13 Segmente mit
  /// Beschriftung 1-3-5-7-9-+20-+40 in gleichen Abstaenden:
  /// S1..S9 = 0..2/3, S9..S9+40 = 2/3..1.
  ///
  /// Skala: S1 = Rauschboden, 4 dB je S-Stufe bis S9 (32 dB), darueber dB
  /// fuer dB (S9+10 = 42, S9+20 = 52, S9+40 = 72 dB). Der 8-Bit-Stick hat
  /// rund 50 dB Dynamik - mit 6 dB je Stufe kaeme ein starkes Ortssignal
  /// kaum ueber S8.
  static double sMeterFor(double signalDb) {
    if (signalDb <= 0) return 0;
    if (signalDb <= sMeterS9Db) return signalDb / sMeterS9Db * 2 / 3;
    return (2 / 3 + (signalDb - sMeterS9Db) / 120).clamp(0.0, 1.0).toDouble();
  }

  /// dB ueber dem Rauschboden fuer S9
  static const double sMeterS9Db = 32;

  /// Text wie am Geraet: "S5", "S9", "S9+20"
  static String sTextFor(double signalDb) {
    if (signalDb < 4) return 'S1';
    if (signalDb < sMeterS9Db) return 'S${(1 + signalDb / 4).floor()}';
    final over = ((signalDb - sMeterS9Db) / 5).floor() * 5;
    return over <= 0 ? 'S9' : 'S9+$over';
  }

  double _meter = 0;
  double _meterDb = 0;
  int _meterChannel = 0;

  /// Rauschboden bei Bezugsverstaerkung: Pegel minus Verstaerkung, gelernt
  /// bei Verstaerkung ab 20 dB (darunter ueberwiegt das Eigenrauschen)
  double? _noiseRefDb;

  /// Signal des Kanals in dB ueber dem Rauschboden, unabhaengig von der
  /// Verstaerkung (RF-GAIN, Uebersteuerungs-Absenkung): ein Sender zeigt
  /// dieselbe S-Stufe, egal wie weit die Verstaerkung gerade steht.
  double _signalDb(SdrLevels l, int ch) {
    final g = _appliedGain;
    final ref = _noiseRefDb;
    if (g == null || ref == null) return l.aboveFloor(ch); // Tuner-Automatik
    return l.channelDb[ch - 1] - g / 10 - ref;
  }

  /// Geglaetteter S-Meter-Pegel des eingestellten Kanals (wie ein echtes
  /// Geraet: schnell hoch, ruhig herunter). 0, solange der SDR aus ist.
  double sMeterLevel() {
    final at = _levelsAt;
    if (!running || levels == null || at == null || !radio.power) return 0;
    if (DateTime.now().difference(at) > const Duration(seconds: 1)) return 0;
    if (_meterChannel != radio.channel) return 0; // neue Messung abwarten
    return _meter;
  }

  /// S-Stufe als Text (SDR-Fenster), passend zum S-Meter
  String get sText => sMeterLevel() <= 0 ? 'S1' : sTextFor(_meterDb);

  /// Bei jeder Bandmessung (20/s) nachfuehren
  void _updateMeter() {
    final l = levels;
    if (l == null) return;
    final g = _appliedGain;
    if (g != null && g >= 200) {
      final ref = l.floorDb - g / 10;
      final old = _noiseRefDb;
      _noiseRefDb = old == null
          ? ref
          : old + (ref - old) * (ref < old ? 0.2 : 0.01);
    }
    // Kurz nach einer Verstaerkungsaenderung passen Messung und Verstaerkung
    // noch nicht zusammen: Anzeige halten statt zucken
    final changed = _gainChangedAt;
    if (changed != null &&
        DateTime.now().difference(changed) <
            const Duration(milliseconds: 250)) {
      return;
    }
    final ch = radio.channel;
    // Rauschen (unter 4 dB ueber dem Grundrauschen des Kanals) bleibt dunkel
    final db = l.aboveNoise(ch) < 4 ? 0.0 : _signalDb(l, ch);
    final target = sMeterFor(db);
    if (ch != _meterChannel) {
      // Kanalwechsel: sofort der neue Kanal, kein Nachlaufen des alten
      _meter = target;
      _meterDb = db;
      _meterChannel = ch;
    } else if (target > _meter) {
      _meter += (target - _meter) * 0.5; // Anstieg ca. 0,1 s
      _meterDb += (db - _meterDb) * 0.5;
    } else {
      _meter += (target - _meter) * 0.2; // Abfall ca. 0,25 s
      _meterDb += (db - _meterDb) * 0.2;
    }
    if (_meter < 0.005) _meter = 0;
  }

  // ------------------------------------------------------ RF-GAIN-Regler

  /// RF-GAIN-Regler des Funkgeraets als Daempfung: ganz rechts = die im
  /// SDR-Fenster eingestellte Verstaerkung, ganz links = 40 dB weniger
  static const double rfGainRangeDb = 40;

  /// Daempfung durch den RF-GAIN-Regler (dB)
  double get rfAttenuationDb =>
      (1 - radio.rfGain.clamp(0.0, 1.0)) * rfGainRangeDb;

  /// Naechste Verstaerkungsstufe des Tuners
  static int nearestGain(List<int> gains, int target) {
    if (gains.isEmpty) return target < 0 ? 0 : target;
    var best = gains.first;
    for (final g in gains) {
      if ((g - target).abs() < (best - target).abs()) best = g;
    }
    return best;
  }

  /// Verstaerkung am Stick (1/10 dB) fuer eine Grundverstaerkung
  int _effectiveFor(int baseTenthDb) => nearestGain(
    gains,
    (baseTenthDb - rfAttenuationDb * 10).round().clamp(0, 1000),
  );

  /// Tatsaechlich am Stick eingestellte Verstaerkung (1/10 dB), null =
  /// Tuner-Automatik
  int? get stickGainTenthDb => settings.gainAuto
      ? null
      : (_appliedGain ?? _effectiveFor(settings.gainTenthDb));

  /// Am Stick gesetzte Verstaerkung (null = Automatik / noch nicht gesetzt)
  int? _appliedGain;

  /// Nur fuer Tests: Verstaerkung am Stick vorgeben (ohne Stick)
  @visibleForTesting
  set debugAppliedGain(int? tenthDb) {
    _appliedGain = tenthDb;
    _gainChangedAt = null;
  }

  DateTime? _gainChangedAt;

  // ----------------------------------------------------------- Laden  // ----------------------------------------------------------- Laden
  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        settings = SdrSettings.fromJson(
          jsonDecode(raw) as Map<String, dynamic>,
        );
      }
    } catch (e) {
      AppLogger.warn('SDR', 'Einstellungen nicht lesbar', e);
    }
    _notify();
  }

  /// Verstaerkung vor der automatischen Absenkung (gespeicherter Wert)
  (bool, int)? _storedGain;

  void _save() {
    final g = _storedGain;
    if (g != null) {
      // Absenkung aktiv: gespeicherte Verstaerkung nicht ueberschreiben
      _write(settings.copyWith(gainAuto: g.$1, gainTenthDb: g.$2));
      return;
    }
    _write(settings);
  }

  void _write(SdrSettings value) {
    final data = jsonEncode(value.toJson());
    unawaited(
      SharedPreferences.getInstance()
          .then((p) => p.setString(_prefsKey, data))
          .catchError((Object _) => false),
    );
  }

  /// Geraete neu erkennen (Windows-Liste und rtlsdr.dll)
  void refresh() {
    devices = _scanDevices();
    _lib ??= RtlSdrLib.load();
    libraryAvailable = _lib != null;
    if (!running && _lib != null) {
      try {
        sticks = _lib!.sticks();
      } catch (e) {
        sticks = const [];
        AppLogger.warn('SDR', 'Sticks nicht lesbar', e);
      }
    }
    if (selectedStick >= sticks.length) selectedStick = 0;
    if (state == SdrState.off) status = _idleText();
    _notify();
  }

  String _idleText() {
    if (!libraryAvailable) return 'rtlsdr.dll fehlt – Empfang nicht möglich';
    final rtl = devices.where((d) => d.hardware == SdrHardware.rtlSdr);
    if (rtl.isNotEmpty && !rtl.first.driverOk) {
      return 'RTL-SDR erkannt, aber WinUSB-Treiber fehlt (Zadig: Interface 0)';
    }
    if (sticks.isEmpty) {
      if (devices.isNotEmpty) {
        return 'Kein empfangsbereiter RTL-SDR – ${devices.first.hardware.label} '
            'wird in Phase 1 nicht unterstützt';
      }
      return 'Kein SDR gefunden – Stick anstecken und AKTUALISIEREN';
    }
    return 'Bereit: ${sticks[selectedStick].product.isEmpty ? sticks[selectedStick].name : sticks[selectedStick].product}';
  }

  // ------------------------------------------------------ Einstellungen
  /// [user]: Handeinstellung (loescht den Uebersteuerungs-Hinweis).
  /// [persist]: false = nur fuer diese Sitzung (automatische Absenkung)
  void setSettings(SdrSettings next, {bool user = false, bool persist = true}) {
    final old = settings;
    if (user &&
        (old.gainAuto != next.gainAuto ||
            old.gainTenthDb != next.gainTenthDb)) {
      gainNote = '';
      _storedGain = null; // Handeinstellung gilt und wird gespeichert
    }
    settings = next;
    // Automatische Absenkung: gespeicherte Verstaerkung bleibt erhalten
    if (!persist) _storedGain ??= (old.gainAuto, old.gainTenthDb);
    _save();
    final dev = _dev;
    final lib = _lib;
    if (running && dev != null && lib != null) {
      if (old.ppm != next.ppm) lib.setFreqCorrection(dev, next.ppm);
      if (old.gainAuto != next.gainAuto ||
          old.gainTenthDb != next.gainTenthDb) {
        _applyGain(lib, dev);
      }
    }
    _syncControl();
    _notify();
  }

  void _applyGain(RtlSdrLib lib, Pointer<Void> dev) {
    if (settings.gainAuto) {
      lib.setTunerGainMode(dev, 0);
      _appliedGain = null;
    } else {
      final g = _effectiveFor(settings.gainTenthDb);
      lib.setTunerGainMode(dev, 1);
      lib.setTunerGain(dev, g);
      _appliedGain = g;
    }
    _gainChangedAt = DateTime.now();
  }

  /// RF-GAIN-Regler bewegt: neue Stufe am Stick setzen (nur bei Aenderung)
  void _followRfGain() {
    final dev = _dev;
    final lib = _lib;
    if (!running || dev == null || lib == null || settings.gainAuto) return;
    if (_effectiveFor(settings.gainTenthDb) == _appliedGain) return;
    _applyGain(lib, dev);
    _notify();
  }

  /// Naechst kleinere Verstaerkungsstufe des Tuners (null = schon ganz unten)
  static int? lowerGain(List<int> gains, int current) {
    int? best;
    for (final g in gains) {
      if (g < current && (best == null || g > best)) best = g;
    }
    return best;
  }

  /// Uebersteuerung (z. B. Handfunkgeraet direkt neben dem Stick):
  /// Verstaerkung stufenweise senken. Sonst verzerrt AM hoerbar.
  void _reduceGain() {
    if (state != SdrState.on || gains.isEmpty) return;
    final now = DateTime.now();
    final last = _lastGainDrop;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 300)) {
      return;
    }
    _lastGainDrop = now;
    final sorted = [...gains]..sort();
    int? next;
    if (settings.gainAuto) {
      // Tuner-Regelung reicht nicht: auf feste Stufe um 20 dB wechseln
      next = sorted.lastWhere((g) => g <= 200, orElse: () => sorted.first);
    } else {
      // Grundverstaerkung so weit senken, bis die Stufe am Stick (nach
      // RF-GAIN-Daempfung) tatsaechlich kleiner wird
      final now = _effectiveFor(settings.gainTenthDb);
      int? base = settings.gainTenthDb;
      while (base != null && _effectiveFor(base) >= now) {
        base = lowerGain(sorted, base);
      }
      next = base;
    }
    if (next == null) {
      gainNote =
          'Übersteuert bei kleinster Verstärkung – Abstand zum Sender vergrößern';
      return;
    }
    setSettings(
      settings.copyWith(gainAuto: false, gainTenthDb: next),
      persist: false,
    );
    final atStick = _effectiveFor(next);
    gainNote =
        'Übersteuert – Verstärkung automatisch auf '
        '${(atStick / 10).toStringAsFixed(1).replaceAll('.', ',')} dB gesenkt';
    AppLogger.info('SDR', gainNote);
  }

  /// Feinabgleich auf den Traeger im eingestellten Kanal
  bool calibrateOnCarrier() {
    final peak = levels?.peakOffsetHz;
    if (!running || peak == null) return false;
    setSettings(settings.copyWith(correctionHz: (peak / 10).round() * 10.0));
    AppLogger.info(
      'SDR',
      'Feinabgleich auf Träger: ${settings.correctionHz} Hz',
    );
    return true;
  }

  // ------------------------------------------------------- Start/Stopp
  Future<void> start() async {
    if (state == SdrState.on || state == SdrState.starting) return;
    refresh();
    if (!libraryAvailable) {
      return _fail('rtlsdr.dll fehlt – Empfang nicht möglich');
    }
    if (sticks.isEmpty) return _fail(_idleText());
    state = SdrState.starting;
    status = 'Starte Empfang …';
    levels = null;
    gainNote = '';
    // Automatische Absenkung gilt nur bis zum Ausschalten
    final stored = _storedGain;
    if (stored != null) {
      settings = settings.copyWith(gainAuto: stored.$1, gainTenthDb: stored.$2);
      _storedGain = null;
    }
    _notify();

    final control = SdrControl.allocate();
    _control = control;
    _syncControl();
    final port = ReceivePort();
    _port = port;
    _closed = Completer<void>();
    port.listen((m) => handleMessage(m as List<Object?>));
    try {
      _isolate = await Isolate.spawn(
        sdrWorkerMain,
        SdrWorkerArgs(
          port: port.sendPort,
          deviceIndex: sticks[selectedStick].index,
          controlAddress: control.address,
          ppm: settings.ppm,
          gainTenthDb: settings.gainAuto
              ? null
              : _effectiveFor(settings.gainTenthDb),
        ),
        debugName: 'SDR-Empfang',
      );
    } catch (e) {
      _cleanup();
      return _fail('Empfang konnte nicht starten: $e');
    }
  }

  /// Nachrichten des Empfangs-Isolates
  @visibleForTesting
  void handleMessage(List<Object?> m) {
    switch (m[0]) {
      case 'ready':
        _dev = Pointer<Void>.fromAddress(m[1]! as int);
        tuner = m[2]! as String;
        gains = List<int>.from(m[3]! as List);
        // Jetzt sind die Stufen bekannt: RF-GAIN genau auf eine Stufe setzen
        _appliedGain = null;
        final lib = _lib;
        if (lib != null) _applyGain(lib, _dev!);
        _openAudio();
        state = SdrState.on;
        final stick = sticks.isEmpty ? null : sticks[selectedStick];
        status =
            'Empfang läuft · ${stick?.product ?? 'RTL-SDR'} · Tuner $tuner';
        AppLogger.info('SDR', status);
      case 'audio':
        _playAudio(m[1]! as Float32List);
        return; // ohne notify
      case 'levels':
        final peak = m[6]! as double;
        levels = SdrLevels(
          channelDb: m[1]! as Float32List,
          floorDb: m[2]! as double,
          noiseDb: m[3]! as Float32List,
          channel: m[4]! as int,
          squelchOpen: m[5]! as bool,
          peakOffsetHz: peak.isNaN ? null : peak,
          overload: m[7]! as bool,
        );
        _levelsAt = DateTime.now();
        _updateMeter();
        if (levels!.overload) _reduceGain();
      case 'error':
        AppLogger.warn('SDR', m[1]! as String);
        _cleanup();
        _closed?.complete();
        _fail(m[1]! as String);
        return;
      case 'closed':
        final reason = m[1]! as String;
        final unexpected = state == SdrState.on && reason != 'beendet';
        _cleanup();
        if (!(_closed?.isCompleted ?? true)) _closed!.complete();
        if (unexpected) {
          _fail(reason);
          return;
        }
        state = SdrState.off;
        status = 'Aus';
    }
    _notify();
  }

  Future<void> stop() async {
    if (state == SdrState.off || state == SdrState.failed) return;
    final dev = _dev;
    final lib = _lib;
    status = 'Stoppe …';
    _notify();
    if (dev != null && lib != null) {
      lib.cancelAsync(dev);
      try {
        await _closed?.future.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        AppLogger.warn('SDR', 'Empfang reagiert nicht – Isolate beendet');
        _isolate?.kill(priority: Isolate.immediate);
        _cleanup(freeControl: false);
      }
    } else {
      _isolate?.kill(priority: Isolate.immediate);
      _cleanup(freeControl: false);
    }
    state = SdrState.off;
    status = 'Aus';
    levels = null;
    _notify();
  }

  void _cleanup({bool freeControl = true}) {
    _out?.close();
    _out = null;
    _port?.close();
    _port = null;
    _isolate = null;
    _dev = null;
    _appliedGain = null;
    if (freeControl) _control?.free();
    _control = null;
  }

  void _fail(String text) {
    state = SdrState.failed;
    status = text;
    levels = null;
    _notify();
  }

  // ------------------------------------------------------------- Audio
  void _openAudio() {
    var id = -1; // Windows-Standard
    if (settings.outputDevice.isNotEmpty) {
      for (final d in WinWaveAudio.outputDevices()) {
        if (d.name == settings.outputDevice) id = d.id;
      }
    }
    try {
      _out = WaveOutput.open(id, sampleRate: CbReceiverDsp.audioRate);
      _written = 0;
      _audioStart = null;
    } catch (e) {
      AppLogger.warn('SDR', 'Audioausgang nicht verfügbar', e);
      _out = null;
    }
  }

  /// Anderen Ausgang waehlen (wirkt sofort)
  void setOutputDevice(String name) {
    setSettings(settings.copyWith(outputDevice: name));
    if (running) {
      _out?.close();
      _openAudio();
    }
  }

  void _playAudio(Float32List audio) {
    final out = _out;
    if (out == null || audio.isEmpty) return;
    // Uhren von Stick und Soundkarte laufen minimal auseinander: mehr als
    // 1 s Vorlauf -> Block auslassen, damit die Verzoegerung nicht waechst
    final now = DateTime.now();
    _audioStart ??= now;
    final played =
        now.difference(_audioStart!).inMicroseconds *
        CbReceiverDsp.audioRate ~/
        1000000;
    if (_written - played > CbReceiverDsp.audioRate * 3 ~/ 2) return;
    final gain = radio.power ? radio.volume * settings.volume * 32767 : 0.0;
    final pcm = Int16List(audio.length);
    for (var i = 0; i < audio.length; i++) {
      pcm[i] = (audio[i] * gain).round().clamp(-32768, 32767);
    }
    out.write(pcm);
    _written += pcm.length;
  }

  // ------------------------------------------------- Funkgeraet folgen
  void _onRadio() {
    _syncControl();
    _followRfGain();
  }

  void _syncControl() {
    final c = _control;
    if (c == null) return;
    c.write(
      channel: radio.channel,
      mode: switch (radio.modulation) {
        Modulation.fm => SdrDemod.fm,
        Modulation.am => SdrDemod.am,
        Modulation.usb => SdrDemod.usb,
        Modulation.lsb => SdrDemod.lsb,
      },
      correctionHz: settings.correctionHz,
      clarifierHz: radio.clarifierActive ? (radio.clarifier - 0.5) * 1200 : 0,
      squelchDb: squelchDb,
      mute: !radio.power,
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    radio.removeListener(_onRadio);
    final dev = _dev;
    if (dev != null) _lib?.cancelAsync(dev);
    _out?.close();
    _out = null;
    _port?.close();
    _disposed = true;
    super.dispose();
  }
}
