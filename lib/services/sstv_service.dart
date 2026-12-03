import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../audio/audio_engine.dart';
import '../audio/audio_packet.dart';
import '../audio/mulaw.dart';
import '../config/app_config.dart';
import '../state/radio_controller.dart';
import 'mqtt_service.dart';
import 'external_audio_port.dart';
import 'sstv_audio_receiver.dart';
import 'sstv_image_store.dart';
import 'sstv_repeater.dart';
import 'sstv_modem.dart';
import 'sstv_overlay.dart';
import 'app_logger.dart';

class SstvService extends ChangeNotifier {
  SstvService(this.radio, {SstvImageStore? store})
    : store = store ?? SstvImageStore() {
    _audioSubscription = radio.mqtt.audioStream.listen(_onAudio);
    _controlSubscription = radio.mqtt.ctlStream.listen(_onControl);
    _gatewaySubscription = radio.digitalPcmStream.listen(_onGatewayAudio);
    unawaited(_loadInitialRecent());
    unawaited(audio.load());
    unawaited(_loadRepeaterInterval());
    _repeaterTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
      if (await repeater.tick()) _notify();
    });
  }

  // ------------------------------------------------------------ Repeater

  /// Sendet das zuletzt empfangene Bild in festem Abstand erneut (aus nach
  /// jedem Programmstart; das Intervall wird gespeichert).
  late final SstvRepeater repeater = SstvRepeater(
    isBusy: _repeaterBusy,
    lastImage: () => _lastReceived,
    send: _sendRepeat,
  );
  Timer? _repeaterTimer;
  RepeaterImage? _lastReceived;
  static const String _repeaterIntervalKey = 'sstvRepeaterMinutes';

  /// Hat der Repeater ein Bild zum erneuten Senden?
  bool get repeaterHasImage => _lastReceived != null;

  void setRepeaterEnabled(bool value) {
    repeater.setEnabled(value);
    AppLogger.info(
      'SSTV',
      'Repeater ${value ? 'an (alle ${repeater.intervalMinutes} min)' : 'aus'}',
    );
    _notify();
  }

  void setRepeaterInterval(int minutes) {
    repeater.setInterval(minutes);
    unawaited(
      SharedPreferences.getInstance()
          .then((p) => p.setInt(_repeaterIntervalKey, minutes))
          .catchError((Object _) => false),
    );
    _notify();
  }

  Future<void> _loadRepeaterInterval() async {
    try {
      final minutes = (await SharedPreferences.getInstance()).getInt(
        _repeaterIntervalKey,
      );
      if (minutes != null && !_isDisposed) {
        repeater.setInterval(minutes);
        _notify();
      }
    } catch (_) {}
  }

  /// Kanal frei? Nur senden, wenn das SSTV-Fenster offen ist, Kanal 25
  /// gewaehlt, das Netz verbunden und niemand sendet oder empfaengt.
  bool _repeaterBusy() =>
      !active ||
      !channelReady ||
      sending ||
      loadingImage ||
      receiving ||
      decoding ||
      _externalActive ||
      radio.transmitting ||
      radio.digitalTransmitActive ||
      radio.audio.rxActive ||
      radio.mqtt.state != LinkState.online;

  /// Empfangenes Bild unveraendert erneut senden (ohne zusaetzliche
  /// Einblendung, damit Rufzeichen/Uhrzeit des Absenders erhalten bleiben).
  Future<void> _sendRepeat(RepeaterImage image) async {
    final mode = image.$2 ?? selectedMode;
    sending = true;
    progress = 0;
    status = 'Repeater: sende letztes Bild erneut (${mode.label}) …';
    lastError = null;
    _notify();
    try {
      await radio.transmitDigitalAudio(
        mode: AudioPacket.sstvLinearPcmModulation,
        requiredChannel: 25,
        frames: audio.tee(
          SstvModem.encodeImage(
            image.$1,
            mode,
            onProgress: (value) {
              progress = value;
              _notify();
            },
          ),
        ),
      );
      AppLogger.info('SSTV', 'Repeater: Bild erneut gesendet (${mode.label})');
    } finally {
      sending = false;
      _notify();
    }
  }

  /// Soundkarte fuer SSTV: RX-Eingang (Empfang) und TX-Ausgang (Senden)
  final ExternalAudioPort audio = ExternalAudioPort('sstv');

  late final SstvAudioReceiver _audioReceiver = SstvAudioReceiver(
    onStart: _onExternalStart,
    onSamples: _onExternalSamples,
    onEnd: _onExternalEnd,
    onUnknownVis: (code) {
      status =
          'RX: SSTV-Kopf erkannt, Modus nicht unterstützt '
          '(VIS 0x${code.toRadixString(16).toUpperCase()})';
      _notify();
    },
  );

  /// Modus des gerade vom Audioeingang empfangenen Bildes (sonst null)
  SstvMode? _externalMode;
  bool _externalActive = false;

  /// Empfangsmodus: vom Audioeingang erkannt (VIS) oder der gewaehlte
  SstvMode get _rxMode => _externalMode ?? selectedMode;

  /// RX am Audioeingang aktiv?
  bool get rxListening => audio.rxActive;

  /// RX am gewaehlten Audioeingang ein-/ausschalten
  void toggleRx() {
    if (audio.rxActive) {
      _stopExternalRx();
      status = 'RX aus';
    } else if (audio.startRx(_onExternalAudio)) {
      _audioReceiver.reset();
      status = 'RX: warte auf SSTV-Signal · ${audio.inputName}';
    } else {
      status = 'RX: ${audio.error ?? 'Eingang nicht verfügbar'}';
    }
    _notify();
  }

  void _stopExternalRx() {
    audio.stopRx();
    _audioReceiver.reset();
    if (_externalActive) {
      _externalActive = false;
      unawaited(_finishReceive());
    }
  }

  void _onExternalAudio(Int16List block) {
    // Waehrend eigener Sendung nicht empfangen (wie beim Funkgeraet)
    if (!active || sending) {
      _audioReceiver.reset();
      return;
    }
    _audioReceiver.add(block);
  }

  void _onExternalStart(SstvMode mode) {
    if (receiving || decoding) {
      // Bild aus dem Netz laeuft bereits: dieses nicht vermischen
      _externalActive = false;
      status = 'RX: ${mode.label} erkannt, aber Empfang läuft bereits';
      _notify();
      return;
    }
    _externalActive = true;
    _externalMode = mode;
    _receiveSamples.clear();
    status = 'RX: ${mode.label} erkannt (VIS) · ${audio.inputName}';
    AppLogger.info('SSTV', 'RX vom Audioeingang: ${mode.label} erkannt');
    _notify();
  }

  void _onExternalSamples(Int16List samples) {
    if (_externalActive) _appendSamples(samples);
  }

  void _onExternalEnd() {
    if (!_externalActive) return;
    _externalActive = false;
    unawaited(_finishReceive());
  }

  static const int _maximumImageBytes = 32 * 1024 * 1024;

  /// Laengster Empfang (180 s); das laengste Bild (Martin 1) dauert ca. 115 s.
  static const int _maximumReceiveSamples = 180 * SstvModem.sampleRate;

  /// Bis zu dieser Luecke (10 s) werden verlorene Netzpakete durch Stille
  /// ersetzt, damit die Zeilen des Bildes an ihrer Position bleiben.
  static const int _maximumFilledPackets = 500;

  final RadioController radio;
  final SstvImageStore store;
  final List<int> _receiveSamples = <int>[];
  int? _lastSender;
  int? _lastSequence;
  StreamSubscription<Uint8List>? _audioSubscription;
  StreamSubscription<Map<String, dynamic>>? _controlSubscription;
  StreamSubscription<DigitalPcmFrame>? _gatewaySubscription;
  Timer? _receiveQuietTimer;
  bool _isDisposed = false;
  bool _decoding = false;
  int _decodeToken = 0;
  Future<void>? _partialDecodeTask;
  Uint8List? _partialRgba;
  int _partialLinesDecoded = 0;
  ui.Image? liveImage;
  SstvMode selectedMode = SstvMode.martin1;
  Uint8List? loadedImage;
  String? loadedImageName;
  List<File> recentImages = const <File>[];
  bool active = false;
  bool loadingImage = false;
  bool sending = false;
  bool receiving = false;
  bool decoding = false;
  double progress = 0;
  String status = 'SSTV · Martin 1 · Kanal 25';
  Object? lastError;

  bool get channelReady => radio.channel == 25;

  /// Anzahl verlorener Pakete zwischen zwei Sequenznummern (16 Bit, mit
  /// Ueberlauf). -1 = doppeltes oder verspaetetes Paket.
  static int missingPackets(int previousSequence, int sequence) {
    final missing = (sequence - previousSequence - 1) & 0xffff;
    return missing >= 0x8000 ? -1 : missing;
  }

  bool get modeLocked => loadingImage || sending || receiving || decoding;

  void setActive(bool value) {
    active = value;
    if (active) audio.refreshDevices();
    if (!active) {
      _stopExternalRx();
      _externalMode = null;
      _decodeToken++;
      _receiveQuietTimer?.cancel();
      _receiveSamples.clear();
      receiving = false;
    }
    _notify();
  }

  void setMode(SstvMode mode) {
    if (modeLocked) return;
    selectedMode = mode;
    status = 'SSTV · ${mode.label}';
    _notify();
  }

  Future<void> loadImage(Future<File?> Function() imagePicker) async {
    if (loadingImage) return;
    final previousStatus = status;
    loadingImage = true;
    status = 'Bild wird geladen …';
    lastError = null;
    _notify();
    try {
      final file = await imagePicker();
      if (file == null) {
        status = previousStatus;
        return;
      }
      if (_isDisposed) return;
      final length = await file.length();
      if (length <= 0 || length > _maximumImageBytes) {
        throw FileSystemException(
          'Das Bild muss zwischen 1 Byte und 32 MB groß sein',
          file.path,
        );
      }
      final bytes = await file.readAsBytes();
      if (_isDisposed) return;
      if (bytes.isEmpty) throw const FormatException('Die Bilddatei ist leer');
      final mode = selectedMode;
      loadedImage = await SstvModem.normalizeImage(bytes, mode);
      if (_isDisposed) return;
      loadedImageName = file.uri.pathSegments.last;
      status = 'Bild geladen · $loadedImageName · auf SSTV-Größe angepasst';
    } catch (error) {
      if (!_isDisposed) {
        lastError = error;
        status = 'Bild konnte nicht geladen werden';
      }
      rethrow;
    } finally {
      loadingImage = false;
      _notify();
    }
  }

  Future<void> send() async {
    if (!active) throw StateError('SSTV-Fenster ist geschlossen');
    final image = loadedImage;
    if (image == null) throw StateError('Bitte zuerst ein Bild laden');
    if (!channelReady) throw StateError('Nur auf Kanal 25 aktiv');

    sending = true;
    progress = 0;
    status = 'Sende ${selectedMode.label} …';
    lastError = null;
    _notify();
    try {
      final stamped = await _stampCallSignAndTime(image);
      await radio.transmitDigitalAudio(
        mode: AudioPacket.sstvLinearPcmModulation,
        requiredChannel: 25,
        // Zusaetzlich auf den gewaehlten TX-Ausgang (Soundkarte)
        frames: audio.tee(
          SstvModem.encodeImage(
            stamped,
            selectedMode,
            onProgress: (value) {
              progress = value;
              _notify();
            },
          ),
        ),
      );
      await store.saveImage(stamped, sent: true);
      await refreshRecent();
      status = 'Gesendet · ${selectedMode.label} · Kanal 25';
    } finally {
      sending = false;
      _notify();
    }
  }

  /// Rufzeichen und Uhrzeit ins gesendete Bild einblenden. Klappt das nicht,
  /// wird das Bild ohne Einblendung gesendet statt die Sendung abzubrechen.
  Future<Uint8List> _stampCallSignAndTime(Uint8List image) async {
    try {
      return await SstvOverlay.stamp(
        image,
        callSign: radio.callSign,
        time: DateTime.now(),
      );
    } catch (error, stack) {
      AppLogger.error(
        'SSTV',
        'Rufzeichen/Uhrzeit konnten nicht eingeblendet werden',
        error,
        stack,
      );
      return image;
    }
  }

  Future<void> refreshRecent() async {
    final files = await store.recent();
    if (_isDisposed) return;
    recentImages = files;
    _notify();
  }

  Future<void> _loadInitialRecent() async {
    try {
      await refreshRecent();
      for (final file in recentImages) {
        if (file.path.endsWith('_rx.png')) {
          _lastReceived ??= (await file.readAsBytes(), null);
          break;
        }
      }
    } catch (error) {
      lastError = error;
      status = 'Lokale SSTV-Bilder nicht verfügbar';
      _notify();
    }
  }

  void _onAudio(Uint8List data) {
    if (!active || !channelReady || _externalActive) return;
    final packet = AudioPacket.parse(data);
    if (packet == null ||
        packet.channel != 25 ||
        !AudioPacket.isSstvModulation(packet.modulation) ||
        (packet.sender & 0x7fffffff) == radio.mqtt.senderId) {
      return;
    }
    final samples = AudioPacket.isLinearPcmModulation(packet.modulation)
        ? AudioPacket.decodeLinearPcm(packet.payload)
        : Int16List.fromList(packet.payload.map(MuLaw.decode).toList());
    if (samples == null) return;
    if (!receiving || packet.sender != _lastSender) _lastSequence = null;
    final previous = _lastSequence;
    if (previous != null) {
      final missing = missingPackets(previous, packet.seq);
      // Doppeltes oder verspaetetes Paket: die Luecke ist schon gefuellt.
      if (missing < 0) return;
      if (missing > 0 && missing <= _maximumFilledPackets) {
        _appendSamples(Int16List(missing * AppConfig.frameSamples));
      }
    }
    _lastSender = packet.sender;
    _lastSequence = packet.seq;
    _appendSamples(samples);
  }

  void _onGatewayAudio(DigitalPcmFrame frame) {
    if (!active ||
        _externalActive ||
        !channelReady ||
        !AudioPacket.isSstvModulation(frame.modulation)) {
      return;
    }
    _appendSamples(frame.samples);
  }

  void _appendSamples(Iterable<int> samples) {
    if (!receiving) {
      _partialRgba = null;
      _partialLinesDecoded = 0;
      progress = 0;
    }
    receiving = true;
    lastError = null;
    // Der Bildanfang muss am Pufferanfang bleiben: Ueberlauf wird verworfen
    // statt den Anfang abzuschneiden (das kostete bei grossen Puffern auch
    // viel Rechenzeit).
    final free = _maximumReceiveSamples - _receiveSamples.length;
    if (free > 0) {
      _receiveSamples.addAll(samples.take(free));
    }
    _receiveQuietTimer?.cancel();
    _receiveQuietTimer = Timer(
      const Duration(seconds: 2),
      () => unawaited(_finishReceive()),
    );
    _schedulePartialDecode();
    _notify();
  }

  void _schedulePartialDecode() {
    if (_isDisposed || _partialDecodeTask != null) return;
    final linesBefore = _partialLinesDecoded;
    final task = _decodeAvailableLines();
    _partialDecodeTask = task;
    unawaited(
      task.whenComplete(() {
        _partialDecodeTask = null;
        // Nur bei Fortschritt sofort weitermachen; sonst kaeme bei einer nicht
        // dekodierbaren Zeile eine Endlosschleife ohne Pause zustande. Neue
        // Samples stossen die Dekodierung ohnehin erneut an.
        if (!_isDisposed &&
            active &&
            _partialLinesDecoded > linesBefore &&
            SstvModem.completeLineCount(_receiveSamples.length, _rxMode) >
                _partialLinesDecoded) {
          _schedulePartialDecode();
        }
      }),
    );
  }

  Future<void> _decodeAvailableLines() async {
    try {
      final mode = _rxMode;
      final analog = _externalMode != null;
      final height = SstvModem.imageHeight(mode);
      _partialRgba ??= Uint8List(320 * height * 4);
      final available = SstvModem.completeLineCount(
        _receiveSamples.length,
        mode,
      );
      while (_partialLinesDecoded < available) {
        final decoded = analog
            ? SstvModem.decodeLineAnalog(
                _receiveSamples,
                mode,
                _partialLinesDecoded,
                _partialRgba!,
              )
            : SstvModem.decodeLine(
                _receiveSamples,
                mode,
                _partialLinesDecoded,
                _partialRgba!,
              );
        if (!decoded) {
          break;
        }
        _partialLinesDecoded++;
        progress = _partialLinesDecoded / height;
        final preview = await store.frameToImage(
          SstvDecodedFrame(
            width: 320,
            height: height,
            rgba: Uint8List.fromList(_partialRgba!),
            linesDecoded: _partialLinesDecoded,
          ),
        );
        if (_isDisposed) {
          preview.dispose();
          return;
        }
        final previous = liveImage;
        liveImage = preview;
        if (previous != null) {
          SchedulerBinding.instance.addPostFrameCallback((_) {
            previous.dispose();
          });
        }
        _notify();
      }
    } catch (error) {
      lastError = error;
      status = 'SSTV-Zeilenempfang fehlgeschlagen';
      _notify();
    }
  }

  void _onControl(Map<String, dynamic> message) {
    if (!active ||
        message['ch'] != 25 ||
        message['ptt'] != false ||
        message['sid'] == radio.mqtt.senderId) {
      return;
    }
    unawaited(_finishReceive());
  }

  Future<void> _finishReceive() async {
    if (_isDisposed ||
        !active ||
        _decoding ||
        _receiveSamples.length < SstvModem.sampleRate) {
      return;
    }
    _receiveQuietTimer?.cancel();
    await _partialDecodeTask;
    if (_isDisposed) return;
    _decoding = true;
    final pcm = Int16List.fromList(_receiveSamples);
    _receiveSamples.clear();
    receiving = false;
    decoding = true;
    final mode = _rxMode;
    final analog = _externalMode != null;
    _externalMode = null;
    status = 'Synchronisiere ${mode.label} …';
    _notify();
    try {
      final token = _decodeToken;
      final (resultToken, frame) = await SstvModem.decodeInIsolate(
        pcm,
        mode,
        token: token,
        analog: analog,
      );
      if (resultToken != token) return;
      if (_isDisposed || token != _decodeToken) return;
      if (frame == null) {
        status = 'Kein gültiger SSTV-Sync erkannt';
        _notify();
        return;
      }
      final saved = await store.saveFrame(frame, sent: false);
      try {
        _lastReceived = (await saved.readAsBytes(), mode);
      } catch (_) {}
      await refreshRecent();
      progress = 1;
      status = analog
          ? 'Bild empfangen · ${mode.label} · Audioeingang'
          : 'Bild empfangen · Auto-Slant korrigiert';
    } catch (error) {
      lastError = error;
      status = 'SSTV-Empfang fehlgeschlagen';
    } finally {
      decoding = false;
      _decoding = false;
      if (!_isDisposed &&
          active &&
          _receiveSamples.length >= SstvModem.sampleRate) {
        _receiveQuietTimer = Timer(
          const Duration(seconds: 2),
          () => unawaited(_finishReceive()),
        );
      }
      _notify();
    }
  }

  void _notify() {
    if (!_isDisposed) notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _decodeToken++;
    _receiveQuietTimer?.cancel();
    _audioSubscription?.cancel();
    _controlSubscription?.cancel();
    _gatewaySubscription?.cancel();
    audio.dispose();
    _repeaterTimer?.cancel();
    liveImage?.dispose();
    liveImage = null;
    super.dispose();
  }
}
