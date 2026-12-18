import 'package:flutter/foundation.dart';

import '../../state/radio_controller.dart';
import '../mqtt_service.dart';
import 'zello_service.dart';

/// Verbindet den Zello-Dienst mit dem Funkbetrieb (nur lesend plus
/// Audio senden/empfangen ueber das bestehende CB-Netz).
class RadioZelloLink implements ZelloRadioLink {
  RadioZelloLink(this.radio);

  final RadioController radio;

  @override
  bool get power => radio.power;

  @override
  int get channel => radio.channel;

  @override
  int get modulationIndex => radio.modulation.index;

  @override
  int get antennaDb => radio.antenna.db;

  /// Die Bruecke gehoert zu CB 1; auf CB 2 ruht sie, damit nichts ungefragt
  /// in ein fremdes Netz (oder von dort nach Zello) laeuft.
  bool get _ownNetwork => radio.mqtt.network == FunkNet.cb1;

  @override
  bool get networkOnline => _ownNetwork && radio.mqtt.state == LinkState.online;

  @override
  Stream<Uint8List> get networkAudio =>
      radio.mqtt.audioStream.where((_) => _ownNetwork);

  @override
  void publishAudio(Uint8List packet) {
    if (_ownNetwork) radio.mqtt.publishAudio(packet);
  }

  @override
  void addListener(VoidCallback listener) => radio.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => radio.removeListener(listener);
}
