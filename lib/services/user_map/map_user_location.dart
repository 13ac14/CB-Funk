import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../platform/app_platform.dart';
import '../app_logger.dart';

/// Eigener Standort fuer "Map User": Freigabe, Genauigkeit und Koordinaten
/// (abgerufen oder von Hand). Unabhaengig von der Freigabe fuer Live-Karte und
/// CB-APRS.
class MapUserLocation extends ChangeNotifier {
  MapUserLocation({Future<(double, double, double)> Function()? locate})
    : _locate = locate ?? _windowsLocation;

  static const String _shareKey = 'mapUserShare';
  static const String _preciseKey = 'mapUserPrecise';
  static const String _latKey = 'mapUserLat';
  static const String _lonKey = 'mapUserLon';

  /// Breite, Laenge, Genauigkeit in Metern
  final Future<(double, double, double)> Function() _locate;

  bool share = false;
  bool precise = false;
  double? latitude;
  double? longitude;
  bool busy = false;

  /// Ergebnis des letzten Abrufs, sonst leer
  String message = '';
  bool _disposed = false;

  bool get hasPosition => latitude != null && longitude != null;

  /// Wird der Standort gerade fuer Map User freigegeben?
  bool get active => share && hasPosition;

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      share = p.getBool(_shareKey) ?? false;
      precise = p.getBool(_preciseKey) ?? false;
      final lat = p.getDouble(_latKey), lon = p.getDouble(_lonKey);
      if (lat != null && lon != null && _valid(lat, lon)) {
        latitude = lat;
        longitude = lon;
      }
    } catch (e) {
      AppLogger.warn('MAPUSER', 'Einstellungen nicht lesbar', e);
    }
    _notify();
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_shareKey, share);
      await p.setBool(_preciseKey, precise);
      final lat = latitude, lon = longitude;
      if (lat != null && lon != null) {
        await p.setDouble(_latKey, lat);
        await p.setDouble(_lonKey, lon);
      }
    } catch (e) {
      AppLogger.warn('MAPUSER', 'Speichern fehlgeschlagen', e);
    }
  }

  Future<void> setShare(bool value) async {
    if (share == value) return;
    share = value;
    _notify();
    await _save();
  }

  Future<void> setPrecise(bool value) async {
    if (precise == value) return;
    precise = value;
    _notify();
    await _save();
  }

  static bool _valid(double lat, double lon) =>
      lat.isFinite &&
      lon.isFinite &&
      lat.abs() <= 90 &&
      lon.abs() <= 180 &&
      !(lat == 0 && lon == 0);

  /// Zahl mit Punkt oder Komma, auch mit Gradzeichen
  static double? parse(String text) =>
      double.tryParse(text.replaceAll('°', '').trim().replaceAll(',', '.'));

  /// Fehlertext oder null, wenn die Eingabe uebernommen wurde
  Future<String?> setManual(String latText, String lonText) async {
    final lat = parse(latText), lon = parse(lonText);
    if (lat == null || !(lat.abs() <= 90)) {
      return 'Breitengrad bitte als Zahl von -90 bis 90, z. B. 51,1657';
    }
    if (lon == null || !(lon.abs() <= 180)) {
      return 'Längengrad bitte als Zahl von -180 bis 180, z. B. 10,4515';
    }
    if (!_valid(lat, lon)) return 'Bitte gültige Koordinaten eintragen';
    latitude = lat;
    longitude = lon;
    message = 'Koordinaten übernommen';
    _notify();
    await _save();
    return null;
  }

  /// Fragt das System (Windows bzw. Android) nach dem Standort
  Future<void> fetch() async {
    if (busy) return;
    busy = true;
    message = 'Standort wird ermittelt …';
    _notify();
    try {
      final (lat, lon, accuracy) = await _locate();
      if (!_valid(lat, lon)) throw const FormatException('ungueltig');
      latitude = double.parse(lat.toStringAsFixed(5));
      longitude = double.parse(lon.toStringAsFixed(5));
      final radius = accuracy >= 1000
          ? '${(accuracy / 1000).round()} km'
          : '${accuracy.round()} m';
      message = accuracy > 0
          ? 'Standort übernommen (laut ${AppPlatform.systemName} auf etwa '
                '$radius genau)'
          : 'Standort übernommen';
      await _save();
    } on LocationServiceDisabledException {
      message =
          'Die ${AppPlatform.systemName}-Standortdienste sind aus. Bitte '
          'Koordinaten eintragen.';
    } on PermissionDeniedException {
      message =
          '${AppPlatform.systemName} erlaubt den Standortzugriff nicht. Bitte '
          'Koordinaten '
          'eintragen.';
    } catch (e) {
      AppLogger.warn('MAPUSER', 'Standort nicht ermittelt', e.runtimeType);
      message =
          '${AppPlatform.systemName} konnte keinen Standort ermitteln. Bitte '
          'Koordinaten '
          'eintragen.';
    } finally {
      busy = false;
      _notify();
    }
  }

  static Future<(double, double, double)> _windowsLocation() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      throw const PermissionDeniedException('Standort');
    }
    final p = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.best,
        timeLimit: Duration(seconds: 15),
      ),
    );
    return (p.latitude, p.longitude, p.accuracy);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
