import 'dart:io';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../platform/android_fullscreen.dart';
import '../platform/app_platform.dart';
import '../platform/desktop_window.dart';
import '../models/enums.dart';
import '../services/mqtt_service.dart';
import '../services/user_map/user_map_service.dart';
import '../state/radio_controller.dart';
import 'settings_screen.dart';
import 'user_map_screen.dart';
import 'live_map_screen.dart';
import 'digital_radio_overlay.dart';
import 'station_menu.dart';
import 'theme.dart';
import 'widgets/baked_paint.dart';
import 'widgets/knob.dart';
import 'widgets/lcd_display.dart';
import 'widgets/net_switch.dart';
import 'widgets/radio_button.dart';
import '../services/packet_radio_service.dart';
import '../services/packet_telnet_service.dart';
import '../services/meshtastic/mesh_service.dart';
import '../services/sdr/sdr_service.dart';
import '../services/sstv_service.dart';
import 'meshtastic_overlay.dart';
import 'sdr_overlay.dart';

class RadioScreen extends StatefulWidget {
  const RadioScreen({super.key});

  @override
  State<RadioScreen> createState() => _RadioScreenState();
}

class _RadioScreenState extends State<RadioScreen> with WidgetsBindingObserver {
  bool _showMap = false;
  bool _showUserMap = false;
  UserMapService? _userMap;
  DigitalOverlayMode? _digitalOverlay;
  SstvService? _sstvService;
  PacketRadioService? _packetRadioService;

  /// Packet-Knoten per Telnet (bleibt verbunden, wenn das Fenster schliesst)
  PacketTelnetService? _packetTelnet;

  /// Meshtastic-Chat (Windows): eigener Dienst, unabhaengig vom Funkbetrieb
  MeshService? _meshService;
  bool _meshOpen = false;

  /// SDR-Empfang (Windows, Phase 1 nur Empfang): laeuft unabhaengig vom Fenster
  SdrService? _sdrService;
  bool _sdrOpen = false;

  /// Android: Vollbild folgt POWER (ein = Leisten ausgeblendet)
  RadioController? _fullscreenRadio;
  bool? _fullscreenOn;

