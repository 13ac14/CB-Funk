import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Bekannte SDR-Geraete
enum SdrHardware {
  rtlSdr(
    'RTL-SDR (z. B. RTL-SDR Blog V3)',
    canTransmit: false,
    reaches27MHz: true,
    supported: true,
  ),
  hackRf('HackRF One', canTransmit: true, reaches27MHz: true, supported: false),
  pluto(
    'ADALM-Pluto',
    canTransmit: true,
    reaches27MHz: false,
    supported: false,
  );

  const SdrHardware(
    this.label, {
    required this.canTransmit,
    required this.reaches27MHz,
    required this.supported,
  });

  final String label;

  /// Hardware kann grundsaetzlich senden (RX/TX)
  final bool canTransmit;

  /// Erreicht das 27-MHz-Band
  final bool reaches27MHz;

  /// In CB-Funk (Phase 1: nur Empfang) nutzbar
  final bool supported;

  String get kindLabel => canTransmit ? 'RX/TX' : 'RX';
}

/// Ein an Windows angeschlossenes SDR-Geraet
class SdrUsbDevice {
  const SdrUsbDevice({
    required this.hardware,
    required this.instanceId,
    required this.service,
    this.name = '',
  });

  final SdrHardware hardware;

  /// Windows-Geraetekennung der Daten-Schnittstelle
  final String instanceId;

  /// Geladener Treiber (Dienstname), leer = keiner
  final String service;

  /// Name im Geraete-Manager (z. B. "Bulk-In, Interface"), leer = unbekannt
  final String name;

  /// USB-Kennung wie in Zadig angezeigt, z. B. "0BDA 2838 00"
  String get usbId {
    final m = RegExp(
      r'VID_([0-9A-F]{4})&PID_([0-9A-F]{4})(&MI_([0-9A-F]{2}))?',
      caseSensitive: false,
    ).firstMatch(instanceId);
    if (m == null) return '';
    final id = '${m.group(1)!.toUpperCase()} ${m.group(2)!.toUpperCase()}';
    return m.group(4) == null ? id : '$id ${m.group(4)!.toUpperCase()}';
  }

  /// Anzeigename fuer die Anleitung
  String get displayName =>
      name.isEmpty ? hardware.label : '$name (${hardware.label})';

  /// libusb (in rtlsdr.dll/hackrf) braucht WinUSB oder libusbK
  bool get driverOk {
    final s = service.toLowerCase();
    if (hardware == SdrHardware.pluto) return s.isNotEmpty;
    return s == 'winusb' || s == 'libusbk' || s == 'libusb0';
  }
}

/// Erkennung ueber die Windows-Geraeteliste (SetupAPI)
class SdrDeviceScanner {
  SdrDeviceScanner._();

  static final RegExp _vidPid = RegExp(
    r'^USB\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})(&MI_([0-9A-F]{2}))?\\',
    caseSensitive: false,
  );

  static SdrHardware? _kind(String vid, String pid) {
    final v = vid.toUpperCase(), p = pid.toUpperCase();
    if (v == '0BDA' && (p == '2838' || p == '2832')) return SdrHardware.rtlSdr;
    if (v == '1D50' && (p == '6089' || p == 'CC15')) return SdrHardware.hackRf;
    if (v == '0456' && (p == 'B673' || p == 'B672')) return SdrHardware.pluto;
    return null;
  }

  /// Ordnet Windows-Eintraege (Kennung, Treiber) den SDR-Geraeten zu.
  /// Bei Verbundgeraeten zaehlt die Daten-Schnittstelle 0 (MI_00).
  /// [names]: Geraete-Manager-Name je Kennung (optional)
  static List<SdrUsbDevice> classify(
    List<(String, String)> entries, {
    Map<String, String> names = const {},
  }) {
    final byDevice = <String, SdrUsbDevice>{};
    for (final (id, service) in entries) {
      final m = _vidPid.firstMatch(id);
      if (m == null) continue;
      final kind = _kind(m.group(1)!, m.group(2)!);
      if (kind == null) continue;
      final iface = m.group(4);
      if (iface != null && iface != '00') continue; // z. B. Infrarot (MI_01)
      final key = '${kind.name}:${m.group(1)}:${m.group(2)}';
      final device = SdrUsbDevice(
        hardware: kind,
        instanceId: id,
        service: service,
        name: names[id] ?? '',
      );
      final known = byDevice[key];
      // Schnittstelle 0 hat Vorrang vor dem Verbundgeraet selbst
      if (known == null ||
          (iface == '00' && !known.instanceId.contains('&MI_'))) {
        byDevice[key] = device;
      }
    }
    final list = byDevice.values.toList()
      ..sort((a, b) => a.hardware.index.compareTo(b.hardware.index));
    return list;
  }

