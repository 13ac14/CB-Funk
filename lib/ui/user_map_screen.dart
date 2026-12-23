import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:provider/provider.dart';

import '../platform/app_platform.dart';
import '../services/mqtt_service.dart';
import '../services/user_map/user_map_service.dart';
import '../state/radio_controller.dart';

const Color _green = Color(0xFF12A150);
const Color _red = Color(0xFFE01B1B);

/// Vollbild-Karte "Map User": Stationen des gerade gewaehlten Netzes. Wer
/// spricht (auch man selbst), leuchtet rot.
class UserMapScreen extends StatefulWidget {
  const UserMapScreen({super.key, required this.service, required this.onBack});

  final UserMapService service;
  final VoidCallback onBack;

  @override
  State<UserMapScreen> createState() => _UserMapScreenState();
}

class _UserMapScreenState extends State<UserMapScreen> {
  final MapController _controller = MapController();
  late final Timer _refresh;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _refresh = Timer.periodic(
      const Duration(seconds: 2),
      (_) => widget.service.refresh(),
    );
  }

  @override
  void dispose() {
    _refresh.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _zoomBy(double amount) {
    if (!_ready) return;
    final camera = _controller.camera;
    _controller.move(camera.center, (camera.zoom + amount).clamp(3.0, 18.0));
  }

  @override
  Widget build(BuildContext context) {
    final radio = context.watch<RadioController>();
    return Scaffold(
      body: ListenableBuilder(
        listenable: widget.service,
        builder: (context, _) => _map(radio),
      ),
    );
  }

  Widget _map(RadioController radio) {
    final stations = widget.service.stations(
      ownName: radio.callSign,
      ownChannel: radio.channel,
      ownTalking: radio.transmitting || radio.digitalTransmitActive,
    );
    final placed = stations.where((s) => s.position != null).toList();
    final hidden = stations
        .where((s) => s.position == null && s.talking)
        .toList();
    final net = radio.network == FunkNet.cb1 ? 'CB 1' : 'CB 2';
    final online = radio.mqtt.state == LinkState.online;
    // Android-Hochformat: Hinweise passen sich der schmalen Breite an
    final narrow =
        AppPlatform.android && MediaQuery.sizeOf(context).width < 600;
    final status = _note(
      online
          ? '$net · ${placed.length} auf der Karte · '
                '${stations.length - placed.length} ohne Standort'
          : '$net · keine Verbindung',
      const Color(0xE6172028),
    );
    final map = Stack(
      fit: StackFit.expand,
      children: [
        FlutterMap(
          mapController: _controller,
          options: MapOptions(
            initialCenter: const LatLng(51.1657, 10.4515),
            initialZoom: 6,
            minZoom: 3,
            maxZoom: 18,
            onMapReady: () => setState(() => _ready = true),
          ),
          children: [
            TileLayer(
              urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
              userAgentPackageName: 'de.cbfunk.cb_funk',
            ),
            MarkerLayer(
              markers: [
                for (final s in placed)
                  Marker(
                    key: ValueKey(s.sid),
                    point: LatLng(s.position!.$1, s.position!.$2),
                    width: 190,
                    height: 76,
                    alignment: Alignment.topCenter,
                    child: UserMapMarker(station: s),
                  ),
              ],
            ),
            const RichAttributionWidget(
              attributions: [
                TextSourceAttribution('© OpenStreetMap contributors'),
              ],
            ),
          ],
        ),
        Positioned(
          left: 14,
          top: 14,
          child: Material(
            color: Colors.white,
            elevation: 3,
            borderRadius: BorderRadius.circular(6),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                _zoomButton(Icons.add, 'Vergrößern', () => _zoomBy(1)),
                const SizedBox(
                  width: 34,
                  child: Divider(height: 1, color: Color(0xFFCCCCCC)),
                ),
                _zoomButton(Icons.remove, 'Verkleinern', () => _zoomBy(-1)),
              ],
            ),
          ),
        ),
        Positioned(
          right: 14,
          top: 14,
          child: FilledButton(
            onPressed: widget.onBack,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF123F6D),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            child: const Text(
              'Schließen',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
        ),
        if (narrow)
          Positioned(
            left: 14,
            right: 14,
            bottom: 14,
            child: Align(alignment: Alignment.centerLeft, child: status),
          )
        else
          Positioned(left: 14, bottom: 14, child: status),
        if (hidden.isNotEmpty)
          Positioned(
            left: narrow ? 64 : 170,
            right: narrow ? 14 : 170,
            top: narrow ? 76 : 16,
            child: Center(child: _note(_talkText(hidden), _red, large: true)),
          ),
      ],
    );
    // Android: nicht unter Statusleiste/Kamera-Aussparung zeichnen
    return AppPlatform.android ? SafeArea(child: map) : map;
  }

  static String _talkText(List<UserMapStation> talkers) {
    final shown = talkers.reversed.take(3).map((s) => s.label).join('   |   ');
    final more = talkers.length > 3 ? '   +${talkers.length - 3}' : '';
    return 'Spricht: $shown$more';
  }

  Widget _zoomButton(IconData icon, String tooltip, VoidCallback onPressed) =>
      IconButton(
        onPressed: onPressed,
        tooltip: tooltip,
        icon: Icon(icon, color: Colors.black87),
      );

  Widget _note(String text, Color color, {bool large = false}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(8),
      boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 5)],
    ),
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: Colors.white,
        fontSize: large ? 14 : 12,
        fontWeight: large ? FontWeight.w700 : FontWeight.w500,
      ),
    ),
  );
}

