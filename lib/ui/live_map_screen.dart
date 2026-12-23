import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:provider/provider.dart';

import '../platform/app_platform.dart';
import '../services/aprs/aprs_codec.dart';
import '../services/aprs/aprs_service.dart';
import '../services/map_station_registry.dart';
import '../services/mqtt_service.dart';
import '../state/radio_controller.dart';
import 'settings_screen.dart';
import 'theme.dart';

class LiveMapScreen extends StatefulWidget {
  const LiveMapScreen({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  State<LiveMapScreen> createState() => _LiveMapScreenState();
}

class _LiveMapScreenState extends State<LiveMapScreen>
    with TickerProviderStateMixin {
  final MapController _mapController = MapController();
  bool _mapReady = false;
  String? _selectedStation;
  String? _hoveredStation;

  /// APRS-Hover getrennt vom Kartenzustand: nur Icon und Infobox bauen sich
  /// neu auf, nicht die ganze Karte. Kurze Verzoegerungen verhindern
  /// Aufblitzen beim schnellen Ueberfahren.
  final ValueNotifier<String?> _aprsHover = ValueNotifier<String?>(null);
  Timer? _aprsHoverTimer;

  void _aprsHoverEnter(String key) {
    _aprsHoverTimer?.cancel();
    if (_aprsHover.value != null) {
      _aprsHover.value = key;
    } else {
      _aprsHoverTimer = Timer(
        const Duration(milliseconds: 120),
        () => _aprsHover.value = key,
      );
    }
  }

  void _aprsHoverExit(String key) {
    _aprsHoverTimer?.cancel();
    _aprsHoverTimer = Timer(const Duration(milliseconds: 220), () {
      if (_aprsHover.value == key) _aprsHover.value = null;
    });
  }

  @override
  void dispose() {
    _aprsHoverTimer?.cancel();
    _aprsHover.dispose();
    super.dispose();
  }

  String _stationKey(MapStation station) =>
      '${station.callSign}:${station.senderId}';

  void _zoomBy(double amount) {
    if (!_mapReady) return;
    final camera = _mapController.camera;
    final zoom = (camera.zoom + amount).clamp(3.0, 18.0).toDouble();
    _mapController.move(camera.center, zoom);
  }

  @override
  Widget build(BuildContext context) {
    final radio = context.watch<RadioController>();
    // APRS-Stationen aktualisieren sich gebuendelt ueber den APRS-Dienst
    return ListenableBuilder(
      listenable: radio.aprs,
      builder: (context, _) => _buildMap(context, radio),
    );
  }

  /// APRS-Stationen (nur bei Opt-in), ohne Doppel zu Programm-Stationen.
  List<AprsStation> _aprsStations(
    RadioController radio,
    List<MapStation> stations,
  ) {
    if (!radio.aprsEnabled) return const <AprsStation>[];
    final own = <String>{
      for (final station in stations) ...[
        station.callSign.toUpperCase(),
        ?AprsCodec.callSign(station.callSign),
      ],
      ?radio.aprs.aprsCallSign,
    };
    return radio.aprs.stations
        .where((station) => !own.contains(station.name))
        .toList();
  }

  Widget _buildMap(BuildContext context, RadioController radio) {
    final stations = radio.mqtt.mapStations;
    final aprsStations = _aprsStations(radio, stations);
    final center = stations.isEmpty
        ? const LatLng(51.1657, 10.4515)
        : LatLng(stations.first.latitude, stations.first.longitude);

    // Android-Hochformat: Kopfzeile schmal, Zaehler unter dem Titel
    final narrow =
        AppPlatform.android && MediaQuery.sizeOf(context).width < 600;
    final count =
        '${stations.length} Station${stations.length == 1 ? '' : 'en'}'
        '${radio.aprsEnabled ? ' · ${aprsStations.length} APRS' : ''}';
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(narrow ? 8 : 14),
          child: Column(
            children: [
              if (narrow)
                Row(
                  children: [
                    IconButton.filledTonal(
                      onPressed: widget.onBack,
                      tooltip: 'Zum Funkgerät',
                      icon: const Icon(Icons.radio),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              'LIVE-KARTE',
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.5,
                              ),
                            ),
                          ),
                          Text(
                            count,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CbColors.displayBlue,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => showSettings(context),
                      tooltip: 'Standort-Einstellungen',
                      icon: const Icon(Icons.settings),
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    IconButton.filledTonal(
                      onPressed: widget.onBack,
                      tooltip: 'Zum Funkgerät',
                      icon: const Icon(Icons.radio),
                    ),
                    const SizedBox(width: 14),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'LIVE-KARTE',
                            style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.5,
                            ),
                          ),
                          Text(
                            'Aktive Stationen · CB-Kanäle 1–80',
                            style: TextStyle(color: CbColors.textDim),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      '${stations.length} Station${stations.length == 1 ? '' : 'en'}'
                      '${radio.aprsEnabled ? ' · ${aprsStations.length} APRS' : ''}',
                      style: const TextStyle(
                        color: CbColors.displayBlue,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: () => showSettings(context),
                      tooltip: 'Standort-Einstellungen',
                      icon: const Icon(Icons.settings),
                    ),
                  ],
                ),
              SizedBox(height: narrow ? 8 : 12),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      FlutterMap(
                        mapController: _mapController,
                        options: MapOptions(
                          initialCenter: center,
                          initialZoom: 6,
                          minZoom: 3,
                          maxZoom: 18,
                          onMapReady: () => setState(() => _mapReady = true),
                          onTap: (_, __) {
                            if (_selectedStation != null) {
                              setState(() => _selectedStation = null);
                            }
                          },
                        ),
                        children: [
                          TileLayer(
                            urlTemplate:
                                'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                            userAgentPackageName: 'de.cbfunk.cb_funk',
                          ),
                          // APRS unter den eigenen Programm-Stationen
                          if (aprsStations.isNotEmpty)
                            MarkerLayer(
                              markers: [
                                for (final station in aprsStations)
                                  _aprsMarker(station),
                              ],
                            ),
                          MarkerLayer(
                            markers: [
                              for (final station in stations)
                                _stationMarker(station),
                            ],
                          ),
                          if (aprsStations.isNotEmpty)
                            _aprsInfoLayer(aprsStations),
                          const RichAttributionWidget(
                            attributions: [
                              TextSourceAttribution(
                                '© OpenStreetMap contributors',
                              ),
                            ],
                          ),
                        ],
                      ),
                      if (stations.isEmpty && aprsStations.isEmpty)
                        Align(
                          alignment: Alignment.topCenter,
                          child: Container(
                            // Android schmal: nicht unter die Zoom-Tasten
                            margin: EdgeInsets.fromLTRB(
                              16,
                              16,
                              narrow ? 76 : 16,
                              16,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 18,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: CbColors.bgBottom.withValues(alpha: 0.9),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              radio.mqtt.state == LinkState.online
                                  ? 'Noch keine Station mit freigegebenem Standort'
                                  : 'Warte auf MQTT-Verbindung …',
                              style: const TextStyle(color: CbColors.text),
                            ),
                          ),
                        ),
                      Positioned(
                        top: 16,
                        right: 16,
                        child: Material(
                          color: CbColors.bgBottom.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(12),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                onPressed: _mapReady ? () => _zoomBy(1) : null,
                                tooltip: 'Vergrößern',
                                icon: const Icon(Icons.add),
                              ),
                              const Divider(height: 1),
                              IconButton(
                                onPressed: _mapReady ? () => _zoomBy(-1) : null,
                                tooltip: 'Verkleinern',
                                icon: const Icon(Icons.remove),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Marker _stationMarker(MapStation station) {
    final key = _stationKey(station);
    final showInfo = _selectedStation == key || _hoveredStation == key;
    return Marker(
      key: ValueKey(key),
      point: LatLng(station.latitude, station.longitude),
      width: 164,
      height: 94,
      alignment: Alignment.bottomCenter,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hoveredStation = key),
          onExit: (_) {
            if (_hoveredStation == key) {
              setState(() => _hoveredStation = null);
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(
              () => _selectedStation = _selectedStation == key ? null : key,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showInfo) _stationInfo(station),
                if (showInfo) const SizedBox(height: 4),
                _AntennaMarker(transmitting: station.transmitting),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// APRS-Marker: feste Groesse, nur das Icon reagiert auf die Maus.
  Marker _aprsMarker(AprsStation station) {
    final key = 'aprs:${station.name}';
    return Marker(
      key: ValueKey(key),
      point: LatLng(station.latitude, station.longitude),
      width: _AprsIcon.size + 6,
      height: _AprsIcon.size + 6,
      child: Center(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => _aprsHoverEnter(key),
          onExit: (_) => _aprsHoverExit(key),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(
              () => _selectedStation = _selectedStation == key ? null : key,
            ),
            child: ValueListenableBuilder<String?>(
              valueListenable: _aprsHover,
              builder: (context, hovered, child) => AnimatedScale(
                scale: hovered == key || _selectedStation == key ? 1.18 : 1,
                duration: const Duration(milliseconds: 120),
                child: child,
              ),
              child: _AprsIcon(symbolCode: station.symbolCode),
            ),
          ),
        ),
      ),
    );
  }

  /// Infobox der APRS-Station unter der Maus bzw. der angeklickten Station.
  /// Eigene oberste Ebene, fuer die Maus durchlaessig: Sie verdeckt keine
  /// anderen Marker und loest selbst kein Ein-/Austreten aus.
  Widget _aprsInfoLayer(List<AprsStation> aprsStations) =>
      ValueListenableBuilder<String?>(
        valueListenable: _aprsHover,
        builder: (context, hovered, _) {
          final selected = _selectedStation?.startsWith('aprs:') == true
              ? _selectedStation
              : null;
          final key = hovered ?? selected;
          AprsStation? station;
          if (key != null) {
            for (final candidate in aprsStations) {
              if ('aprs:${candidate.name}' == key) {
                station = candidate;
                break;
              }
            }
          }
          return IgnorePointer(
            child: MarkerLayer(
              markers: [
                if (station != null)
                  Marker(
                    point: LatLng(station.latitude, station.longitude),
                    width: 210,
                    height: 120,
                    alignment: Alignment.bottomCenter,
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: Padding(
                        padding: const EdgeInsets.only(
                          bottom: _AprsIcon.size / 2 + 6,
                        ),
                        child: _aprsInfo(station),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );

  Widget _aprsInfo(AprsStation station) {
    final minutes = DateTime.now().difference(station.lastHeard).inMinutes;
    final age = minutes < 1 ? 'gerade eben' : 'vor $minutes min';
    final comment = station.comment.length > 60
        ? '${station.comment.substring(0, 60)}…'
        : station.comment;
    return Container(
      constraints: const BoxConstraints(maxWidth: 196),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xE8172028),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: _AprsIcon.yellow, width: 1.2),
        boxShadow: const [
          BoxShadow(color: Colors.black45, blurRadius: 5, offset: Offset(0, 2)),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${station.name} · APRS · $age',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (comment.isNotEmpty)
            Text(
              comment,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: CbColors.textDim, fontSize: 10.5),
            ),
        ],
      ),
    );
  }

  Widget _stationInfo(MapStation station) => Container(
    constraints: const BoxConstraints(maxWidth: 154),
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
    decoration: BoxDecoration(
      color: const Color(0xE8172028),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: CbColors.displayBlue, width: 1.2),
      boxShadow: const [
        BoxShadow(color: Colors.black45, blurRadius: 5, offset: Offset(0, 2)),
      ],
    ),
    child: Text(
      '${station.callSign} / Kanal ${station.channel}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w800,
      ),
    ),
  );
}

class _AntennaMarker extends StatefulWidget {
  const _AntennaMarker({required this.transmitting});

  final bool transmitting;

  @override
  State<_AntennaMarker> createState() => _AntennaMarkerState();
}

class _AntennaMarkerState extends State<_AntennaMarker>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    if (widget.transmitting) _pulse.repeat();
  }

  @override
  void didUpdateWidget(covariant _AntennaMarker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.transmitting == oldWidget.transmitting) return;
    if (widget.transmitting) {
      _pulse.repeat();
    } else {
      _pulse
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 42,
    height: 42,
    child: AnimatedBuilder(
      animation: _pulse,
      builder: (context, _) {
        final txColor = widget.transmitting
            ? const Color(0xFFFF725E)
            : CbColors.displayBlue;
        return Stack(
          alignment: Alignment.center,
          children: [
            if (widget.transmitting)
              Opacity(
                opacity: 1 - _pulse.value,
                child: Transform.scale(
                  scale: 0.65 + _pulse.value * 0.9,
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: txColor, width: 2),
                    ),
                  ),
                ),
              ),
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: const Color(0xE8172028),
                shape: BoxShape.circle,
                border: Border.all(color: txColor, width: 1.5),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black45,
                    blurRadius: 5,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: Icon(Icons.cell_tower, color: txColor, size: 22),
            ),
          ],
        );
      },
    ),
  );
}