  /// Android: Finger, der die PTT-Taste gerade haelt
  int? _pttPointer;

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) {
      final radio = context.read<RadioController>();
      _sstvService = SstvService(radio);
      _packetRadioService = PacketRadioService(radio);
      _packetTelnet = PacketTelnetService(defaultCallSign: () => radio.callSign)
        ..load();
      _meshService = MeshService()..load();
      _userMap = UserMapService(radio.mqtt);
      final sdr = SdrService(radio)..load();
      _sdrService = sdr;
      radio.externalCarrier = sdr.carrierOn;
      radio.externalSMeter = sdr.sMeterLevel;
    } else if (AppPlatform.android) {
      // Android: alles wie unter Windows, nur ohne SDR
      final radio = context.read<RadioController>();
      _sstvService = SstvService(radio);
      _packetRadioService = PacketRadioService(radio);
      _packetTelnet = PacketTelnetService(defaultCallSign: () => radio.callSign)
        ..load();
      _meshService = MeshService()..load();
      _userMap = UserMapService(radio.mqtt);
    }
    if (AppPlatform.android) {
      _fullscreenRadio = context.read<RadioController>()
        ..addListener(_syncFullscreen);
      WidgetsBinding.instance.addObserver(this);
      _syncFullscreen();
    }
  }

  /// Android: POWER ein = Vollbild, POWER aus = Leisten wieder sichtbar
  void _syncFullscreen({bool force = false}) {
    final radio = _fullscreenRadio;
    if (radio == null) return;
    final on = radio.power;
    if (!force && on == _fullscreenOn) return;
    _fullscreenOn = on;
    unawaited(AndroidFullscreen.apply(on));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Nach Rueckkehr (anderes Programm, Bildauswahl, Rechte-Dialog) blendet
    // Android die Leisten oft wieder ein: Vollbild erneut setzen
    if (state == AppLifecycleState.resumed) _syncFullscreen(force: true);
  }

  @override
  void dispose() {
    if (_fullscreenRadio != null) {
      _fullscreenRadio!.removeListener(_syncFullscreen);
      WidgetsBinding.instance.removeObserver(this);
    }
    _sstvService?.dispose();
    _packetRadioService?.dispose();
    _packetTelnet?.dispose();
    _meshService?.dispose();
    _userMap?.dispose();
    final sdr = _sdrService;
    if (sdr != null) {
      if (sdr.radio.externalCarrier == sdr.carrierOn) {
        sdr.radio.externalCarrier = null;
      }
      sdr.radio.externalSMeter = null;
      sdr.dispose();
    }
    super.dispose();
  }

  void _openDigital(RadioController radio, DigitalOverlayMode mode) {
    final targetChannel = mode == DigitalOverlayMode.sstv ? 25 : 24;
    if (!radio.power) radio.togglePower();
    radio.setChannel(targetChannel);
    radio.mqtt.joinChannel(targetChannel);
    _sstvService?.setActive(mode == DigitalOverlayMode.sstv);
    _packetRadioService?.setActive(mode == DigitalOverlayMode.packet);
    setState(() => _digitalOverlay = mode);
  }

  void _closeDigital() {
    _sstvService?.setActive(false);
    _packetRadioService?.setActive(false);
    setState(() => _digitalOverlay = null);
  }

  @override
  Widget build(BuildContext context) {
    final r = context.watch<RadioController>();
    final page = _page(context, r);
    return AppPlatform.android ? _androidBackHandler(page) : page;
  }

  Widget _page(BuildContext context, RadioController r) {
    if (AppPlatform.fullFeatures && _showMap) {
      return LiveMapScreen(onBack: () => setState(() => _showMap = false));
    }
    if (_userMap != null && _showUserMap) {
      return UserMapScreen(
        service: _userMap!,
        onBack: () => setState(() => _showUserMap = false),
      );
    }
    // Das Funkgeraet ist eine feste Gestaltung: Eine stark vergroesserte
    // System-Schrift (Android "Schriftgroesse") sprengt sonst Tasten und
    // Display. Der Einstellungsdialog behaelt die volle Vergroesserung.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.15,
      child: Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: Platform.isWindows || AppPlatform.android
                      ? const [CbMetal.backdropTop, CbMetal.backdropBottom]
                      : const [CbColors.bgTop, CbColors.bgBottom],
                ),
              ),
              child: SafeArea(
                child: SizedBox.expand(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      if (AppPlatform.android) {
                        return _androidPortrait(context, r, constraints);
                      }
                      final contentWidth = constraints.maxWidth;
                      if (Platform.isWindows ||
                          (contentWidth >= 800 &&
                              contentWidth > constraints.maxHeight)) {
                        return _landscape(
                          context,
                          r,
                          constraints,
                          onShowMap: () => setState(() => _showMap = true),
                        );
                      }
                      final horizontalPadding = (contentWidth * 0.018).clamp(
                        6.0,
                        18.0,
                      );
                      final knobSize =
                          ((contentWidth - horizontalPadding * 2 - 30) / 4)
                              .clamp(64.0, 110.0);
                      return FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.topCenter,
                        child: SizedBox(
                          width: contentWidth,
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              horizontalPadding,
                              8,
                              horizontalPadding,
                              8,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _header(r),
                                const SizedBox(height: 14),
                                LcdDisplay(radio: r),
                                const SizedBox(height: 14),
                                _knobs(r, knobSize),
                                const SizedBox(height: 14),
                                _keys(context, r),
                                const SizedBox(height: 12),
                                _status(r),
                                const SizedBox(height: 12),
                                _ptt(r),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            if (AppPlatform.fullFeatures &&
                _digitalOverlay != null &&
                _sstvService != null &&
                _packetRadioService != null)
              DigitalRadioOverlay(
                mode: _digitalOverlay!,
                radio: r,
                sstv: _sstvService!,
                packet: _packetRadioService!,
                telnet: _packetTelnet,
                onClose: _closeDigital,
              ),
            if (AppPlatform.fullFeatures && _meshOpen && _meshService != null)
              MeshtasticOverlay(
                service: _meshService!,
                onClose: () => setState(() => _meshOpen = false),
              ),
            if (Platform.isWindows && _sdrOpen && _sdrService != null)
              SdrOverlay(
                sdr: _sdrService!,
                radio: r,
                onClose: () => setState(() => _sdrOpen = false),
              ),
          ],
        ),
      ),
    );
  }

  // ======================================================================
  // Android: Hochformat fuer Smartphones und kompakte POC-Funkgeraete.
  // Oben Netz/Power, in der Mitte (scrollbar) Display, Regler, Tasten und
  // Status, unten immer sichtbar die PTT-Taste. Windows ist davon unberuehrt.
  // ======================================================================

  /// Zurueck-Taste: schliesst erst Karte bzw. Fenster, dann erst die App
  Widget _androidBackHandler(Widget page) {
    final open =
        _showMap || _showUserMap || _digitalOverlay != null || _meshOpen;
    return PopScope(
      canPop: !open,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_showMap) {
          setState(() => _showMap = false);
        } else if (_showUserMap) {
          setState(() => _showUserMap = false);
        } else if (_digitalOverlay != null) {
          _closeDigital();
        } else if (_meshOpen) {
          setState(() => _meshOpen = false);
        }
      },
      child: page,
    );
  }

  Widget _androidPortrait(
    BuildContext context,
    RadioController r,
    BoxConstraints c,
  ) {
    final width = math.min(c.maxWidth, 560.0);
    // Grosse Handys: etwas luftiger. Sonst (Android-7-Handys, POC) knapp,
    // damit alles ohne Schieben auf den Bildschirm passt.
    final roomy = c.maxHeight >= 700 && width >= 340;
    final outer = roomy ? 5.0 : 3.0;
    final inner = roomy ? 8.0 : 5.0;
    final gap = roomy ? 6.0 : 4.0;
    final headerH = roomy ? 50.0 : 34.0;
    final keyH = roomy ? 34.0 : 30.0;
    final keySpace = roomy ? 6.0 : 4.0;
    final keysH = 4 * keyH + 3 * keySpace;
    final netKeyH = roomy ? 34.0 : 30.0;
    final netH = netKeyH + (roomy ? 12.0 : 10.0);
    // PTT-Feld: Taste selbst nie unter 50 px; bleibt in der Mitte Luft,
    // waechst es (siehe unten)
    final pttMin = roomy ? 96.0 : 72.0;
    final pttMax = roomy ? 140.0 : 100.0;
    final statusH = roomy ? 28.0 : 24.0;
    // Rahmen des Gehaeuses (_androidBody) zaehlt mit
    const border = 1.4;
    final content = width - 2 * outer - 2 * inner - 2 * border;
    final fixedBase =
        2 * outer +
        2 * inner +
        2 * border +
        headerH +
        keysH +
        netH +
        statusH +
        5 * gap;
    // Hat die Mitte (Display, Spektrum, Stationen, Regler) mehr als ihr
    // Mindestmass, bekommt die PTT-Taste die Haelfte davon dazu
    final spare = c.maxHeight - fixedBase - pttMin;
    final pttH =
        pttMin +
        ((spare - _AndroidMiddlePlan.allMinimums(gap)) * 0.5).clamp(
          0.0,
          pttMax - pttMin,
        );
    final middle = spare - (pttH - pttMin);
    final plan = _AndroidMiddlePlan.compute(
      height: middle,
      width: content,
      gap: gap,
    );

    final keys = _androidKeys(context, r, keyH, keySpace, roomy ? 13 : 11);
    final net = SizedBox(
      height: netH,
      child: NetSwitch(
        network: r.network,
        link: r.mqtt.state,
        power: r.power,
        inline: true,
        inlineKeyHeight: netKeyH,
        onSelect: (net) => unawaited(_selectNetwork(r, net)),
      ),
    );
    final Widget body;
    if (plan != null) {
      // Alles passt: nichts muss geschoben werden
      body = Column(
        children: [
          SizedBox(height: headerH, child: _androidHeader(r, !roomy)),
          SizedBox(height: gap),
          SizedBox(
            key: const ValueKey('android-middle'),
            height: middle,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _androidLcd(r, content, plan.lcd),
                SizedBox(height: gap),
                _androidSpectrum(r, plan.spectrum, roomy),
                if (plan.stations > 0) ...[
                  SizedBox(height: gap),
                  SizedBox(height: plan.stations, child: _onlineStations(r)),
                ],
                SizedBox(height: gap),
                _androidKnobCard(r, plan.knobs),
              ],
            ),
          ),
          SizedBox(height: gap),
          keys,
          SizedBox(height: gap),
          net,
          SizedBox(height: gap),
          SizedBox(height: pttH, child: _androidPttPanel(r, !roomy)),
          SizedBox(height: gap),
          _androidStatusBar(context, r, statusH, plan.stations == 0),
        ],
      );
    } else {
      // Sehr kleines Display (POC): Mitte schiebbar, PTT bleibt fest unten
      body = Column(
        children: [
          SizedBox(height: headerH, child: _androidHeader(r, !roomy)),
          SizedBox(height: gap),
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('android-scroll'),
              child: Column(
                children: [
                  _androidLcd(r, content, content * 154 / 450),
                  SizedBox(height: gap),
                  _androidSpectrum(r, 104, false),
                  SizedBox(height: gap),
                  SizedBox(height: 64, child: _onlineStations(r)),
                  SizedBox(height: gap),
                  _androidKnobCard(r, 84),
                  SizedBox(height: gap),
                  keys,
                  SizedBox(height: gap),
                  net,
                ],
              ),
            ),
          ),
          SizedBox(height: gap),
          SizedBox(height: pttH, child: _androidPttPanel(r, !roomy)),
          SizedBox(height: gap),
          _androidStatusBar(context, r, statusH, false),
        ],
      );
    }
    return Center(
      child: SizedBox(
        key: const ValueKey('android-layout'),
        width: width,
        child: Padding(
          padding: EdgeInsets.all(outer),
          child: _androidBody(compact: !roomy, padding: inner, child: body),
        ),
      ),
    );
  }

  /// Display in der gegebenen Hoehe ueber die volle Breite: breit gezeichnet
  /// und passend verkleinert (Seitenverhaeltnis wie in der Vorlage)
  Widget _androidLcd(RadioController r, double width, double height) {
    final renderWidth = math.max(360.0, width * _lcdNaturalHeight / height);
    return SizedBox(
      width: width,
      height: height,
      child: FittedBox(
        child: SizedBox(
          width: renderWidth,
          child: LcdDisplay(radio: r, compact: true, showFlags: false),
        ),
      ),
    );
  }

  /// Hoehe des Displays (LcdDisplay compact, Android) in voller Groesse
  static const double _lcdNaturalHeight = 154;

  Widget _androidSpectrum(RadioController r, double height, bool roomy) =>
      SizedBox(
        key: const ValueKey('android-spectrum'),
        height: height,
        child: _androidCard(
          padding: roomy ? 9 : 6,
          child: _SpectrumAnalyzer(radio: r, narrow: true),
        ),
      );

  Widget _androidKnobCard(RadioController r, double height) {
    final knobSize = (height - 12 - 22).clamp(30.0, 60.0).toDouble();
    return SizedBox(
      height: height,
      child: _androidCard(
        padding: 6,
        child: Center(child: _androidKnobs(r, knobSize)),
      ),
    );
  }

  /// Metallplatte wie am PC, Innenabstand frei waehlbar
  Widget _androidCard({required double padding, required Widget child}) =>
      BakedPaint(
        painter: const MetalPanelPainter(),
        child: SizedBox.expand(
          child: Padding(padding: EdgeInsets.all(padding), child: child),
        ),
      );

  /// Statusleiste; fehlt die Stationsliste (wenig Hoehe), oeffnet ein Tipp
  /// sie als Blatt von unten
  Widget _androidStatusBar(
    BuildContext context,
    RadioController r,
    double height,
    bool opensStations,
  ) {
    final bar = SizedBox(
      key: const ValueKey('android-status'),
      height: height,
      child: _windowsStatus(r),
    );
    if (!opensStations) return bar;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _showStationsSheet(context),
      child: bar,
    );
  }

  void _showStationsSheet(BuildContext context) {
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: CbMetal.body,
        builder: (sheetContext) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: SizedBox(
              height: 260,
              child: ChangeNotifierProvider<RadioController>.value(
                value: context.read<RadioController>(),
                child: Consumer<RadioController>(
                  builder: (context, radio, _) => _onlineStations(radio),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Reglerreihe: jeder Regler verkleinert sich in seinem Viertel, falls
  /// die Beschriftung (z. B. "CLARIFIER") breiter ist als der Platz
  Widget _androidKnobs(RadioController r, double knobSize) {
    final knobs = (_knobs(r, knobSize, chromeStyle: true) as Row).children;
    return Row(
      children: [
        for (final knob in knobs)
          Expanded(
            child: FittedBox(fit: BoxFit.scaleDown, child: knob),
          ),
      ],
    );
  }

  /// Gehaeuse aus gebuerstetem Metall mit vier Schrauben (wie am PC)
  Widget _androidBody({
    required bool compact,
    required double padding,
    required Widget child,
  }) {
    Widget screw(Alignment a) => Align(
      alignment: a,
      child: Padding(
        padding: EdgeInsets.all(compact ? 3 : 5),
        child: SizedBox.square(
          dimension: compact ? 9 : 13,
          child: const CustomPaint(painter: _ScrewPainter()),
        ),
      ),
    );
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [CbMetal.bodyTop, CbMetal.body, CbMetal.bodyBottom],
        ),
        borderRadius: BorderRadius.circular(compact ? 10 : 16),
        border: Border.all(color: CbMetal.edgeLight, width: 1.4),
        boxShadow: const [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 14,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(compact ? 10 : 16),
                child: const BakedPaint(painter: BrushedMetalPainter()),
              ),
            ),
          ),
          for (final a in const [
            Alignment.topLeft,
            Alignment.topRight,
            Alignment.bottomLeft,
            Alignment.bottomRight,
          ])
            IgnorePointer(child: screw(a)),
          Padding(padding: EdgeInsets.all(padding), child: child),
        ],
      ),
    );
  }

  /// Kopfzeile: CB-FUNK, Baender, Power-Taste. Kompakt (POC): eine Zeile.
  Widget _androidHeader(RadioController r, bool compact) => compact
      ? SizedBox(
          height: 34,
          child: Row(
            children: [
              const SizedBox(width: 6),
              const Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: GlowText(
                    'CB-FUNK',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 2,
                      color: Color(0xFFE2B866),
                    ),
                    glow: Shadow(color: Color(0x80FFB84D), blurRadius: 8),
                  ),
                ),
              ),
              KeyedSubtree(
                key: const ValueKey('android-power'),
                child: FittedBox(child: _desktopPowerButton(r)),
              ),
              const SizedBox(width: 4),
            ],
          ),
        )
      : Row(
          children: [
            SizedBox(width: compact ? 6 : 10),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    GlowText(
                      'CB-FUNK',
                      style: TextStyle(
                        fontSize: compact ? 24 : 34,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 2,
                        color: const Color(0xFFE2B866),
                      ),
                      glow: const Shadow(
                        color: Color(0x80FFB84D),
                        blurRadius: 10,
                      ),
                    ),
                    Text(
                      'CB-80 · FM · AM · USB · LSB',
                      style: TextStyle(
                        fontSize: compact ? 9 : 12,
                        letterSpacing: 0.6,
                        color: CbMetal.text,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            KeyedSubtree(
              key: const ValueKey('android-power'),
              child: _desktopPowerButton(r),
            ),
            if (!compact) ...[
              const SizedBox(width: 8),
              const Text(
                'POWER',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                  color: CbMetal.text,
                ),
              ),
              const SizedBox(width: 10),
            ] else
              const SizedBox(width: 4),
          ],
        );

  Widget _androidKeys(
    BuildContext context,
    RadioController r,
    double height,
    double space,
    double fontSize,
  ) {
    Widget key(
      String id,
      String label,
      VoidCallback onTap, {
      bool active = false,
      Color? color,
    }) => RadioKey(
      key: ValueKey('android-key-$id'),
      label: label,
      onTap: onTap,
      active: active,
      textColor: color,
      height: height,
      fontSize: fontSize,
      raisedStyle: true,
    );

    Widget row(List<Widget> keys, {bool last = false}) => Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : space),
      child: Row(
        children: [
          for (var i = 0; i < keys.length; i++) ...[
            if (i > 0) SizedBox(width: space),
            Expanded(child: keys[i]),
          ],
        ],
      ),
    );

    final telnet = _packetTelnet;
    Widget packetKey() {
      Widget build({bool unread = false}) => key(
        'pkt',
        unread ? 'PKT · CH 24 ✉' : 'PKT · CH 24',
        () => _openDigital(r, DigitalOverlayMode.packet),
        active: _digitalOverlay == DigitalOverlayMode.packet,
        color: unread ? const Color(0xFFFFC666) : null,
      );
      if (telnet == null) return build();
      // Hinweis auf ungelesene private Telnet-Nachrichten (TALK)
      return ListenableBuilder(
        listenable: telnet,
        builder: (context, _) => build(unread: telnet.unreadTalk > 0),
      );
    }

    return Column(
      children: [
        row([
          key('ch-down', 'CH ▼', r.channelDown),
          key('ch-up', 'CH ▲', r.channelUp),
          key('mode', 'MODE', r.cycleModulation),
          key('scan', 'SCAN', r.toggleScan, active: r.scanning),
        ]),
        row([
          key('ch9', 'CH 9', r.channel9, color: const Color(0xFFFF6A5A)),
          key('ch19', 'CH 19', r.channel19),
          key('nb', 'NB/ANL', r.toggleNb, active: r.noiseBlanker),
          key('echo', 'ECHO', r.toggleEcho, active: r.echo),
        ]),
        row([
          key(
            'beep',
            r.beepMode == 0 ? 'BEEP' : 'BEEP ${r.beepMode}',
            r.cycleBeep,
            active: r.beep,
          ),
          key('parrot', 'PAPAGEI', r.toggleParrot, active: r.parrot),
          key('setup', 'SETUP', () => showSettings(context)),
          key('aprs', 'APRS', () => setState(() => _showMap = true)),
        ]),
        row(last: true, [
          key(
            'sstv',
            'SSTV · CH 25',
            () => _openDigital(r, DigitalOverlayMode.sstv),
            active: _digitalOverlay == DigitalOverlayMode.sstv,
          ),
          packetKey(),
          key(
            'mesh',
            'MESH',
            () => setState(() => _meshOpen = !_meshOpen),
            active: _meshOpen,
          ),
          key(
            'map-user',
            'MAP USER',
            () => setState(() => _showUserMap = true),
          ),
        ]),
      ],
    );
  }

  /// PTT-Feld: grosse rote PTT-Taste ueber die volle Breite (die
  /// Lautsprecher-/Mikrofon-Riffelung der Vorlage macht ihr Platz)
  Widget _androidPttPanel(RadioController r, bool compact) {
    return _androidCard(
      padding: compact ? 5 : 7,
      child: _androidPtt(r, compact),
    );
  }

  /// Unterzeile der PTT-Taste (wie am PC: Sperre, Digital, Gateway)
  static String _androidPttHint(RadioController r) {
    if (!r.mqtt.moderation.mayTransmit && !r.parrot) return 'GESPERRT';
    if (r.digitalTransmitActive) return 'DIGITALSENDUNG';
    if (r.transmitting) {
      return r.toggleInsteadOfHold ? 'SENDET · ANTIPPEN = AUS' : 'SENDET';
    }
    return switch (r.gatewayActivity) {
      GatewayActivity.netToRadio => 'GATEWAY: NETZ → FUNK',
      GatewayActivity.radioToNet => 'GATEWAY: FUNK → NETZ',
      GatewayActivity.idle =>
        r.gatewayEnabled
            ? 'GATEWAY AKTIV'
            : r.toggleInsteadOfHold
            ? 'ANTIPPEN ZUM SENDEN'
            : 'GEDRÜCKT HALTEN',
    };
  }

  /// Rote PTT-Taste. Senden bzw. Gateway Netz -> Funk: hell leuchtend,
  /// Gateway Funk -> Netz: bernstein (wie am PC).
  Widget _androidPtt(RadioController r, bool compact) {
    final red = _pttRed(r);
    final amber = _pttAmber(r);
    final colors = red
        ? const [Color(0xFFFF7A64), Color(0xFFE5291F), Color(0xFFA0150F)]
        : amber
        ? const [Color(0xFFF2B54A), Color(0xFFC07A18), Color(0xFF7A4A10)]
        : const [Color(0xFFD9483D), Color(0xFFB0251E), Color(0xFF741411)];
    // Rohe Fingerereignisse statt Tipp-Erkennung: Die Taste bleibt gedrueckt,
    // solange der Finger auf dem Bildschirm liegt, auch wenn er wackelt oder
    // von der Taste rutscht. Erst Anheben loest. Halten/Umschalten wie in
    // den Einstellungen (pttPress/pttRelease, wie bei Geraetetasten).
    return Listener(
      key: const ValueKey('android-ptt'),
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (_pttPointer != null) return; // zweiter Finger zaehlt nicht
        _pttPointer = e.pointer;
        r.pttPress();
      },
      onPointerUp: (e) => _pttLifted(r, e.pointer),
      onPointerCancel: (e) => _pttLifted(r, e.pointer),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 80),
        width: double.infinity,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(compact ? 18 : 40),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: colors,
          ),
          border: Border.all(color: const Color(0xFF3A0B09), width: 2),
          boxShadow: [
            const BoxShadow(
              color: Color(0xB0000000),
              offset: Offset(0, 4),
              blurRadius: 6,
            ),
            if (red || amber)
              BoxShadow(
                color: (red ? const Color(0xFFFF3B2E) : const Color(0xFFFFB13B))
                    .withValues(alpha: 0.7),
                blurRadius: 18,
                spreadRadius: 1,
              ),
          ],
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'PTT',
                  style: TextStyle(
                    fontSize: compact ? 34 : 46,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 4,
                    color: Colors.white,
                    height: 1.05,
                    shadows: const [
                      Shadow(color: Color(0x99000000), offset: Offset(0, 2)),
                    ],
                  ),
                ),
                Text(
                  _androidPttHint(r),
                  style: TextStyle(
                    fontSize: compact ? 10 : 12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.8,
                    color: const Color(0xFFFFE6E0),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _desktopPttLifted(RadioController r, int pointer) {
    if (pointer != _pttPointer) return;
    _pttPointer = null;
    r.pttUp();
  }

  void _pttLifted(RadioController r, int pointer) {
    if (pointer != _pttPointer) return;
    _pttPointer = null;
    r.pttRelease();
  }

  Widget _landscape(
    BuildContext context,
    RadioController r,
    BoxConstraints constraints, {
    required VoidCallback onShowMap,
  }) {
    return Padding(
      padding: EdgeInsets.all(Platform.isWindows ? 7 : 10),
      child: Container(
        padding: EdgeInsets.all(Platform.isWindows ? 10 : 14),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Platform.isWindows ? Alignment.topCenter : Alignment.topLeft,
            end: Platform.isWindows
                ? Alignment.bottomCenter
                : Alignment.bottomRight,
            colors: Platform.isWindows
                ? const [CbMetal.bodyTop, CbMetal.body, CbMetal.bodyBottom]
                : const [Color(0xFF545B5A), Color(0xFF343A3C)],
          ),
          borderRadius: BorderRadius.circular(Platform.isWindows ? 14 : 24),
          border: Border.all(
            color: Platform.isWindows
                ? CbMetal.edgeLight
                : const Color(0xFF171A1B),
            width: Platform.isWindows ? 1.6 : 3,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black54,
              blurRadius: Platform.isWindows ? 18 : 14,
              offset: Offset(0, 7),
            ),
          ],
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (Platform.isWindows)
              const Positioned.fill(
                child: IgnorePointer(
                  child: BakedPaint(painter: BrushedMetalPainter()),
                ),
              ),
            LayoutBuilder(
              builder: (context, panelConstraints) {
                final sideWidth = Platform.isWindows
                    ? (panelConstraints.maxWidth * 0.135).clamp(112.0, 154.0)
                    : (panelConstraints.maxWidth * 0.145).clamp(122.0, 170.0);
                final gap = Platform.isWindows ? 9.0 : 12.0;
                return Stack(
                  fit: StackFit.expand,
                  clipBehavior: Clip.none,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: sideWidth, child: _desktopLeftPanel(r)),
                        SizedBox(width: gap),
                        Expanded(
                          child: Platform.isWindows
                              ? _windowsCenterPanel(context, r, onShowMap)
                              : _desktopCenterPanel(context, r),
                        ),
                        SizedBox(width: gap),
                        SizedBox(
                          width: sideWidth,
                          child: _desktopRightPanel(r),
                        ),
                      ],
                    ),
                    if (Platform.isWindows)
                      const Positioned(
                        top: 0,
                        left: 0,
                        right: 84,
                        height: 18,
                        child: _DesktopDragRegion(),
                      ),
                    if (Platform.isWindows)
                      Positioned(
                        top: -12,
                        right: -12,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _windowButton(
                              tooltip: 'Minimieren',
                              icon: Icons.remove,
                              onPressed: () =>
                                  unawaited(DesktopWindow.minimize()),
                            ),
                            const SizedBox(width: 6),
                            _windowButton(
                              tooltip: 'Schließen',
                              icon: Icons.close,
                              onPressed: () => unawaited(_closeApp(r)),
                            ),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _windowButton({
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
  }) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    icon: Icon(icon, size: 20),
    style: IconButton.styleFrom(
      foregroundColor: CbMetal.text,
      backgroundColor: const Color(0xFF2A2D30),
      side: const BorderSide(color: CbMetal.edgeLight),
      minimumSize: const Size(28, 28),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
  );

  /// Schliesst wie Alt+F4; RadioController.didRequestAppExit sichert vorher
  /// Einstellungen und beendet eine laufende Sendung.
  Future<void> _closeApp(RadioController r) => DesktopWindow.close();

  Widget _desktopLeftPanel(RadioController r) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      GlowText(
        'CB-FUNK',
        style: TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w900,
          letterSpacing: 1.3,
          color: Platform.isWindows ? CbMetal.cream : const Color(0xFFE5E8E6),
        ),
        glow: Platform.isWindows
            ? const Shadow(color: Color(0x80FFB84D), blurRadius: 10)
            : null,
      ),
      const SizedBox(height: 3),
      Text(
        'CB-80 · FM · AM · USB · LSB',
        maxLines: 1,
        overflow: TextOverflow.clip,
        style: TextStyle(
          fontSize: 9,
          color: Platform.isWindows ? CbMetal.text : CbColors.textDim,
        ),
      ),
      const SizedBox(height: 12),
      if (Platform.isWindows) ...[
        Expanded(flex: 5, child: _onlineStations(r)),
        const SizedBox(height: 8),
        // Die Taste nimmt nur dem Ziergitter Platz weg
        Expanded(
          flex: 4,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_userMap != null) ...[
                RadioKey(
                  label: 'MAP USER',
                  onTap: () => setState(() => _showUserMap = true),
                  height: 37,
                  fontSize: 11,
                  warmStyle: false,
                  raisedStyle: true,
                ),
                const SizedBox(height: 8),
              ],
              Expanded(child: _speakerGrille()),
            ],
          ),
        ),
      ] else
        Expanded(child: _speakerGrille()),
      const SizedBox(height: 8),
      _desktopPowerButton(r),
      Center(
        child: Text(
          'POWER',
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 1,
            color: Platform.isWindows ? CbMetal.text : CbColors.textDim,
          ),
        ),
      ),
    ],
  );

  Widget _onlineStations(RadioController r) {
    final online = r.mqtt.state == LinkState.online;
    final moderation = r.mqtt.moderation;
    final stations = r.mqtt.stationEntries(r.callSign);
    return _glass(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'STATIONEN',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: online ? CbColors.online : CbColors.textDim,
                    fontSize: 9,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
              Text(
                online ? '${r.stationsOnChannel}' : '—',
                style: const TextStyle(
                  color: CbMetal.cream,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Expanded(
            child: !online || moderation.banned
                ? Center(
                    child: Text(
                      online ? 'Gesperrt' : 'Offline',
                      style: const TextStyle(
                        color: CbColors.textDim,
                        fontSize: 10,
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: EdgeInsets.zero,
                    itemCount: stations.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 4),
                    itemBuilder: (context, index) => StationTile(
                      station: stations[index],
                      moderation: moderation,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _desktopPowerButton(RadioController r) {
    final color = r.power ? CbColors.accentRed : CbColors.textDim;
    if (!Platform.isWindows && !AppPlatform.android) {
      return IconButton(
        iconSize: 42,
        onPressed: r.togglePower,
        icon: Icon(Icons.power_settings_new, color: color),
        style: IconButton.styleFrom(side: BorderSide(color: color, width: 2)),
      );
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFB4BABE), Color(0xFF3A3E41)],
        ),
        border: Border.all(color: CbMetal.edgeDark, width: 1.5),
        boxShadow: [
          const BoxShadow(
            color: Color(0xA9000000),
            offset: Offset(0, 3),
            blurRadius: 5,
          ),
          if (r.power)
            const BoxShadow(color: Color(0x40FF5040), blurRadius: 14),
        ],
      ),
      child: IconButton(
        iconSize: 34,
        onPressed: r.togglePower,
        icon: Icon(Icons.power_settings_new, color: color),
        style: IconButton.styleFrom(
          backgroundColor: r.power
              ? const Color(0xFF3A1B1B)
              : const Color(0xFF222527),
          side: BorderSide(color: color.withValues(alpha: 0.88), width: 1.5),
          shape: const CircleBorder(),
          minimumSize: const Size(46, 46),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
  }

  Widget _speakerGrille() => Platform.isWindows
      ? const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: BakedPaint(
            painter: _SpeakerPainter(),
            child: SizedBox.expand(),
          ),
        )
      : _speakerGrillePlain();

  Widget _speakerGrillePlain() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
    decoration: BoxDecoration(
      color: const Color(0xFF202426),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: Colors.black54, width: 2),
    ),
    child: Column(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: List.generate(15, (index) {
        final firstFlex = index % 3 == 0 ? 3 : 5;
        return Row(
          children: [
            Expanded(flex: firstFlex, child: _speakerSlot()),
            const SizedBox(width: 6),
            Expanded(flex: 5, child: _speakerSlot()),
          ],
        );
      }),
    ),
  );

  Widget _speakerSlot() => Container(
    height: 4,
    decoration: BoxDecoration(
      color: const Color(0xFF9AA09D),
      borderRadius: BorderRadius.circular(4),
      boxShadow: const [
        BoxShadow(color: Colors.black54, offset: Offset(0, 1), blurRadius: 1),
      ],
    ),
  );

  Widget _desktopCenterPanel(BuildContext context, RadioController r) =>
      LayoutBuilder(
        builder: (context, constraints) {
          final knobSize = ((constraints.maxWidth * 0.47 - 28) / 4).clamp(
            64.0,
            100.0,
          );
          return Column(
            children: [
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    Expanded(flex: 7, child: LcdDisplay(radio: r)),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: _desktopCard(
                        child: Center(
                          child: Knob(
                            label: 'KANAL',
                            value: (r.channel - 1) / 79,
                            onChanged: (value) =>
                                r.setChannel((value * 79).round() + 1),
                            enabled: r.power,
                            size: (constraints.maxHeight * 0.20).clamp(
                              68.0,
                              104.0,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 9),
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    Expanded(
                      flex: 11,
                      child: _desktopCard(
                        child: Center(child: _knobs(r, knobSize)),
                      ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      flex: 12,
                      child: _desktopCard(child: _desktopKeys(context, r)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 7),
              SizedBox(height: 62, child: _status(r)),
            ],
          );
        },
      );

  Widget _windowsCenterPanel(
    BuildContext context,
    RadioController r,
    VoidCallback onShowMap,
  ) => LayoutBuilder(
    builder: (context, constraints) {
      final knobSize = ((constraints.maxWidth * 0.44 - 22) / 4).clamp(
        50.0,
        86.0,
      );
      return Column(
        children: [
          Expanded(
            flex: 7,
            child: Row(
              children: [
                Expanded(
                  flex: 8,
                  child: _desktopCard(
                    metal: true,
                    child: _SpectrumAnalyzer(radio: r, sdr: _sdrService),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: _desktopCard(
                    metal: true,
                    child: Center(
                      child: Knob(
                        label: 'KANAL',
                        value: (r.channel - 1) / 79,
                        onChanged: (value) =>
                            r.setChannel((value * 79).round() + 1),
                        enabled: r.power,
                        chromeStyle: true,
                        size: (constraints.maxHeight * 0.23).clamp(80.0, 132.0),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            flex: 6,
            child: LcdDisplay(radio: r, compact: true, showFlags: false),
          ),
          const SizedBox(height: 8),
          Expanded(
            flex: 6,
            child: Row(
              children: [
                Expanded(
                  flex: 11,
                  child: _desktopCard(
                    metal: true,
                    child: Center(
                      child: _knobs(r, knobSize, chromeStyle: true),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 12,
                  child: _desktopCard(
                    metal: true,
                    child: _desktopKeys(context, r, onShowMap: onShowMap),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 7),
          SizedBox(height: 38, child: _windowsStatus(r)),
        ],
      );
    },
  );

  Widget _windowsStatus(RadioController r) {
    final online = r.mqtt.state == LinkState.online;
    return _glass(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      reflection: false,
      child: Row(
        children: [
          Icon(
            Icons.circle,
            size: 9,
            color: online ? CbColors.online : const Color(0xFF6E767B),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              online
                  ? 'Online · ${r.stationsOnChannel} Station(en) auf Kanal ${r.channel} · ${r.statusDetail}'
                  : r.statusDetail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CbMetal.text,
                fontSize: 11,
                letterSpacing: 0.2,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            r.modulation.label,
            style: const TextStyle(
              color: CbMetal.cream,
              fontWeight: FontWeight.w800,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }

  Widget _desktopRightPanel(RadioController r) => Column(
    children: [
      if (Platform.isWindows) const SizedBox(height: 24),
      SizedBox(
        height: Platform.isWindows ? 138 : 132,
        child: _desktopCard(
          metal: Platform.isWindows,
          screws: true,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Text(
                'MIC',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1,
                  color: CbColors.text,
                ),
              ),
              const SizedBox(height: 2),
              Knob(
                label: '',
                value: ((r.micSensitivity - 0.5) / 1.5).clamp(0.0, 1.0),
                onChanged: (value) => r.setMicSensitivity(0.5 + value * 1.5),
                size: 74,
                warmStyle: false,
                chromeStyle: Platform.isWindows,
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 10),
      if (Platform.isWindows) ...[
        NetSwitch(
          network: r.network,
          link: r.mqtt.state,
          power: r.power,
          onSelect: (net) => unawaited(_selectNetwork(r, net)),
        ),
        const SizedBox(height: 10),
      ],
      Expanded(child: _desktopPtt(r)),
    ],
  );

  Future<void> _selectNetwork(RadioController r, FunkNet net) async {
    final problem = await r.selectNetwork(net);
    if (problem == null || !mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(problem)));
  }

  Widget _desktopCard({
    required Widget child,
    bool metal = false,
    bool screws = false,
  }) => metal
      ? BakedPaint(
          painter: MetalPanelPainter(screws: screws),
          child: SizedBox.expand(
            child: Padding(padding: const EdgeInsets.all(11), child: child),
          ),
        )
      : Container(
          width: double.infinity,
          height: double.infinity,
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: const Color(0xFF414849),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFF252A2B), width: 2),
          ),
          child: child,
        );

  /// Eingelassenes dunkles Glasfeld (Stationsliste, Statusleiste)
  Widget _glass({
    required Widget child,
    required EdgeInsets padding,
    bool reflection = true,
  }) => BakedPaint(
    painter: GlassPainter(reflection: reflection),
    child: SizedBox(
      width: double.infinity,
      child: Padding(padding: padding, child: child),
    ),
  );

  Widget _desktopKeys(
    BuildContext context,
    RadioController r, {
    VoidCallback? onShowMap,
  }) {
    Widget key(
      String label,
      VoidCallback onTap, {
      bool active = false,
      Color? color,
    }) => RadioKey(
      label: label,
      onTap: onTap,
      active: active,
      textColor: color,
      height: 37,
      fontSize: 11,
      warmStyle: false,
      raisedStyle: Platform.isWindows,
    );

    Widget row(List<Widget> keys) => Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          for (var i = 0; i < keys.length; i++) ...[
            if (i > 0) const SizedBox(width: 6),
            Expanded(child: keys[i]),
          ],
        ],
      ),
    );

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        row([
          key('CH ▼', r.channelDown),
          key('CH ▲', r.channelUp),
          key('MODE', r.cycleModulation),
          key('SCAN', r.toggleScan, active: r.scanning),
        ]),
        row([
          key('CH 9', r.channel9, color: CbColors.accentRed),
          key('CH 19', r.channel19),
          key('NB/ANL', r.toggleNb, active: r.noiseBlanker),
          key('ECHO', r.toggleEcho, active: r.echo),
        ]),
        row([
          key('BEEP', r.cycleBeep, active: r.beep),
          key('PAPAGEI', r.toggleParrot, active: r.parrot),
          key('SETUP', () => showSettings(context)),
          if (Platform.isWindows && onShowMap != null) key('APRS', onShowMap),
        ]),
        if (Platform.isWindows)
          row([
            key(
              'SSTV · CH 25',
              () => _openDigital(r, DigitalOverlayMode.sstv),
              active: _digitalOverlay == DigitalOverlayMode.sstv,
            ),
            _packetTelnet == null
                ? key(
                    'PKT · CH 24',
                    () => _openDigital(r, DigitalOverlayMode.packet),
                    active: _digitalOverlay == DigitalOverlayMode.packet,
                  )
                // Hinweis auf ungelesene private Telnet-Nachrichten (TALK)
                : ListenableBuilder(
                    listenable: _packetTelnet!,
                    builder: (context, _) {
                      final unread = _packetTelnet!.unreadTalk > 0;
                      return key(
                        unread ? 'PKT · CH 24 ✉' : 'PKT · CH 24',
                        () => _openDigital(r, DigitalOverlayMode.packet),
                        active: _digitalOverlay == DigitalOverlayMode.packet,
                        color: unread ? const Color(0xFFFFC666) : null,
                      );
                    },
                  ),
            if (_meshService != null)
              key(
                'MESH',
                () => setState(() => _meshOpen = !_meshOpen),
                active: _meshOpen,
              ),
            if (_sdrService != null)
              key(
                'SDR',
                () => setState(() => _sdrOpen = !_sdrOpen),
                active: _sdrOpen || _sdrService!.running,
              ),
          ]),
      ],
    );
  }

  /// PTT rot: eigenes Senden oder Gateway tastet das Funkgeraet
  static bool _pttRed(RadioController r) =>
      r.transmitting || r.gatewayActivity == GatewayActivity.netToRadio;

  /// PTT bernstein: Gateway gibt Funk-Empfang ins Netz
  static bool _pttAmber(RadioController r) =>
      r.gatewayActivity == GatewayActivity.radioToNet;

  /// Maus: Klick-Erkennung bricht schon bei 1 px Bewegung ab. Deshalb rohe
  /// Zeigerereignisse: gesendet wird, solange die linke Maustaste unten ist,
  /// auch wenn die Maus wackelt oder die Taste verlaesst.
  Widget _desktopPtt(RadioController r) => Listener(
    key: const ValueKey('desktop-ptt'),
    behavior: HitTestBehavior.opaque,
    onPointerDown: (e) {
      if (_pttPointer != null) return;
      if (e.kind == PointerDeviceKind.mouse && e.buttons != kPrimaryButton) {
        return;
      }
      _pttPointer = e.pointer;
      r.pttDown();
    },
    onPointerUp: (e) => _desktopPttLifted(r, e.pointer),
    onPointerCancel: (e) => _desktopPttLifted(r, e.pointer),
    child: Platform.isWindows
        ? BakedPaint(
            bleed: 12,
            painter: _PttPainter(
              transmitting: r.transmitting,
              gateway: r.gatewayActivity,
            ),
            child: SizedBox.expand(child: _desktopPttLabel(r)),
          )
        : AnimatedContainer(
            duration: const Duration(milliseconds: 80),
            width: double.infinity,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: _pttRed(r)
                    ? const [Color(0xFF8E2A2A), Color(0xFF5A1818)]
                    : _pttAmber(r)
                    ? const [Color(0xFFB8781E), Color(0xFF7A4A10)]
                    : const [Color(0xFFB8C0BE), Color(0xFF737D7B)],
              ),
              border: Border.all(color: const Color(0xFF202526), width: 3),
            ),
            child: _desktopPttLabel(r),
          ),
  );

  Widget _desktopPttLabel(RadioController r) => Column(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      GlowText(
        'PTT',
        style: TextStyle(
          fontSize: 34,
          fontWeight: FontWeight.w900,
          letterSpacing: 3,
          color: Platform.isWindows ? CbMetal.cream : const Color(0xFFF0F2F1),
        ),
        glow: Platform.isWindows
            ? const Shadow(color: Color(0x80FFB84D), blurRadius: 12)
            : null,
      ),
      const SizedBox(height: 6),
      Text(
        !r.mqtt.moderation.mayTransmit && !r.parrot
            ? 'GESPERRT'
            : r.digitalTransmitActive
            ? 'DIGITALSENDUNG'
            : r.gatewayEnabled
            ? switch (r.gatewayActivity) {
                GatewayActivity.netToRadio => 'NETZ → FUNK',
                GatewayActivity.radioToNet => 'FUNK → NETZ',
                GatewayActivity.idle => 'GATEWAY',
              }
            : 'GEDRÜCKT HALTEN',
        style: TextStyle(
          fontSize: 9,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.7,
          color: Platform.isWindows
              ? const Color(0xFFC3C8CB)
              : const Color(0xFF353B3B),
        ),
      ),
    ],
  );

  Widget _header(RadioController r) => Row(
    children: [
      const Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'CB-FUNK',
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w800,
                letterSpacing: 2,
                color: CbColors.silverDark,
              ),
            ),
            Text(
              '80 Kanäle · FM/AM/USB/LSB',
              style: TextStyle(fontSize: 12, color: CbColors.textDim),
            ),
          ],
        ),
      ),
      Column(
        children: [
          IconButton(
            iconSize: 38,
            onPressed: r.togglePower,
            icon: Icon(
              Icons.power_settings_new,
              color: r.power ? CbColors.accentRed : CbColors.textDim,
            ),
            style: IconButton.styleFrom(
              side: BorderSide(
                color: r.power ? CbColors.accentRed : CbColors.textDim,
                width: 2,
              ),
            ),
          ),
          const Text(
            'POWER',
            style: TextStyle(fontSize: 10, color: CbColors.textDim),
          ),
        ],
      ),
    ],
  );

  Widget _knobs(
    RadioController r,
    double knobSize, {
    bool warmStyle = false,
    bool chromeStyle = false,
  }) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Knob(
        label: 'LAUTST.',
        value: r.volume,
        onChanged: r.setVolume,
        size: knobSize,
        warmStyle: warmStyle,
        chromeStyle: chromeStyle,
      ),
      Knob(
        label: 'SQUELCH',
        value: r.squelch,
        onChanged: r.setSquelch,
        size: knobSize,
        warmStyle: warmStyle,
        chromeStyle: chromeStyle,
      ),
      Knob(
        label: 'RF-GAIN',
        value: r.rfGain,
        onChanged: r.setRfGain,
        size: knobSize,
        warmStyle: warmStyle,
        chromeStyle: chromeStyle,
      ),
      Knob(
        label: 'CLARIFIER',
        value: r.clarifier,
        onChanged: r.setClarifier,
        enabled: r.clarifierActive,
        size: knobSize,
        warmStyle: warmStyle,
        chromeStyle: chromeStyle,
      ),
    ],
  );

  Widget _row(List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(width: 10),
          Expanded(child: children[i]),
        ],
      ],
    ),
  );

  Widget _keys(BuildContext context, RadioController r) => Column(
    children: [
      _row([
        RadioKey(label: 'CH ▼', onTap: r.channelDown),
        RadioKey(label: 'CH ▲', onTap: r.channelUp),
        RadioKey(label: 'MODE', onTap: r.cycleModulation),
      ]),
      _row([
        RadioKey(
          label: 'CH 9',
          onTap: r.channel9,
          textColor: CbColors.accentRed,
        ),
        RadioKey(label: 'CH 19', onTap: r.channel19),
        RadioKey(label: 'SCAN', onTap: r.toggleScan, active: r.scanning),
        RadioKey(label: 'PAPAGEI', onTap: r.toggleParrot, active: r.parrot),
      ]),
      _row([
        RadioKey(label: 'NB/ANL', onTap: r.toggleNb, active: r.noiseBlanker),
        RadioKey(label: 'ECHO', onTap: r.toggleEcho, active: r.echo),
        RadioKey(
          label: r.beepMode == 0 ? 'BEEP' : 'BEEP ${r.beepMode}',
          onTap: r.cycleBeep,
          active: r.beep,
        ),
        RadioKey(label: 'SETUP', onTap: () => showSettings(context)),
      ]),
    ],
  );

  Widget _status(RadioController r) {
    final online = r.mqtt.state == LinkState.online;
    final txt = !r.power
        ? 'Aus'
        : online
        ? (r.scanning && !r.audio.rxActive
              ? 'Suchlauf läuft …'
              : 'Online · ${r.stationsOnChannel} Station(en) auf Kanal ${r.channel}')
        : r.mqtt.state == LinkState.connecting
        ? 'Verbinde …'
        : 'Offline';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E2024),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.circle,
                size: 12,
                color: online ? CbColors.online : CbColors.textDim,
              ),
              const SizedBox(width: 8),
              Text(txt, style: const TextStyle(color: CbColors.text)),
            ],
          ),
          const SizedBox(height: 6),
          ValueListenableBuilder<double>(
            valueListenable: r.sMeterListenable,
            builder: (context, _, __) => Text(
              r.statusDetail,
              style: const TextStyle(fontSize: 12, color: CbColors.textDim),
            ),
          ),
        ],
      ),
    );
  }

  Widget _ptt(RadioController r) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTapDown: (_) => r.pttDown(),
    onTapUp: (_) => r.pttUp(),
    onTapCancel: r.pttUp,
    child: SizedBox(
      height: 164,
      width: double.infinity,
      child: Center(
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          height: 130,
          width: double.infinity,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(60),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: _pttRed(r)
                  ? const [Color(0xFF8E2A2A), Color(0xFF5A1818)]
                  : _pttAmber(r)
                  ? const [Color(0xFFB8781E), Color(0xFF7A4A10)]
                  : const [CbColors.metal, CbColors.metalDark],
            ),
            border: Border.all(color: Colors.black, width: 3),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Text(
                'PTT',
                style: TextStyle(
                  fontSize: 40,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 4,
                ),
              ),
              Text(
                r.digitalTransmitActive
                    ? 'Digitalsignal wird übertragen'
                    : r.gatewayActivity == GatewayActivity.netToRadio
                    ? 'Gateway: Netz → Funk (Funkgerät sendet)'
                    : r.gatewayActivity == GatewayActivity.radioToNet
                    ? 'Gateway: Funk → Netz (Empfang wird weitergegeben)'
                    : r.gatewayEnabled
                    ? 'Gateway aktiv – gesendet wird am Funkgerät'
                    : 'gedrückt halten zum Sprechen',
                style: const TextStyle(fontSize: 13, color: CbColors.textDim),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _SpectrumAnalyzer extends StatefulWidget {
  const _SpectrumAnalyzer({required this.radio, this.sdr, this.narrow = false});
  final RadioController radio;

  /// Android-Hochformat: Anzeigen der Kopfzeile verkleinern sich auf die
  /// Breite, Titel "SPEKTRUM"
  final bool narrow;

  /// SDR-Empfang: laeuft er, kommen seine Kanalbalken zusaetzlich ins Bild
  final SdrService? sdr;

  @override
  State<_SpectrumAnalyzer> createState() => _SpectrumAnalyzerState();
}

class _SpectrumAnalyzerState extends State<_SpectrumAnalyzer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final radio = widget.radio;
    final online = radio.mqtt.state == LinkState.online;
    final flags = <Widget>[
      _spectrumFlag('TX', radio.transmitting, const Color(0xFFFF514A)),
      ValueListenableBuilder<double>(
        valueListenable: radio.sMeterListenable,
        builder: (context, _, _) => _spectrumFlag(
          'RX',
          !radio.transmitting && radio.rxIndicator,
          const Color(0xFF55F28A),
        ),
      ),
      _spectrumFlag('SCAN', radio.scanning, const Color(0xFFFFD27F)),
      _spectrumFlag('PAP', radio.parrot, const Color(0xFFDC9BFF)),
      _spectrumFlag('NB', radio.noiseBlanker, const Color(0xFF66D8FF)),
      _spectrumFlag('ECHO', radio.echo, const Color(0xFFFFAA65)),
      _spectrumFlag('RB', radio.beep, const Color(0xFF83B8FF)),
      _spectrumFlag('EXT', radio.externalMicActive, const Color(0xFF5AE0D1)),
      _spectrumFlag('GW', radio.gatewayEnabled, const Color(0xFF8FDB72)),
    ];
    return Column(
      children: [
        SizedBox(
          height: widget.narrow ? 18 : 24,
          child: widget.narrow
              ? _narrowHeader(online, flags)
              : Row(
                  children: [
                    Icon(
                      Icons.circle,
                      size: 9,
                      color: online ? CbColors.online : const Color(0xFF6E767B),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      online ? 'ONLINE' : 'OFFLINE',
                      style: const TextStyle(
                        color: CbMetal.text,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(width: 8),
                    ...flags,
                    const Spacer(),
                    // Legende nur bei laufendem SDR (sonst alles wie bisher)
                    AnimatedBuilder(
                      animation: _pulse,
                      builder: (context, _) => widget.sdr?.spectrum == null
                          ? const SizedBox.shrink()
                          : const Padding(
                              key: Key('spectrum-sdr-legend'),
                              padding: EdgeInsets.only(right: 8),
                              child: Text(
                                '▮ SDR',
                                style: TextStyle(
                                  color: _sdrBarColor,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.6,
                                ),
                              ),
                            ),
                    ),
                    const Text(
                      'SPECTRUM · 1–80',
                      style: TextStyle(
                        color: CbMetal.cream,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                      ),
                    ),
                  ],
                ),
        ),
        const SizedBox(height: 3),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              const BakedPaint(painter: _SpectrumGridPainter()),
              RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _pulse,
                  builder: (context, _) {
                    final levels = radio.mqtt.spectrumLevels;
                    final currentIndex = radio.channel - 1;
                    if (currentIndex >= 0 && currentIndex < levels.length) {
                      final localActivity =
                          radio.transmitting || radio.audio.rxActive
                          ? radio.sMeter
                          : 0.0;
                      levels[currentIndex] = math.max(
                        levels[currentIndex],
                        localActivity,
                      );
                    }
                    final sdr = widget.sdr?.spectrum;
                    return CustomPaint(
                      painter: _SpectrumPainter(
                        levels: levels,
                        currentChannel: radio.channel,
                        phase: _pulse.value,
                        sdrBars: sdr?.bars,
                        sdrBusy: sdr?.busy,
                      ),
                      size: Size.infinite,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Android-Hochformat: Anzeigen verkleinern sich statt ueberzulaufen
  Widget _narrowHeader(bool online, List<Widget> flags) => Row(
    children: [
      Expanded(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.circle,
                size: 9,
                color: online ? CbColors.online : const Color(0xFF6E767B),
              ),
              const SizedBox(width: 6),
              Text(
                online ? 'ONLINE' : 'OFFLINE',
                style: const TextStyle(
                  color: CbMetal.text,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
              const SizedBox(width: 6),
              ...flags,
            ],
          ),
        ),
      ),
      const SizedBox(width: 6),
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          color: const Color(0xFF3FA2FF),
          borderRadius: BorderRadius.circular(1.5),
        ),
      ),
      const SizedBox(width: 5),
      const Text(
        'SPEKTRUM',
        style: TextStyle(
          color: Color(0xFF7FC8FF),
          fontSize: 10,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.8,
        ),
      ),
    ],
  );

  Widget _spectrumFlag(String label, bool active, Color color) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 2),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: active ? color.withValues(alpha: 0.20) : Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: active ? color.withValues(alpha: 0.85) : Colors.transparent,
          width: active ? 1 : 0.7,
        ),
        boxShadow: active
            ? [
                BoxShadow(
                  color: color.withValues(alpha: 0.40),
                  blurRadius: 9,
                  spreadRadius: 0.4,
                ),
              ]
            : null,
      ),
      child: GlowText(
        label,
        style: TextStyle(
          color: active ? const Color(0xFFFFFFFF) : const Color(0xFF8C9499),
          fontSize: 10,
          fontWeight: FontWeight.w900,
          letterSpacing: 0.6,
        ),
        glow: active ? Shadow(color: color, blurRadius: 7) : null,
      ),
    ),
  );
}

