import 'dart:async';

import 'package:flutter/material.dart';

import '../platform/win_wave_audio.dart';
import '../services/sdr/cb_rf_channels.dart';
import '../services/sdr/sdr_devices.dart';
import '../services/sdr/sdr_driver_setup.dart';
import '../services/sdr/sdr_service.dart';
import '../state/radio_controller.dart';
import 'widgets/overlay_window.dart';

const Color _panelDark = Color(0xFF100C09);
const Color _border = Color(0xFF6D482C);
const Color _text = Color(0xFFFFE1B4);
const Color _textDim = Color(0xFFBAA084);
const Color _accent = Color(0xFFFFC666);
const Color _title = Color(0xFFE9C99C);
const Color _ok = Color(0xFF7CD67C);
const Color _bad = Color(0xFFFF8C78);

/// Verstaerkungsstufen des R820T (1/10 dB), bis der Stick sie meldet
const List<int> _r820tGains = [
  0, 9, 14, 27, 37, 77, 87, 125, 144, 157, 166, 197, 207, 229, 254, //
  280, 297, 328, 338, 364, 372, 386, 402, 421, 434, 439, 445, 480, 496,
];

/// SDR-Fenster: Geraet waehlen, ein-/ausschalten, Pegel, Kalibrierung
class SdrOverlay extends StatefulWidget {
  const SdrOverlay({
    super.key,
    required this.sdr,
    required this.radio,
    required this.onClose,
  });

  final SdrService sdr;
  final RadioController radio;
  final VoidCallback onClose;

  @override
  State<SdrOverlay> createState() => _SdrOverlayState();
}

class _SdrOverlayState extends State<SdrOverlay> {
  SdrService get _sdr => widget.sdr;
  RadioController get _radio => widget.radio;
  List<WaveDevice> _outputs = const [];