/// Art einer APRS-Station fuer das Kartensymbol (grob nach APRS-Symbolcode).
enum AprsIconKind {
  house,
  vehicle,
  digipeater,
  airplane,
  helicopter,
  weather,
  other,
}

/// APRS-Kartensymbol: schwarzes Motiv auf gelber Plakette mit schwarzem Rand.
class _AprsIcon extends StatelessWidget {
  const _AprsIcon({required this.symbolCode});

  static const double size = 28;
  static const Color yellow = Color(0xFFFFD21F);

  final String symbolCode;

  static AprsIconKind kindFor(String symbolCode) => aprsIconKindFor(symbolCode);

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      size: const Size.square(size),
      painter: _AprsIconPainter(kindFor(symbolCode)),
    ),
  );
}

/// Symbolart zum APRS-Symbolcode (oeffentlich fuer Tests).
AprsIconKind aprsIconKindFor(String symbolCode) => switch (symbolCode) {
  '-' || 'y' => AprsIconKind.house,
  '>' ||
  'k' ||
  'u' ||
  'v' ||
  'j' ||
  'U' ||
  'R' ||
  '<' ||
  'b' ||
  'a' ||
  'f' ||
  '[' => AprsIconKind.vehicle,
  '#' || '&' || 'n' || 'r' || 'I' || 'i' => AprsIconKind.digipeater,
  '^' || "'" || 'g' => AprsIconKind.airplane,
  'X' => AprsIconKind.helicopter,
  '_' || 'W' => AprsIconKind.weather,
  _ => AprsIconKind.other,
};