/// Farbe der SDR-Balken im Haupt-Spektrum
const Color _sdrBarColor = Color(0xFF5CC8FF);

/// Glas, Raster und Beschriftung des Spektrums. Getrennt von den Messwerten,
/// damit nicht alles bei jedem Bild neu gezeichnet wird.
class _SpectrumGridPainter extends CustomPainter {
  const _SpectrumGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const GlassPainter(radius: 7).paint(canvas, size);
    final plot = _spectrumPlot(size);
    final grid = Paint()
      ..color = const Color(0x40789AA3)
      ..strokeWidth = 0.7;
    // Sehr niedriges Spektrum (Android-Hochformat, POC): nur 0 und -120 dB
    // beschriften, sonst ueberlappen die Zahlen (PC: immer alle)
    final allLabels = plot.height / 4 >= 12;
    for (var row = 0; row <= 4; row++) {
      final y = plot.top + plot.height * row / 4;
      canvas.drawLine(Offset(plot.left, y), Offset(plot.right, y), grid);
      if (allLabels || row == 0 || row == 4) {
        _drawLabel(
          canvas,
          '${-row * 30} dB',
          Offset(plot.left - 5, y - 6),
          alignRight: true,
        );
      }
    }
    for (var channel = 1; channel <= 80; channel += 10) {
      final x = plot.left + (channel - 1) / 80 * plot.width;
      canvas.drawLine(Offset(x, plot.top), Offset(x, plot.bottom), grid);
      _drawLabel(canvas, '$channel', Offset(x - 4, plot.bottom + 4));
    }
    _drawLabel(canvas, '80', Offset(plot.right - 9, plot.bottom + 4));
  }

  void _drawLabel(
    Canvas canvas,
    String text,
    Offset position, {
    bool alignRight = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: const TextStyle(
          fontFamily: 'Segoe UI',
          color: Color(0xFFA9B5BA),
          fontSize: 9,
          fontWeight: FontWeight.w500,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      alignRight ? position.translate(-painter.width, 0) : position,
    );
  }

  @override
  bool shouldRepaint(_SpectrumGridPainter oldDelegate) => false;
}