  /// Angeschlossene SDR-Geraete (nur Windows; sonst leer)
  static List<SdrUsbDevice> scan() {
    if (!Platform.isWindows) return const [];
    try {
      final names = <String, String>{};
      final entries = _presentUsbDevices(names);
      return classify(entries, names: names);
    } catch (_) {
      return const [];
    }
  }

  // ------------------------------------------------------------ SetupAPI
  static List<(String, String)> _presentUsbDevices(Map<String, String> names) {
    final setup = DynamicLibrary.open('setupapi.dll');
    final getClassDevs = setup
        .lookupFunction<
          IntPtr Function(Pointer<Void>, Pointer<Utf16>, IntPtr, Uint32),
          int Function(Pointer<Void>, Pointer<Utf16>, int, int)
        >('SetupDiGetClassDevsW');
    final enumInfo = setup
        .lookupFunction<
          Int32 Function(IntPtr, Uint32, Pointer<Uint8>),
          int Function(int, int, Pointer<Uint8>)
        >('SetupDiEnumDeviceInfo');
    final instanceId = setup
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Uint8>,
            Pointer<Utf16>,
            Uint32,
            Pointer<Uint32>,
          ),
          int Function(
            int,
            Pointer<Uint8>,
            Pointer<Utf16>,
            int,
            Pointer<Uint32>,
          )
        >('SetupDiGetDeviceInstanceIdW');
    final property = setup
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Uint8>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Uint8>,
            Uint32,
            Pointer<Uint32>,
          ),
          int Function(
            int,
            Pointer<Uint8>,
            int,
            Pointer<Uint32>,
            Pointer<Uint8>,
            int,
            Pointer<Uint32>,
          )
        >('SetupDiGetDeviceRegistryPropertyW');
    final destroy = setup
        .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'SetupDiDestroyDeviceInfoList',
        );

    const digcfPresent = 0x2, digcfAllClasses = 0x4, spdrpService = 0x4;
    const spdrpDeviceDesc = 0x0, spdrpFriendlyName = 0xC;
    const infoSize = 32; // SP_DEVINFO_DATA (x64)
    final enumerator = 'USB'.toNativeUtf16();
    final info = calloc<Uint8>(infoSize);
    final idBuf = calloc<Uint16>(512).cast<Utf16>();
    final propBuf = calloc<Uint8>(512);
    final needed = calloc<Uint32>();
    final type = calloc<Uint32>();
    final result = <(String, String)>[];
    final set = getClassDevs(
      nullptr,
      enumerator,
      0,
      digcfPresent | digcfAllClasses,
    );
    try {
      if (set == -1) return result;
      for (var i = 0; ; i++) {
        info.cast<Uint32>().value = infoSize;
        if (enumInfo(set, i, info) == 0) break;
        if (instanceId(set, info, idBuf, 512, needed) == 0) continue;
        final id = idBuf.toDartString();
        if (_vidPid.firstMatch(id) == null) continue;
        var service = '';
        propBuf.cast<Uint16>().value = 0;
        if (property(set, info, spdrpService, type, propBuf, 512, needed) !=
            0) {
          service = propBuf.cast<Utf16>().toDartString();
        }
        for (final prop in const [spdrpFriendlyName, spdrpDeviceDesc]) {
          propBuf.cast<Uint16>().value = 0;
          if (property(set, info, prop, type, propBuf, 510, needed) != 0) {
            final n = propBuf.cast<Utf16>().toDartString().trim();
            if (n.isNotEmpty) {
              names[id] = n;
              break;
            }
          }
        }
        result.add((id, service));
      }
    } finally {
      if (set != -1) destroy(set);
      calloc.free(enumerator);
      calloc.free(info);
      calloc.free(idBuf);
      calloc.free(propBuf);
      calloc.free(needed);
      calloc.free(type);
    }
    return result;
  }
}
