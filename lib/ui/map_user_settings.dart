import 'dart:async';

import 'package:flutter/material.dart';

import '../services/user_map/map_user_location.dart';
import 'theme.dart';

/// Einstellungen fuer "Map User": Freigabe, Genauigkeit und Koordinaten
class MapUserSettings extends StatefulWidget {
  const MapUserSettings({
    super.key,
    required this.location,
    required this.liveMapShared,
  });

  final MapUserLocation location;

  /// Ist die bisherige Standortfreigabe (Live-Karte/APRS) an?
  final bool liveMapShared;

  @override
  State<MapUserSettings> createState() => _MapUserSettingsState();
}

class _MapUserSettingsState extends State<MapUserSettings> {
  final TextEditingController _lat = TextEditingController();
  final TextEditingController _lon = TextEditingController();
  (double?, double?) _shown = (null, null);
  String? _error;

  MapUserLocation get _location => widget.location;

  @override
  void initState() {
    super.initState();
    _location.addListener(_update);
    _fill();
  }

  @override
  void dispose() {
    _location.removeListener(_update);
    _lat.dispose();
    _lon.dispose();
    super.dispose();
  }

  static String _text(double? value) =>
      value == null ? '' : '$value'.replaceAll('.', ',');

  /// Felder nur ueberschreiben, wenn es neue Koordinaten gibt
  void _fill() {
    final next = (_location.latitude, _location.longitude);
    if (next == _shown) return;
    _shown = next;
    _lat.text = _text(next.$1);
    _lon.text = _text(next.$2);
    _error = null;
  }

  void _update() => setState(_fill);

  bool get _edited =>
      _lat.text.trim() != _text(_shown.$1) ||
      _lon.text.trim() != _text(_shown.$2);

  Future<void> _apply() async {
    final error = await _location.setManual(_lat.text, _lon.text);
    if (!mounted) return;
    setState(() {
      _error = error;
      if (error == null) {
        _lat.text = _text(_location.latitude);
        _lon.text = _text(_location.longitude);
      }
    });
  }

  String get _status {
    if (!_location.share) {
      return widget.liveMapShared
          ? 'Für Map User aus. Achtung: Oben ist „Standort freigeben“ an, '
                'dadurch sehen dich andere auf CB 1 trotzdem.'
          : 'Aus: Dein Standort wird nicht übertragen.';
    }
    if (!_location.hasPosition) {
      return 'Es fehlen noch Koordinaten: abrufen oder eintragen.';
    }
    return _location.precise
        ? 'An: Dein genauer Standort wird auf CB 1 übertragen.'
        : 'An: Dein ungefährer Standort wird auf CB 1 übertragen.';
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkWell(
        onTap: () => unawaited(_location.setShare(!_location.share)),
        child: Row(
          children: [
            Checkbox(
              key: const ValueKey('map-user-share'),
              value: _location.share,
              onChanged: (v) => unawaited(_location.setShare(v ?? false)),
            ),
            const SizedBox(width: 4),
            const Expanded(
              child: Text(
                'Standort für Map User freigeben',
                style: TextStyle(fontSize: 17),
              ),
            ),
          ],
        ),
      ),
      _choice('Ungefährer Standort (ca. 1 km)', false),
      _choice('Genauer Standort', true),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('map-user-fetch'),
          onPressed: _location.busy ? null : () => unawaited(_location.fetch()),
          icon: const Icon(Icons.my_location, size: 18),
          label: const Text('Koordinaten automatisch abrufen'),
        ),
      ),
      const SizedBox(height: 14),
      Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: _field('Breitengrad', 'z. B. 51,1657', _lat, 'map-user-lat'),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _field('Längengrad', 'z. B. 10,4515', _lon, 'map-user-lon'),
          ),
          const SizedBox(width: 12),
          FilledButton(
            key: const ValueKey('map-user-apply'),
            onPressed: _edited ? () => unawaited(_apply()) : null,
            child: const Text('Übernehmen'),
          ),
        ],
      ),
      if (_error != null || _location.message.isNotEmpty)
        _note(
          _error ?? _location.message,
          _error != null ? CbColors.accentRed : CbColors.text,
        ),
      _note(_status, CbColors.text),
      _note(
        'Auf CB 2 wird dein Standort nie übertragen; dort siehst nur du dich '
        'selbst auf der Karte. Auf CB 1 ist die Verbindung unverschlüsselt, '
        'und auch die APRS-Karte der anderen zeigt dich dann. An den '
        'APRS-Server geht von hier nichts.',
        CbColors.textDim,
      ),
    ],
  );

  Widget _choice(String label, bool precise) {
    final selected = _location.precise == precise;
    return InkWell(
      onTap: () => unawaited(_location.setPrecise(precise)),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 26,
              color: selected
                  ? Theme.of(context).colorScheme.primary
                  : CbColors.textDim,
            ),
            const SizedBox(width: 16),
            Expanded(child: Text(label, style: const TextStyle(fontSize: 16))),
          ],
        ),
      ),
    );
  }

  Widget _field(
    String label,
    String hint,
    TextEditingController controller,
    String key,
  ) => TextField(
    key: ValueKey(key),
    controller: controller,
    keyboardType: const TextInputType.numberWithOptions(
      decimal: true,
      signed: true,
    ),
    onChanged: (_) => setState(() => _error = null),
    onSubmitted: (_) => unawaited(_apply()),
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      isDense: true,
      floatingLabelBehavior: FloatingLabelBehavior.always,
    ),
  );

  Widget _note(String text, Color color) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(
      text,
      style: TextStyle(fontSize: 12.5, color: color, height: 1.3),
    ),
  );
}