Rect _spectrumPlot(Size size) {
  const left = 46.0;
  const right = 12.0;
  const top = 12.0;
  const bottom = 21.0;
  return Rect.fromLTRB(
    left,
    top,
    math.max(left + 1, size.width - right),
    math.max(top + 1, size.height - bottom),
  );
}

/// Messwerte: je Kanal eine leuchtende Spitze in Hoehe des echten Pegels
class _SpectrumPainter extends CustomPainter {
  const _SpectrumPainter({
    required this.levels,
    required this.currentChannel,
    required this.phase,
    this.sdrBars,
    this.sdrBusy,
  });

  final List<double> levels;
  final int currentChannel;
  final double phase;

  /// SDR-Bandbild (0..1 je Kanal) oder null = SDR aus
  final List<double>? sdrBars;
  final List<bool>? sdrBusy;

  /// Form einer Spitze: Abstand von der Kanalmitte (in Kanaelen) und Hoehe
  static const List<(double, double)> _shape = [
    (-1.1, 0),
    (-0.75, 0.10),
    (-0.5, 0.32),
    (-0.25, 0.76),
    (0, 1),
    (0.25, 0.76),
    (0.5, 0.32),
    (0.75, 0.10),
    (1.1, 0),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final plot = _spectrumPlot(size);
    final channelWidth = plot.width / 80;

    // SDR-Balken hinter den Spitzen
    final sdr = sdrBars;
    if (sdr != null) {
      for (var i = 0; i < 80 && i < sdr.length; i++) {
        final level = sdr[i].clamp(0.0, 1.0).toDouble();
        if (level <= 0.01) continue;
        final barHeight = plot.height * level;
        final busy = sdrBusy != null && i < sdrBusy!.length && sdrBusy![i];
        canvas.drawRect(
          Rect.fromLTWH(
            plot.left + i * channelWidth + 0.6,
            plot.bottom - barHeight,
            math.max(1.0, channelWidth - 1.2),
            barHeight,
          ),
          Paint()..color = _sdrBarColor.withValues(alpha: busy ? 0.50 : 0.26),
        );
      }
    }

    // Hoehen der Kurve: Grundlinie, darauf die Spitzen aktiver Kanaele.
    // Benachbarte Spitzen: der hoehere Wert zaehlt.
    final heights = <double, double>{0: 0, 80: 0};
    for (var i = 0; i < 80 && i < levels.length; i++) {
      var level = levels[i].clamp(0.0, 1.0).toDouble();
      if (level > 0.02) {
        level = (level * (0.94 + 0.06 * math.sin(phase * math.pi * 2 + i)))
            .clamp(0.0, 1.0)
            .toDouble();
      }
      if (level <= 0.01) continue;
      for (final (offset, height) in _shape) {
        final x = (i + 0.5 + offset).clamp(0.0, 80.0).toDouble();
        heights[x] = math.max(heights[x] ?? 0, height * level);
      }
    }
    final xs = heights.keys.toList()..sort();
    final line = Path();
    for (var i = 0; i < xs.length; i++) {
      final x = plot.left + xs[i] * channelWidth;
      final y = plot.bottom - plot.height * heights[xs[i]]!;
      i == 0 ? line.moveTo(x, y) : line.lineTo(x, y);
    }
    if (xs.length > 2) {
      final area = Path.from(line)
        ..lineTo(plot.right, plot.bottom)
        ..lineTo(plot.left, plot.bottom)
        ..close();
      canvas.drawPath(area, Paint()..shader = _levelShader(plot, 0.42, 0.10));
    }
    // Leuchten ohne Weichzeichner: breite, fast durchsichtige Linien
    for (final (width, alpha) in const [(6.0, 0.10), (3.2, 0.22), (1.4, 1.0)]) {
      canvas.drawPath(
        line,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeJoin = StrokeJoin.round
          ..shader = _levelShader(plot, alpha, alpha),
      );
    }

    // Oberkante der SDR-Balken bleibt sichtbar, auch wenn eine Spitze
    // darueber liegt
    if (sdr != null) {
      for (var i = 0; i < 80 && i < sdr.length; i++) {
        final level = sdr[i].clamp(0.0, 1.0).toDouble();
        if (level <= 0.01) continue;
        final y = plot.bottom - plot.height * level;
        final busy = sdrBusy != null && i < sdrBusy!.length && sdrBusy![i];
        canvas.drawLine(
          Offset(plot.left + i * channelWidth + 0.6, y),
          Offset(plot.left + (i + 1) * channelWidth - 0.6, y),
          Paint()
            ..color = busy ? const Color(0xFFE6F7FF) : _sdrBarColor
            ..strokeWidth = 1.6,
        );
      }
    }

    if (currentChannel >= 1 && currentChannel <= 80) {
      final x = plot.left + (currentChannel - 0.5) * channelWidth;
      canvas.drawLine(
        Offset(x, plot.top),
        Offset(x, plot.bottom),
        Paint()
          ..color = const Color(0xB3DCE8EC)
          ..strokeWidth = 1.2,
      );
    }
  }