/// Beschriftung, Parabolspiegel und Kanalzahl; die Unterkante liegt auf dem
/// Standort
class UserMapMarker extends StatelessWidget {
  const UserMapMarker({super.key, required this.station});

  final UserMapStation station;

  @override
  Widget build(BuildContext context) {
    final talking = station.talking;
    final color = talking ? _red : _green;
    return Column(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: talking ? _red : const Color(0xF2FFFFFF),
            borderRadius: BorderRadius.circular(3),
            boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 3)],
          ),
          child: DefaultTextStyle.merge(
            style: TextStyle(
              color: talking ? Colors.white : Colors.black87,
              fontSize: 11.5,
              height: 1.2,
              fontWeight: FontWeight.w700,
            ),
            // Lange Namen kuerzen, der Kanal bleibt immer lesbar
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    station.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(' · Kanal ${station.channel}', maxLines: 1),
              ],
            ),
          ),
        ),
        const SizedBox(height: 2),
        Container(
          decoration: talking
              ? const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0x4DE01B1B),
                  boxShadow: [
                    BoxShadow(
                      color: Color(0xB3FF2A2A),
                      blurRadius: 14,
                      spreadRadius: 4,
                    ),
                  ],
                )
              : null,
          child: CustomPaint(
            size: const Size(30, 28),
            painter: DishPainter(color),
          ),
        ),
        Container(
          constraints: const BoxConstraints(minWidth: 22),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: Colors.white, width: 1.2),
          ),
          child: Text(
            '${station.channel}',
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              height: 1.15,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      ],
    );
  }
}

/// Kleiner Parabolspiegel, der nach rechts oben zeigt
class DishPainter extends CustomPainter {
  const DishPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Paint()
      ..color = const Color(0xFF10261A)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final fill = Paint()..color = color;
    canvas
      ..save()
      ..scale(size.width / 30, size.height / 28);
    final foot = Path()
      ..moveTo(11, 17)
      ..lineTo(6, 27)
      ..lineTo(19, 27)
      ..close();
    canvas
      ..drawPath(foot, fill)
      ..drawPath(foot, outline)
      // Schuessel: Rand von links oben nach rechts unten
      ..save()
      ..translate(13.5, 12.5)
      ..rotate(math.pi / 4);
    final bowl = Path()
      ..moveTo(-11, 0)
      ..arcToPoint(
        const Offset(11, 0),
        radius: const Radius.elliptical(11, 8.5),
        clockwise: false,
      )
      ..close();
    final rim = Rect.fromCenter(center: Offset.zero, width: 22, height: 6);
    canvas
      ..drawPath(bowl, fill)
      ..drawPath(bowl, outline)
      ..drawOval(rim, Paint()..color = Color.lerp(color, Colors.white, 0.55)!)
      ..drawOval(rim, outline)
      // Empfaenger
      ..drawLine(Offset.zero, const Offset(0, -9), outline)
      ..drawCircle(const Offset(0, -9.5), 2, fill)
      ..drawCircle(const Offset(0, -9.5), 2, outline)
      ..restore()
      ..restore();
  }

  @override
  bool shouldRepaint(DishPainter old) => old.color != color;
}