  /// Anleitung "USB-Treiber einrichten" sichtbar
  bool _guideOpen = false;
  SdrUsbDevice? _guideDevice;
  ZadigLaunch? _launch;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _sdr.refresh();
    try {
      _outputs = WinWaveAudio.outputDevices();
    } catch (_) {
      _outputs = const [];
    }
    // Stick-Status von selbst neu pruefen, solange er nicht bereit ist
    // (z. B. waehrend Zadig den Treiber einrichtet)
    _poll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      final idle = _sdr.state == SdrState.off || _sdr.state == SdrState.failed;
      if (idle && (_sdr.driverMissingDevice != null || _sdr.sticks.isEmpty)) {
        _sdr.refresh();
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _openDriverSetup() {
    final device = _sdr.driverMissingDevice ?? _guideDevice;
    setState(() {
      _guideDevice = device;
      _guideOpen = true;
      _launch = null;
    });
    final result = _sdr.openDriverSetup();
    if (mounted) setState(() => _launch = result);
  }

  @override
  Widget build(BuildContext context) => OverlayWindow(
    storageKey: 'winSdr',
    initial: const Rect.fromLTWH(10, 40, 620, 560),
    icon: Icons.settings_input_antenna,
    title: const Text('SDR-EMPFANG · CB KANAL 1–80 · NUR EMPFANG'),
    closeTooltip: 'Schließen (Empfang läuft weiter)',
    onClose: widget.onClose,
    child: ListenableBuilder(
      listenable: Listenable.merge([_sdr, _radio]),
      builder: (context, _) => Stack(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: _content(),
          ),
          if (_guideOpen) Positioned.fill(child: _driverGuide()),
        ],
      ),
    ),
  );

  Widget _content() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _deviceRow(),
      const SizedBox(height: 4),
      _statusLine(),
      if (_sdr.driverMissingDevice != null && !_sdr.running) ...[
        const SizedBox(height: 6),
        _driverButton(),
      ],
      const SizedBox(height: 6),
      _hardwareList(),
      const SizedBox(height: 8),
      _receiver(),
      const SizedBox(height: 6),
      _squelchRow(),
      const SizedBox(height: 6),
      Expanded(child: _band()),
      const SizedBox(height: 8),
      _gainRow(),
      const SizedBox(height: 6),
      _calibrationRow(),
      const SizedBox(height: 6),
      _txRow(),
    ],
  );

  // ------------------------------------------------- USB-Treiber (Zadig)
  Widget _driverButton() => SizedBox(
    height: 38,
    child: ElevatedButton.icon(
      key: const ValueKey('sdr-driver-setup'),
      onPressed: _openDriverSetup,
      icon: const Icon(Icons.usb, size: 20),
      label: const Text(
        'USB-Treiber jetzt einrichten',
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor: const Color(0xFFFFB347),
        foregroundColor: const Color(0xFF21150F),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
  );

  Widget _driverGuide() {
    final device = _guideDevice;
    final missing = _sdr.driverMissingDevice != null;
    final ready = !missing && _sdr.sticks.isNotEmpty;
    final launchText = switch (_launch) {
      null =>
        'Zadig wird gestartet … (Windows fragt nach Administratorrechten '
            '– bitte mit „Ja“ bestätigen)',
      ZadigLaunch.started =>
        'Zadig ist gestartet. Falls das Fenster nicht vorne ist: in der '
            'Taskleiste auf „Zadig“ klicken.',
      ZadigLaunch.cancelled =>
        'Die Administrator-Abfrage wurde abgelehnt. Zadig braucht diese '
            'Rechte – bitte noch einmal starten und mit „Ja“ bestätigen.',
      ZadigLaunch.website =>
        'Die offizielle Zadig-Seite zadig.akeo.ie ist im Browser geöffnet: '
            'dort „Zadig 2.9“ herunterladen, starten und die '
            'Administrator-Abfrage mit „Ja“ bestätigen.',
      ZadigLaunch.failed =>
        'Zadig ließ sich nicht starten. Bitte von https://zadig.akeo.ie/ '
            'herunterladen und starten.',
    };
    const step = TextStyle(color: _text, fontSize: 12, height: 1.35);
    const bold = TextStyle(fontWeight: FontWeight.w900, color: _accent);
    Widget item(String n, InlineSpan text) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            margin: const EdgeInsets.only(right: 8, top: 1),
            decoration: const BoxDecoration(
              color: _accent,
              shape: BoxShape.circle,
            ),
            child: Text(
              n,
              style: const TextStyle(
                color: Color(0xFF21150F),
                fontSize: 12,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          Expanded(child: Text.rich(text, style: step)),
        ],
      ),
    );

    return Container(
      key: const ValueKey('sdr-driver-guide'),
      color: const Color(0xF2140E0A),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.usb, color: _accent, size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'USB-TREIBER EINRICHTEN – SCHRITT FÜR SCHRITT',
                  style: TextStyle(
                    color: _title,
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Anleitung schließen',
                onPressed: () => setState(() => _guideOpen = false),
                icon: const Icon(Icons.close, size: 18),
                color: const Color(0xFFFFD89B),
              ),
            ],
          ),
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    margin: const EdgeInsets.only(bottom: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF2A1B12),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: _border),
                    ),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: 'Erkannter Stick: '),
                          TextSpan(
                            text: device?.displayName ?? 'RTL-SDR',
                            style: bold,
                          ),
                          if (device != null && device.usbId.isNotEmpty) ...[
                            const TextSpan(
                              text: '\nIn Zadig steht bei USB ID: ',
                            ),
                            TextSpan(text: device.usbId, style: bold),
                          ],
                        ],
                      ),
                      style: step,
                    ),
                  ),
                  Text(
                    launchText,
                    style: TextStyle(
                      color:
                          _launch == ZadigLaunch.cancelled ||
                              _launch == ZadigLaunch.failed
                          ? _bad
                          : _textDim,
                      fontSize: 11,
                    ),
                  ),
                  const SizedBox(height: 10),
                  item(
                    '1',
                    const TextSpan(
                      children: [
                        TextSpan(text: 'Oben im Zadig-Fenster auf '),
                        TextSpan(text: '„Options“', style: bold),
                        TextSpan(text: ' → '),
                        TextSpan(text: '„List All Devices“', style: bold),
                        TextSpan(text: ' klicken (Haken setzen).'),
                      ],
                    ),
                  ),
                  item(
                    '2',
                    TextSpan(
                      children: [
                        const TextSpan(
                          text: 'In der Auswahlliste den RTL-SDR-Stick mit ',
                        ),
                        const TextSpan(text: '„Interface 0“', style: bold),
                        TextSpan(
                          text: device == null
                              ? ' auswählen'
                              : ' auswählen (meist „Bulk-In, Interface '
                                    '(Interface 0)“ oder „RTL2838UHIDIR“; '
                                    'darunter muss bei USB ID '
                                    '„${device.usbId.isEmpty ? '0BDA 2838 00' : device.usbId}“ stehen)',
                        ),
                        const TextSpan(text: '.\n'),
                        const TextSpan(
                          text:
                              'Interface 1 / IR und andere USB-Geräte nicht '
                              'auswählen!',
                          style: TextStyle(
                            color: _bad,
                            fontWeight: FontWeight.w900,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  item(
                    '3',
                    const TextSpan(
                      children: [
                        TextSpan(text: 'Rechts neben dem grünen Pfeil muss '),
                        TextSpan(text: '„WinUSB“', style: bold),
                        TextSpan(
                          text:
                              ' stehen (sonst mit den kleinen Pfeilen '
                              'auswählen). Dann auf ',
                        ),
                        TextSpan(text: '„Install Driver“', style: bold),
                        TextSpan(text: ' bzw. '),
                        TextSpan(text: '„Replace Driver“', style: bold),
                        TextSpan(
                          text:
                              ' klicken und warten, bis Zadig „The driver '
                              'was installed successfully“ meldet.',
                        ),
                      ],
                    ),
                  ),
                  item(
                    '4',
                    const TextSpan(
                      children: [
                        TextSpan(
                          text:
                              'Danach das Zadig-Fenster schließen und hier '
                              'im SDR-Fenster auf ',
                        ),
                        TextSpan(text: '„EIN“', style: bold),
                        TextSpan(
                          text:
                              ' klicken. Der Stick-Status wird automatisch '
                              'neu geprüft.',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            ready
                ? '✓ Treiber erkannt – Stick ist bereit. Jetzt auf „EIN“ klicken.'
                : missing
                ? 'Status: WinUSB-Treiber fehlt noch (wird alle 3 s neu geprüft)'
                : 'Status: Stick wird gesucht …',
            key: const ValueKey('sdr-driver-status'),
            style: TextStyle(
              color: ready ? _ok : _accent,
              fontSize: 12,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            children: [
              _button('ZADIG ERNEUT STARTEN', onPressed: _openDriverSetup),
              _button('STICK NEU PRÜFEN', onPressed: () => _sdr.refresh()),
              _button(
                ready ? 'EIN' : 'SCHLIESSEN',
                key: const ValueKey('sdr-driver-done'),
                active: ready,
                onPressed: () {
                  setState(() => _guideOpen = false);
                  if (ready) unawaited(_sdr.start());
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ Geraet
  Widget _deviceRow() {
    final busy = _sdr.state == SdrState.starting;
    final on = _sdr.running;
    final sticks = _sdr.sticks;
    return Row(
      children: [
        Expanded(
          child: sticks.length <= 1
              ? Text(
                  sticks.isEmpty
                      ? 'Kein RTL-SDR bereit'
                      : '${sticks.first.maker} ${sticks.first.product}'
                            '${sticks.first.serial.isEmpty ? '' : ' · SN ${sticks.first.serial}'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: _title,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                )
              : DropdownButton<int>(
                  value: _sdr.selectedStick,
                  isExpanded: true,
                  dropdownColor: const Color(0xFF2A1B12),
                  style: const TextStyle(color: _text, fontSize: 12),
                  onChanged: on || busy
                      ? null
                      : (i) => setState(() => _sdr.selectedStick = i ?? 0),
                  items: [
                    for (var i = 0; i < sticks.length; i++)
                      DropdownMenuItem(
                        value: i,
                        child: Text(
                          '${sticks[i].product} · SN ${sticks[i].serial}',
                        ),
                      ),
                  ],
                ),
        ),
        IconButton(
          tooltip: 'Geräte neu suchen',
          onPressed: on || busy ? null : _sdr.refresh,
          icon: const Icon(Icons.refresh, size: 18),
          color: const Color(0xFFFFD89B),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 30, height: 30),
        ),
        const SizedBox(width: 4),
        _button(
          on || busy ? 'AUS' : 'EIN',
          key: const ValueKey('sdr-power'),
          active: on,
          onPressed: busy
              ? null
              : on
              ? () => unawaited(_sdr.stop())
              // start() prueft den Stick neu (z. B. nach der Treiber-Einrichtung)
              : () => unawaited(_sdr.start()),
        ),
      ],
    );
  }

  Widget _statusLine() {
    final color = switch (_sdr.state) {
      SdrState.on => _ok,
      SdrState.starting => _accent,
      SdrState.failed => _bad,
      SdrState.off => const Color(0xFFE4CCAA),
    };
    return Text(
      _sdr.status,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(color: color, fontSize: 10),
    );
  }

  Widget _hardwareList() {
    final devices = _sdr.devices;
    if (devices.isEmpty) {
      return const Text(
        'Unterstützt: RTL-SDR (RX). HackRF One (RX/TX) folgt später; '
        'ADALM-Pluto erreicht 27 MHz nicht.',
        style: TextStyle(color: _textDim, fontSize: 9),
      );
    }
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [for (final d in devices) _deviceChip(d)],
    );
  }

  Widget _deviceChip(SdrUsbDevice d) {
    final hw = d.hardware;
    final String note;
    final Color color;
    if (!hw.reaches27MHz) {
      note = 'kein 27 MHz';
      color = _bad;
    } else if (!hw.supported) {
      note = 'folgt später';
      color = _textDim;
    } else if (!d.driverOk) {
      note = 'Treiber fehlt (WinUSB)';
      color = _bad;
    } else {
      note = 'Treiber OK';
      color = _ok;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFF2A1B12),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: _border),
      ),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '${hw.label} ',
              style: const TextStyle(color: _text),
            ),
            TextSpan(
              text: hw.kindLabel,
              style: TextStyle(
                color: hw.canTransmit ? _accent : const Color(0xFF8FD3FF),
                fontWeight: FontWeight.w800,
              ),
            ),
            TextSpan(
              text: ' · $note',
              style: TextStyle(color: color),
            ),
          ],
        ),
        style: const TextStyle(fontSize: 9),
      ),
    );
  }

  // ---------------------------------------------------------- Empfaenger
  Widget _receiver() {
    final ch = _radio.channel;
    final l = _sdr.levels;
    final above = l == null ? 0.0 : l.aboveFloor(ch).clamp(0.0, 60.0);
    final on = _sdr.running;
    final squelchOpen = l?.squelchOpen ?? false;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                'KANAL $ch',
                style: const TextStyle(
                  color: _accent,
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                CbRfChannels.label(ch),
                style: const TextStyle(
                  color: _text,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                _radio.modulation.name.toUpperCase(),
                style: const TextStyle(
                  color: Color(0xFF8FD3FF),
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (_radio.clarifierActive) ...[
                const SizedBox(width: 8),
                Text(
                  'CLAR ${((_radio.clarifier - 0.5) * 1200).round()} Hz',
                  style: const TextStyle(color: _textDim, fontSize: 10),
                ),
              ],
              const Spacer(),
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: on && squelchOpen ? _ok : const Color(0xFF4A3A2C),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                !on
                    ? 'SDR aus'
                    : (squelchOpen ? 'Squelch offen' : 'Squelch zu'),
                style: const TextStyle(color: _textDim, fontSize: 10),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              SizedBox(
                width: 64,
                child: Text(
                  on && l != null ? _sdr.sText : 'S –',
                  style: const TextStyle(
                    color: _text,
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: on ? above / 60 : 0,
                    minHeight: 9,
                    backgroundColor: const Color(0xFF2A1B12),
                    color: above > 30 ? _accent : _ok,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 70,
                child: Text(
                  on && l != null ? '+${above.toStringAsFixed(0)} dB' : '',
                  textAlign: TextAlign.right,
                  style: const TextStyle(color: _textDim, fontSize: 10),
                ),
              ),
            ],
          ),
          if (on && _sdr.gainNote.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                _sdr.gainNote,
                key: const Key('sdr-gain-note'),
                style: const TextStyle(color: _bad, fontSize: 10),
              ),
            )
          else if (l?.overload ?? false)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'Eingang übersteuert – Verstärkung senken',
                style: TextStyle(color: _bad, fontSize: 10),
              ),
            ),
        ],
      ),
    );
  }

  /// Bandbild: 80 Kanaele nach Frequenz (41-80 links, 1-40 rechts)
  Widget _band() {
    final l = _sdr.levels;
    final order = CbRfChannels.byFrequency;
    final current = _radio.channel;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (final ch in order)
                  Expanded(
                    child: Tooltip(
                      message: 'Kanal $ch · ${CbRfChannels.label(ch)}',
                      waitDuration: const Duration(milliseconds: 400),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _radio.setChannel(ch),
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: FractionallySizedBox(
                            heightFactor: l == null
                                ? 0.02
                                : (l.aboveFloor(ch).clamp(0.0, 50.0) /
                                          50 *
                                          0.98 +
                                      0.02),
                            child: Container(
                              margin: const EdgeInsets.symmetric(
                                horizontal: 0.5,
                              ),
                              color: ch == current
                                  ? _accent
                                  : (l != null &&
                                        l.aboveNoise(ch) >=
                                            (_sdr.squelchDb < 8
                                                ? 8
                                                : _sdr.squelchDb))
                                  ? _ok
                                  : const Color(0xFF5B4330),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 3),
          const Row(
            children: [
              Text(
                '41 · 26,565',
                style: TextStyle(color: _textDim, fontSize: 8),
              ),
              Spacer(),
              Text('80 | 1', style: TextStyle(color: _textDim, fontSize: 8)),
              Spacer(),
              Text(
                '27,405 · 40',
                style: TextStyle(color: _textDim, fontSize: 8),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------- Einstellungen
  Widget _gainRow() {
    final s = _sdr.settings;
    final gains = _sdr.gains.isNotEmpty ? _sdr.gains : _r820tGains;
    var index = 0;
    for (var i = 0; i < gains.length; i++) {
      if ((gains[i] - s.gainTenthDb).abs() <
          (gains[index] - s.gainTenthDb).abs()) {
        index = i;
      }
    }
    return Row(
      children: [
        _label('VERSTÄRKUNG'),
        SizedBox(
          width: 22,
          child: Checkbox(
            value: s.gainAuto,
            visualDensity: VisualDensity.compact,
            activeColor: _accent,
            checkColor: const Color(0xFF21150F),
            side: const BorderSide(color: Color(0xFF9B7048)),
            onChanged: (v) =>
                _sdr.setSettings(s.copyWith(gainAuto: v ?? false), user: true),
          ),
        ),
        const Text('Auto', style: TextStyle(color: _textDim, fontSize: 10)),
        Expanded(
          child: Slider(
            value: index.toDouble(),
            max: (gains.length - 1).toDouble(),
            divisions: gains.length - 1,
            activeColor: _accent,
            inactiveColor: const Color(0xFF4A3A2C),
            onChanged: s.gainAuto
                ? null
                : (v) => _sdr.setSettings(
                    s.copyWith(gainTenthDb: gains[v.round()]),
                    user: true,
                  ),
          ),
        ),
        SizedBox(
          width: 74,
          child: Tooltip(
            message:
                'Grundverstärkung im SDR-Fenster; der RF-GAIN-Regler am '
                'Funkgerät senkt sie um bis zu '
                '${SdrService.rfGainRangeDb.round()} dB',
            child: Text(
              s.gainAuto
                  ? 'auto'
                  : '${(gains[index] / 10).toStringAsFixed(1)} dB'
                        '${_stickGainText()}',
              key: const ValueKey('sdr-gain-value'),
              style: const TextStyle(color: _text, fontSize: 10),
            ),
          ),
        ),
        _label('LAUTST.'),
        SizedBox(
          width: 90,
          child: Slider(
            value: s.volume,
            activeColor: _accent,
            inactiveColor: const Color(0xFF4A3A2C),
            onChanged: (v) => _sdr.setSettings(s.copyWith(volume: v)),
          ),
        ),
        _outputMenu(),
      ],
    );
  }

  /// "→ 21,7 dB am Stick", wenn RF-GAIN die Verstaerkung senkt
  String _stickGainText() {
    final stick = _sdr.stickGainTenthDb;
    if (stick == null || _sdr.rfAttenuationDb < 0.5) return '';
    return '\n→ ${(stick / 10).toStringAsFixed(1)} am Stick';
  }

  Widget _outputMenu() => PopupMenuButton<String>(
    tooltip:
        'Ausgabegerät: '
        '${_sdr.settings.outputDevice.isEmpty ? 'Windows-Standard' : _sdr.settings.outputDevice}',
    icon: const Icon(
      Icons.speaker_outlined,
      size: 18,
      color: Color(0xFFFFD89B),
    ),
    padding: EdgeInsets.zero,
    onSelected: _sdr.setOutputDevice,
    itemBuilder: (_) => [
      CheckedPopupMenuItem(
        value: '',
        checked: _sdr.settings.outputDevice.isEmpty,
        child: const Text('Windows-Standard'),
      ),
      for (final d in _outputs)
        CheckedPopupMenuItem(
          value: d.name,
          checked: _sdr.settings.outputDevice == d.name,
          child: Text(d.name),
        ),
    ],
  );

  /// Feinjustierung der Squelch-Schwelle (zusaetzlich zum SQUELCH-Regler)
  Widget _squelchRow() {
    final s = _sdr.settings;
    final trim = s.squelchTrimDb.round();
    final knobOpen = SdrService.squelchDbFor(_radio.squelch) == 0;
    final threshold = _sdr.squelchDb;
    void set(double v) =>
        _sdr.setSettings(s.copyWith(squelchTrimDb: v.roundToDouble()));
    return Row(
      key: const ValueKey('sdr-squelch-trim'),
      children: [
        _label('SQUELCH-FEIN'),
        _stepper(
          'dB',
          trim > 0 ? '+$trim' : '$trim',
          onMinus: () => set(s.squelchTrimDb - 1),
          onPlus: () => set(s.squelchTrimDb + 1),
        ),
        if (trim != 0)
          IconButton(
            tooltip: 'Feinjustierung zurücksetzen',
            onPressed: () => set(0),
            icon: const Icon(Icons.restart_alt, size: 17),
            color: const Color(0xFFFFD89B),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
          ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            knobOpen
                ? 'SQUELCH-Regler ganz auf: immer offen'
                : 'Schwelle ${threshold.round()} dB über dem Rauschen '
                      '(− = früher öffnen, + = nur stärkere Signale)',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: _textDim, fontSize: 9),
          ),
        ),
      ],
    );
  }

  Widget _calibrationRow() {
    final s = _sdr.settings;
    final peak = _sdr.levels?.peakOffsetHz;
    return Row(
      children: [
        _label('KALIBRIERUNG'),
        _stepper(
          'PPM',
          '${s.ppm}',
          onMinus: () => _sdr.setSettings(s.copyWith(ppm: s.ppm - 1)),
          onPlus: () => _sdr.setSettings(s.copyWith(ppm: s.ppm + 1)),
        ),
        const SizedBox(width: 8),
        _stepper(
          'Hz',
          s.correctionHz.round().toString(),
          onMinus: () =>
              _sdr.setSettings(s.copyWith(correctionHz: s.correctionHz - 10)),
          onPlus: () =>
              _sdr.setSettings(s.copyWith(correctionHz: s.correctionHz + 10)),
        ),
        const SizedBox(width: 6),
        IconButton(
          tooltip: 'Kalibrierung zurücksetzen',
          onPressed: () =>
              _sdr.setSettings(s.copyWith(ppm: 0, correctionHz: 0)),
          icon: const Icon(Icons.restart_alt, size: 17),
          color: const Color(0xFFFFD89B),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 26, height: 26),
        ),
        const Spacer(),
        Tooltip(
          message: peak == null
              ? 'Braucht ein deutliches Signal (Träger) auf dem eingestellten Kanal'
              : 'Träger liegt ${peak.round()} Hz neben der Kanalmitte',
          child: _button(
            peak == null
                ? 'AM TRÄGER ABGLEICHEN'
                : 'ABGLEICHEN (${peak.round() >= 0 ? '+' : ''}${peak.round()} Hz)',
            onPressed: _sdr.running && peak != null
                ? _sdr.calibrateOnCarrier
                : null,
          ),
        ),
      ],
    );
  }

  Widget _txRow() {
    final txHardware = _sdr.devices.any(
      (d) => d.hardware.canTransmit && d.hardware.reaches27MHz,
    );
    return Row(
      children: [
        const Icon(Icons.lock_outline, size: 14, color: _textDim),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            txHardware
                ? 'SENDEN gesperrt – in Phase 1 nur Empfang (HackRF folgt später).'
                : 'SENDEN gesperrt – RTL-SDR ist ein reiner Empfänger.',
            style: const TextStyle(color: _textDim, fontSize: 9),
          ),
        ),
        const Text(
          'rtlsdr.dll · GPL-2.0',
          style: TextStyle(color: Color(0xFF7D6650), fontSize: 8),
        ),
      ],
    );
  }

  // --------------------------------------------------------- Bausteine
  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(right: 6),
    child: Text(
      text,
      style: const TextStyle(
        color: _title,
        fontSize: 9,
        fontWeight: FontWeight.w800,
      ),
    ),
  );

  Widget _stepper(
    String unit,
    String value, {
    required VoidCallback onMinus,
    required VoidCallback onPlus,
  }) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _miniButton(Icons.remove, onMinus, '$unit −'),
      SizedBox(
        width: 54,
        child: Text(
          '$value $unit',
          textAlign: TextAlign.center,
          style: const TextStyle(color: _text, fontSize: 11),
        ),
      ),
      _miniButton(Icons.add, onPlus, '$unit +'),
    ],
  );

  Widget _miniButton(IconData icon, VoidCallback onTap, String tooltip) =>
      IconButton(
        tooltip: tooltip,
        onPressed: onTap,
        icon: Icon(icon, size: 15),
        color: const Color(0xFFFFD89B),
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 24, height: 24),
      );

  Widget _button(
    String label, {
    Key? key,
    required VoidCallback? onPressed,
    bool active = false,
  }) => OutlinedButton(
    key: key,
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      foregroundColor: _text,
      backgroundColor: active
          ? const Color(0xFF6A321E)
          : const Color(0xFF3B2618),
      side: BorderSide(color: active ? _accent : const Color(0xFF9B7048)),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      minimumSize: const Size(0, 30),
      textStyle: const TextStyle(fontSize: 9, fontWeight: FontWeight.w800),
    ),
    child: Text(label),
  );
}