  /// Wie bisher: gruen, ab 55 % gelb, ab 82 % rot
  Shader _levelShader(Rect plot, double topAlpha, double bottomAlpha) =>
      LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        stops: const [0, 0.50, 0.62, 0.80, 0.88],
        colors: [
          CbMetal.green.withValues(alpha: bottomAlpha),
          CbMetal.green.withValues(alpha: topAlpha),
          const Color(0xFFFFC34D).withValues(alpha: topAlpha),
          const Color(0xFFFFC34D).withValues(alpha: topAlpha),
          const Color(0xFFFF5849).withValues(alpha: topAlpha),
        ],
      ).createShader(plot);

  @override
  bool shouldRepaint(_SpectrumPainter oldDelegate) =>
      oldDelegate.currentChannel != currentChannel ||
      oldDelegate.phase != phase ||
      !listEquals(oldDelegate.levels, levels) ||
      !listEquals(oldDelegate.sdrBars, sdrBars) ||
      !listEquals(oldDelegate.sdrBusy, sdrBusy);
}

/// Metallrahmen der PTT-Taste mit Griffrillen unten
class _PttPainter extends CustomPainter {
  const _PttPainter({required this.transmitting, required this.gateway});

  final bool transmitting;

  /// Gateway-Betrieb: rot = Netz -> Funk, bernstein = Funk -> Netz
  final GatewayActivity gateway;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final outer = RRect.fromRectAndRadius(rect, const Radius.circular(16));
    canvas.drawRRect(
      outer.shift(const Offset(0, 3)),
      Paint()
        ..color = const Color(0x99000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    canvas.drawRRect(outer, Paint()..color = CbMetal.edgeDark);
    canvas.drawRRect(
      outer.deflate(1.5),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFB0B6BA), Color(0xFF5B6166), Color(0xFF8A9095)],
        ).createShader(rect),
    );
    canvas.drawRRect(outer.deflate(6), Paint()..color = CbMetal.edgeDark);
    final key = outer.deflate(8.5);
    canvas.drawRRect(
      key,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: transmitting || gateway == GatewayActivity.netToRadio
              ? const [Color(0xFF9A2E2C), Color(0xFF6A1C1C), Color(0xFF4A1313)]
              : gateway == GatewayActivity.radioToNet
              ? const [Color(0xFFB8781E), Color(0xFF8A5512), Color(0xFF5E3A0C)]
              : const [Color(0xFF4A4E52), Color(0xFF383C3F), Color(0xFF2B2E31)],
        ).createShader(rect),
    );
    canvas.drawRRect(
      key.deflate(0.6),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x80FFFFFF), Color(0x14FFFFFF)],
        ).createShader(rect),
    );
    final left = key.left + 13;
    final right = key.right - 13;
    final from = key.bottom - 18 - size.height * 0.24;
    for (var y = from; y <= key.bottom - 18; y += 10) {
      canvas.drawLine(
        Offset(left, y),
        Offset(right, y),
        Paint()
          ..color = const Color(0x8C000000)
          ..strokeWidth = 2.2
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawLine(
        Offset(left, y + 2),
        Offset(right, y + 2),
        Paint()
          ..color = const Color(0x30FFFFFF)
          ..strokeWidth = 1,
      );
    }
  }

  @override
  bool shouldRepaint(_PttPainter oldDelegate) =>
      oldDelegate.transmitting != transmitting ||
      oldDelegate.gateway != gateway;
}