class _AprsIconPainter extends CustomPainter {
  const _AprsIconPainter(this.kind);

  final AprsIconKind kind;

  static final Paint _black = Paint()..color = const Color(0xFF111111);
  static final Paint _yellow = Paint()..color = _AprsIcon.yellow;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 1;
    // Plakette: Schatten, schwarzer Rand, gelbe Flaeche
    canvas.drawCircle(
      center.translate(0, 1.2),
      radius,
      Paint()
        ..color = const Color(0x66000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.6),
    );
    canvas.drawCircle(center, radius, _black);
    canvas.drawCircle(center, radius - 1.8, _yellow);

    // Motiv in einem 24er-Raster, mittig auf ca. 70 % der Plakette
    final glyph = (radius - 1.8) * 2 * 0.72;
    canvas.save();
    canvas.translate(center.dx - glyph / 2, center.dy - glyph / 2);
    canvas.scale(glyph / 24);
    switch (kind) {
      case AprsIconKind.house:
        _house(canvas);
      case AprsIconKind.vehicle:
        _vehicle(canvas);
      case AprsIconKind.digipeater:
        _digipeater(canvas);
      case AprsIconKind.airplane:
        _airplane(canvas);
      case AprsIconKind.helicopter:
        _helicopter(canvas);
      case AprsIconKind.weather:
        _weather(canvas);
      case AprsIconKind.other:
        _other(canvas);
    }
    canvas.restore();
  }

  void _house(Canvas canvas) {
    final house = Path()
      ..fillType = PathFillType.evenOdd
      ..moveTo(12, 2)
      ..lineTo(23, 11.5)
      ..lineTo(20, 11.5)
      ..lineTo(20, 22)
      ..lineTo(4, 22)
      ..lineTo(4, 11.5)
      ..lineTo(1, 11.5)
      ..close()
      // Tuer
      ..addRect(const Rect.fromLTRB(10, 14.5, 14, 22));
    canvas.drawPath(house, _black);
  }

  void _vehicle(Canvas canvas) {
    final body = Path()
      ..moveTo(1.5, 17)
      ..lineTo(1.5, 12.5)
      ..lineTo(5.5, 11.5)
      ..lineTo(8.5, 6.5)
      ..lineTo(16, 6.5)
      ..lineTo(19.5, 11.5)
      ..lineTo(22.5, 12.5)
      ..lineTo(22.5, 17)
      ..close();
    canvas.drawPath(body, _black);
    // Fenster
    canvas.drawPath(
      Path()
        ..moveTo(7.6, 11.2)
        ..lineTo(9.6, 8.2)
        ..lineTo(15, 8.2)
        ..lineTo(17.2, 11.2)
        ..close(),
      _yellow,
    );
    // Raeder mit gelbem Abstand zur Karosserie
    for (final x in const [6.5, 17.5]) {
      canvas.drawCircle(Offset(x, 17.5), 3.6, _yellow);
      canvas.drawCircle(Offset(x, 17.5), 2.8, _black);
      canvas.drawCircle(Offset(x, 17.5), 1, _yellow);
    }
  }

  void _digipeater(Canvas canvas) {
    final stroke = Paint()
      ..color = _black.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    const center = Offset(12, 9.5);
    // Mast mit Fuss
    canvas.drawLine(center, const Offset(12, 22), stroke);
    canvas.drawLine(const Offset(8, 22), const Offset(16, 22), stroke);
    canvas.drawCircle(center, 2.6, _black);
    // Funkringe links und rechts
    for (final r in const [5.6, 9.6]) {
      final rect = Rect.fromCircle(center: center, radius: r);
      canvas.drawArc(rect, -0.75, 1.5, false, stroke);
      canvas.drawArc(rect, 3.1416 - 0.75, 1.5, false, stroke);
    }
  }

  void _airplane(Canvas canvas) {
    final plane = Path()
      // Rumpf
      ..moveTo(12, 1)
      ..quadraticBezierTo(13.6, 2.4, 13.4, 6)
      ..lineTo(13.4, 9)
      // rechte Tragflaeche
      ..lineTo(23, 14)
      ..lineTo(23, 16)
      ..lineTo(13.4, 13)
      ..lineTo(13.2, 18.5)
      // Hoehenleitwerk rechts
      ..lineTo(16.8, 21.2)
      ..lineTo(16.8, 22.8)
      ..lineTo(12, 21.4)
      // links spiegelbildlich
      ..lineTo(7.2, 22.8)
      ..lineTo(7.2, 21.2)
      ..lineTo(10.8, 18.5)
      ..lineTo(10.6, 13)
      ..lineTo(1, 16)
      ..lineTo(1, 14)
      ..lineTo(10.6, 9)
      ..lineTo(10.6, 6)
      ..quadraticBezierTo(10.4, 2.4, 12, 1)
      ..close();
    canvas.drawPath(plane, _black);
  }

  void _helicopter(Canvas canvas) {
    // Hauptrotor und Rotormast
    canvas.drawRRect(
      RRect.fromLTRBR(1.5, 4, 20.5, 5.8, const Radius.circular(0.9)),
      _black,
    );
    canvas.drawRect(const Rect.fromLTRB(10.2, 5.5, 11.8, 9), _black);
    // Kabine
    canvas.drawOval(const Rect.fromLTRB(3.5, 8.5, 16.5, 17.5), _black);
    // Heckausleger und Heckrotor
    canvas.drawRect(const Rect.fromLTRB(14, 11.2, 22, 13.2), _black);
    canvas.drawRRect(
      RRect.fromLTRBR(20.6, 8, 22.6, 15.6, const Radius.circular(0.8)),
      _black,
    );
    // Fenster
    canvas.drawOval(const Rect.fromLTRB(5, 10, 10, 13.8), _yellow);
    // Kufen
    canvas.drawRect(const Rect.fromLTRB(6, 17, 7.4, 20), _black);
    canvas.drawRect(const Rect.fromLTRB(12.6, 17, 14, 20), _black);
    canvas.drawRRect(
      RRect.fromLTRBR(3, 19.6, 17.5, 21.2, const Radius.circular(0.8)),
      _black,
    );
  }

  void _weather(Canvas canvas) {
    final cloud = Path()
      ..addOval(Rect.fromCircle(center: const Offset(8, 14), radius: 4.6))
      ..addOval(Rect.fromCircle(center: const Offset(13.5, 10.5), radius: 5.6))
      ..addOval(Rect.fromCircle(center: const Offset(18, 14.5), radius: 4.2))
      ..addRRect(
        RRect.fromLTRBR(5, 13.5, 21, 18.6, const Radius.circular(2.5)),
      );
    canvas.drawPath(cloud, _black);
  }

  void _other(Canvas canvas) {
    final ring = Paint()
      ..color = _black.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4;
    canvas.drawCircle(const Offset(12, 12), 8.5, ring);
    canvas.drawCircle(const Offset(12, 12), 3.8, _black);
  }

  @override
  bool shouldRepaint(_AprsIconPainter oldDelegate) => oldDelegate.kind != kind;
}