/// Lautsprecherschlitze: acht Reihen, zwei Spalten, mit Lochgitter
class _SpeakerPainter extends CustomPainter {
  const _SpeakerPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const rows = 8;
    const gap = 10.0;
    final width = (size.width - gap) / 2;
    final step = size.height / rows;
    final height = math.min(13.0, step * 0.55);
    for (var row = 0; row < rows; row++) {
      for (var column = 0; column < 2; column++) {
        final slot = RRect.fromRectAndRadius(
          Rect.fromLTWH(
            column * (width + gap),
            row * step + (step - height) / 2,
            width,
            height,
          ),
          Radius.circular(height / 2),
        );
        canvas.drawRRect(
          slot.shift(const Offset(0, 1.3)),
          Paint()..color = const Color(0x59FFFFFF),
        );
        canvas.drawRRect(slot, Paint()..color = const Color(0xFF101214));
        canvas.save();
        canvas.clipRRect(slot.deflate(1.5));
        final hole = Paint()..color = const Color(0xFF33383B);
        for (var y = slot.top + 3, odd = false; y < slot.bottom; y += 3) {
          for (var x = slot.left + (odd ? 4.5 : 3); x < slot.right; x += 3) {
            canvas.drawCircle(Offset(x, y), 0.75, hole);
          }
          odd = !odd;
        }
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(_SpeakerPainter oldDelegate) => false;
}

/// Ziehleiste oben am Fenster: Windows verschiebt das Fenster selbst, genau
/// wie beim Ziehen an einer normalen Titelleiste.
class _DesktopDragRegion extends StatelessWidget {
  const _DesktopDragRegion();

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onPanStart: (_) => unawaited(DesktopWindow.startDrag()),
    child: const MouseRegion(
      cursor: SystemMouseCursors.move,
      child: SizedBox.expand(),
    ),
  );
}

/// Schlitzschraube in den Gehaeuse-Ecken (Android-Hochformat)
class _ScrewPainter extends CustomPainter {
  const _ScrewPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    canvas.drawCircle(
      c.translate(0, 0.8),
      r,
      Paint()..color = const Color(0x66000000),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFD7DCDF), Color(0xFF6A7075)],
        ).createShader(Offset.zero & size),
    );
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-0.6);
    canvas.drawLine(
      Offset(-r * 0.7, 0),
      Offset(r * 0.7, 0),
      Paint()
        ..color = const Color(0xFF2A2E31)
        ..strokeWidth = math.max(1.2, r * 0.28)
        ..strokeCap = StrokeCap.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ScrewPainter oldDelegate) => false;
}

/// Hoehen der elastischen Mitte im Android-Hochformat (Display, Spektrum,
/// Stationen, Regler). null = passt nicht, dann wird die Mitte schiebbar.
class _AndroidMiddlePlan {
  const _AndroidMiddlePlan(this.lcd, this.spectrum, this.stations, this.knobs);

  final double lcd;
  final double spectrum;

  /// 0 = Stationsliste weggelassen (per Tipp auf die Statusleiste)
  final double stations;
  final double knobs;

  static const double lcdMin = 60;
  static const double spectrumMin = 86;
  static const double stationsMin = 50;
  static const double knobsMin = 66;

  /// Hoehe, ab der alle vier Teile (mit Stationsliste) ihr Mindestmass haben
  static double allMinimums(double gap) =>
      lcdMin + spectrumMin + stationsMin + knobsMin + 3 * gap;

  static _AndroidMiddlePlan? compute({
    required double height,
    required double width,
    required double gap,
  }) {
    final core = lcdMin + spectrumMin + knobsMin + 2 * gap;
    if (height < core) return null;
    final withStations = height >= core + gap + stationsMin;
    final avail = height - (withStations ? 3 : 2) * gap;
    // Display hoechstens so hoch, dass es die volle Breite fuellt
    final lcdMax = math.max(lcdMin, width * RadioScreenLayout.lcdAspect);
    final mins = [
      lcdMin,
      spectrumMin,
      withStations ? stationsMin : 0.0,
      knobsMin,
    ];
    final maxs = [lcdMax, 160.0, withStations ? 120.0 : 0.0, 100.0];
    const weights = [3.0, 3.0, 2.0, 2.0];
    final sizes = [...mins];
    var extra = avail - sizes.reduce((a, b) => a + b);
    for (var round = 0; round < 6 && extra > 0.5; round++) {
      final open = [
        for (var i = 0; i < 4; i++)
          if (sizes[i] < maxs[i]) i,
      ];
      if (open.isEmpty) break;
      final total = open.fold<double>(0, (s, i) => s + weights[i]);
      var used = 0.0;
      for (final i in open) {
        final add = math.min(extra * weights[i] / total, maxs[i] - sizes[i]);
        sizes[i] += add;
        used += add;
      }
      extra -= used;
    }
    return _AndroidMiddlePlan(
      sizes[0].floorToDouble(),
      sizes[1].floorToDouble(),
      sizes[2].floorToDouble(),
      sizes[3].floorToDouble(),
    );
  }
}

/// Feste Werte des Android-Hochformats
class RadioScreenLayout {
  RadioScreenLayout._();

  /// Hoehe/Breite des Displays (LcdDisplay compact) bei voller Breite
  static const double lcdAspect = 154 / 360;
}
