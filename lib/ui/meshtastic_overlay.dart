import 'dart:async';

import 'package:flutter/material.dart';

import '../services/meshtastic/mesh_history.dart';
import '../services/meshtastic/mesh_mqtt.dart';
import '../services/meshtastic/mesh_proto.dart';
import '../services/meshtastic/mesh_service.dart';

const Color _panel = Color(0xFF21150F);
const Color _panelDark = Color(0xFF100C09);
const Color _panelLight = Color(0xFF352116);
const Color _border = Color(0xFF6D482C);
const Color _text = Color(0xFFFFE1B4);
const Color _textDim = Color(0xFFBAA084);
const Color _accent = Color(0xFFFFC666);
const Color _title = Color(0xFFE9C99C);

/// Verschiebbares Fenster fuer den Meshtastic-Chat (Node im Heimnetz oder
/// MQTT-Broker unterwegs).
class MeshtasticOverlay extends StatefulWidget {
  const MeshtasticOverlay({
    super.key,
    required this.service,
    required this.onClose,
  });

  final MeshService service;
  final VoidCallback onClose;

  @override
  State<MeshtasticOverlay> createState() => _MeshtasticOverlayState();
}

class _MeshtasticOverlayState extends State<MeshtasticOverlay> {
  static const double _width = 620;
  static const double _height = 540;
  // Links oben: die Tastenreihe (ab x = 640) bleibt frei
  Offset _position = const Offset(10, 20);
  late final TextEditingController _host = TextEditingController(
    text: widget.service.host,
  );
  late final TextEditingController _broker = TextEditingController(
    text: widget.service.mqtt.host,
  );
  final TextEditingController _message = TextEditingController();
  final ScrollController _scroll = ScrollController();

  /// MQTT-Einstellungen offen (Entwurf, erst mit SPEICHERN uebernommen)
  _MqttDraft? _draft;

  @override
  void dispose() {
    _host.dispose();
    _broker.dispose();
    _message.dispose();
    _scroll.dispose();
    _draft?.dispose();
    super.dispose();
  }

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
    );
  }

  void _openSettings() {
    _draft?.dispose();
    setState(() => _draft = _MqttDraft(_mesh.mqtt));
  }

  void _closeSettings() {
    _draft?.dispose();
    setState(() => _draft = null);
  }

  void _saveSettings() {
    final draft = _draft;
    if (draft == null) return;
    final next = draft.build(_mesh.mqtt.copyWith(host: _broker.text.trim()));
    final problem = next.problem;
    if (problem != null) {
      setState(() => draft.error = problem);
      return;
    }
    _mesh.setMqtt(next);
    _closeSettings();
  }

  void _setBroker(String value) {
    _mesh.setMqtt(_mesh.mqtt.copyWith(host: value.trim()));
  }

  void _importFromNode() {
    try {
      final summary = _mesh.importFromNode();
      _broker.text = _mesh.mqtt.host;
      _toast(summary);
    } catch (e) {
      _toast('$e');
    }
  }

  MeshService get _mesh => widget.service;

  void _send() {
    final text = _message.text;
    if (text.trim().isEmpty) return;
    try {
      _mesh.send(text);
      _message.clear();
      setState(() {});
    } catch (e) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('$e'), duration: const Duration(seconds: 3)),
      );
    }
  }

  @override
  Widget build(BuildContext context) => Positioned(
    left: _position.dx,
    top: _position.dy,
    width: _width,
    height: _height,
    child: Material(
      elevation: 22,
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          color: _panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFC18A53), width: 2),
          boxShadow: const [
            BoxShadow(
              color: Colors.black87,
              blurRadius: 18,
              offset: Offset(0, 7),
            ),
          ],
        ),
        child: ListenableBuilder(
          listenable: _mesh,
          builder: (context, _) => Column(
            children: [
              _titleBar(),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _modeRow(),
                      const SizedBox(height: 6),
                      _mesh.isMqtt ? _mqttRow() : _nodeRow(),
                      const SizedBox(height: 4),
                      _statusRow(),
                      if (!_mesh.isMqtt &&
                          (_mesh.scanning || _mesh.scanResults.isNotEmpty))
                        _scanRow(),
                      const SizedBox(height: 8),
                      if (_mesh.isMqtt && _draft != null)
                        Expanded(child: _mqttSettings(_draft!))
                      else ...[
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SizedBox(width: 180, child: _conversations()),
                              const SizedBox(width: 10),
                              Expanded(child: _messages()),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        _inputRow(),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _titleBar() => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onPanUpdate: (details) => setState(() {
      _position = Offset(
        (_position.dx + details.delta.dx).clamp(0.0, 1280.0 - _width),
        (_position.dy + details.delta.dy).clamp(0.0, 720.0 - _height),
      );
    }),
    child: Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: const BoxDecoration(
        color: Color(0xFF51301D),
        borderRadius: BorderRadius.vertical(top: Radius.circular(11)),
      ),
      child: Row(
        children: [
          const Icon(Icons.hub_outlined, color: Color(0xFFFFD89B), size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'MESHTASTIC · ${_mesh.isMqtt ? 'MQTT' : 'HEIMNETZ'}'
              '${_mesh.myNode == null ? '' : ' · ${_mesh.myNode!.label}'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFFFE4B7),
                fontSize: 11,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
              ),
            ),
          ),
          const Text(
            'VERSCHIEBEN',
            style: TextStyle(color: Color(0xFFCFB18A), fontSize: 8),
          ),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Schließen (Verbindung bleibt bestehen)',
            onPressed: widget.onClose,
            icon: const Icon(Icons.close, size: 17),
            color: const Color(0xFFFFD89B),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
          ),
        ],
      ),
    ),
  );

  Widget _nodeRow() {
    final busy = _mesh.state == MeshState.connecting;
    final online = _mesh.state == MeshState.connected;
    return Row(
      children: [
        const Text(
          'NODE',
          style: TextStyle(
            color: _title,
            fontWeight: FontWeight.w800,
            fontSize: 9,
          ),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 170,
          child: TextField(
            controller: _host,
            enabled: !online && !busy,
            style: const TextStyle(color: _text, fontSize: 12),
            decoration: _field('IP oder Name, z. B. 192.168.178.135'),
            onChanged: _mesh.setHost,
            onSubmitted: (_) => unawaited(_mesh.connect()),
          ),
        ),
        const SizedBox(width: 6),
        _button(
          online || busy ? 'TRENNEN' : 'VERBINDEN',
          active: online,
          onPressed: online || busy
              ? () => unawaited(_mesh.disconnect())
              : _mesh.host.isEmpty
              ? null
              : () => unawaited(_mesh.connect()),
        ),
        const SizedBox(width: 6),
        _button(
          _mesh.scanning ? 'SUCHT …' : 'IM NETZ SUCHEN',
          onPressed: _mesh.scanning ? null : () => unawaited(_mesh.scan()),
        ),
        const Spacer(),
        if (_mesh.canImportFromNode)
          Tooltip(
            message:
                'Broker, Hauptthema und Kanalschlüssel der Node für den '
                'MQTT-Betrieb übernehmen',
            child: _button('FÜR MQTT ÜBERNEHMEN', onPressed: _importFromNode),
          ),
      ],
    );
  }

  Widget _modeRow() {
    Widget choice(String label, MeshMode mode) {
      final active = _mesh.mode == mode;
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: _button(
          label,
          active: active,
          onPressed: active
              ? null
              : () {
                  _closeSettings();
                  unawaited(_mesh.setMode(mode));
                },
        ),
      );
    }

    return Row(
      children: [
        const Text(
          'WEG',
          style: TextStyle(
            color: _title,
            fontWeight: FontWeight.w800,
            fontSize: 9,
          ),
        ),
        const SizedBox(width: 6),
        choice('HEIMNETZ (WLAN)', MeshMode.wlan),
        choice('MQTT (UNTERWEGS)', MeshMode.mqtt),
        const Spacer(),
        SizedBox(
          width: 22,
          child: Checkbox(
            value: _mesh.autoConnect,
            visualDensity: VisualDensity.compact,
            activeColor: _accent,
            checkColor: _panel,
            side: const BorderSide(color: Color(0xFF9B7048)),
            onChanged: (v) => _mesh.setAutoConnect(v ?? false),
          ),
        ),
        const SizedBox(width: 4),
        const Text(
          'Beim Start\nverbinden',
          style: TextStyle(color: _textDim, fontSize: 9, height: 1.1),
        ),
      ],
    );
  }

  Widget _mqttRow() {
    final busy = _mesh.state == MeshState.connecting;
    final online = _mesh.state == MeshState.connected;
    final editing = _draft != null;
    return Row(
      children: [
        const Text(
          'BROKER',
          style: TextStyle(
            color: _title,
            fontWeight: FontWeight.w800,
            fontSize: 9,
          ),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 262,
          child: TextField(
            controller: _broker,
            enabled: !online && !busy,
            style: const TextStyle(color: _text, fontSize: 12),
            decoration: _field('Adresse des MQTT-Brokers'),
            onChanged: _setBroker,
            onSubmitted: (_) => unawaited(_mesh.connect()),
          ),
        ),
        const SizedBox(width: 6),
        _button(
          online || busy ? 'TRENNEN' : 'VERBINDEN',
          active: online,
          onPressed: online || busy
              ? () => unawaited(_mesh.disconnect())
              : editing || _mesh.mqtt.problem != null
              ? null
              : () => unawaited(_mesh.connect()),
        ),
        const SizedBox(width: 6),
        _button(
          'EINSTELLUNGEN',
          active: editing,
          onPressed: editing ? _closeSettings : _openSettings,
        ),
      ],
    );
  }

  Widget _label(String text) => Text(
    text,
    style: const TextStyle(
      color: _title,
      fontSize: 9,
      fontWeight: FontWeight.w800,
    ),
  );

  Widget _input(
    TextEditingController c, {
    required String hint,
    required bool enabled,
    bool obscure = false,
    Widget? suffix,
    ValueChanged<String>? onChanged,
    Key? key,
  }) => TextField(
    key: key,
    controller: c,
    enabled: enabled,
    obscureText: obscure,
    style: const TextStyle(color: _text, fontSize: 12),
    decoration: _field(hint).copyWith(
      suffixIcon: suffix,
      suffixIconConstraints: const BoxConstraints.tightFor(
        width: 30,
        height: 24,
      ),
    ),
    onChanged: onChanged,
  );

  Widget _eye(bool hidden, VoidCallback toggle) => IconButton(
    tooltip: hidden ? 'Anzeigen' : 'Verbergen',
    onPressed: toggle,
    icon: Icon(
      hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined,
      size: 16,
    ),
    color: _textDim,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 28, height: 24),
  );

  Widget _mqttSettings(_MqttDraft d) {
    final locked =
        _mesh.state == MeshState.connected ||
        _mesh.state == MeshState.connecting;
    final edit = !locked;
    void changed(String _) {
      if (d.error != null) setState(() => d.error = null);
    }

    return Container(
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              children: [
                if (locked)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 6),
                    child: Text(
                      'Zum Ändern erst TRENNEN.',
                      style: TextStyle(color: _accent, fontSize: 10),
                    ),
                  ),
                Row(
                  children: [
                    _label('PORT'),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 64,
                      child: _input(
                        d.port,
                        hint: '1883',
                        enabled: edit,
                        onChanged: changed,
                      ),
                    ),
                    const SizedBox(width: 12),
                    _label('HAUPTTHEMA'),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 120,
                      child: _input(
                        d.root,
                        hint: 'msh/2',
                        enabled: edit,
                        onChanged: changed,
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 22,
                      child: Checkbox(
                        value: d.tls,
                        visualDensity: VisualDensity.compact,
                        activeColor: _accent,
                        checkColor: _panel,
                        side: const BorderSide(color: Color(0xFF9B7048)),
                        onChanged: edit
                            ? (v) => setState(() => d.tls = v ?? false)
                            : null,
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Text(
                      'TLS',
                      style: TextStyle(color: _textDim, fontSize: 10),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    _label('BENUTZER'),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _input(
                        d.user,
                        hint: 'leer = ohne Anmeldung',
                        enabled: edit,
                        onChanged: changed,
                      ),
                    ),
                    const SizedBox(width: 12),
                    _label('PASSWORT'),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _input(
                        d.pass,
                        hint: 'leer = ohne',
                        enabled: edit,
                        obscure: d.hidePass,
                        suffix: _eye(
                          d.hidePass,
                          () => setState(() => d.hidePass = !d.hidePass),
                        ),
                        onChanged: changed,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    _label('MEIN NAME'),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _input(
                        d.longName,
                        hint: _mesh.mqttLongName,
                        enabled: edit,
                        onChanged: changed,
                      ),
                    ),
                    const SizedBox(width: 12),
                    _label('KURZ'),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 70,
                      child: _input(
                        d.shortName,
                        hint: _mesh.mqttShortName,
                        enabled: edit,
                        onChanged: changed,
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    'Leer = aus dem Rufzeichen · eigene Kennung im Mesh: '
                    '${meshNodeId(_mesh.mqttNodeNum)}',
                    style: const TextStyle(color: _textDim, fontSize: 9),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    _label('KANÄLE (NAME WIE IN DER NODE · SCHLÜSSEL/PSK)'),
                    const Spacer(),
                    _button(
                      '+ KANAL',
                      onPressed: edit && d.channels.length < 8
                          ? () => setState(d.addChannel)
                          : null,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                for (var i = 0; i < d.channels.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 18,
                          child: Text(
                            '$i',
                            style: const TextStyle(
                              color: _textDim,
                              fontSize: 10,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 130,
                          child: _input(
                            d.channels[i].name,
                            key: ValueKey('mqtt-channel-name-$i'),
                            hint: i == 0 ? 'LongFast' : 'Kanalname',
                            enabled: edit,
                            onChanged: changed,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _input(
                            d.channels[i].psk,
                            key: ValueKey('mqtt-channel-psk-$i'),
                            hint: 'Schlüssel (Base64), z. B. AQ==',
                            enabled: edit,
                            obscure: d.channels[i].hidden,
                            suffix: _eye(
                              d.channels[i].hidden,
                              () => setState(
                                () => d.channels[i].hidden =
                                    !d.channels[i].hidden,
                              ),
                            ),
                            onChanged: changed,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Kanal entfernen',
                          onPressed: edit && d.channels.length > 1
                              ? () => setState(() => d.removeChannel(i))
                              : null,
                          icon: const Icon(Icons.close, size: 15),
                          color: _textDim,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 28,
                            height: 28,
                          ),
                        ),
                      ],
                    ),
                  ),
                const Text(
                  'Kanal 0 ist der Hauptkanal (Direktnachrichten). Tipp: Im '
                  'Heimnetz mit der Node verbinden und „FÜR MQTT ÜBERNEHMEN“ '
                  'wählen – dann stimmen Broker, Thema und Schlüssel genau. '
                  'Passwort und Schlüssel werden nur auf diesem PC '
                  'verschlüsselt gespeichert.',
                  style: TextStyle(color: _textDim, fontSize: 9, height: 1.3),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: _border),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    d.error ?? '',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFF8C78),
                      fontSize: 10,
                    ),
                  ),
                ),
                _button('ABBRECHEN', onPressed: _closeSettings),
                const SizedBox(width: 6),
                _button(
                  'SPEICHERN',
                  active: true,
                  onPressed: edit ? _saveSettings : null,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusRow() {
    final color = switch (_mesh.state) {
      MeshState.connected => const Color(0xFF7CD67C),
      MeshState.connecting => _accent,
      MeshState.failed => const Color(0xFFFF8C78),
      MeshState.off => _textDim,
    };
    final extra = _mesh.connected
        ? ' · ${_mesh.nodes.length} Teilnehmer'
              '${_mesh.presetName.isEmpty ? '' : ' · ${_mesh.presetName}'}'
        : '';
    return Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '${_mesh.status}$extra',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: color, fontSize: 10),
          ),
        ),
      ],
    );
  }

  Widget _scanRow() => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Row(
      children: [
        Text(
          _mesh.scanning
              ? 'Suche … ${(_mesh.scanProgress * 100).round()} %'
              : _mesh.scanResults.isEmpty
              ? 'Keine weitere Node gefunden'
              : 'Gefunden:',
          style: const TextStyle(color: _textDim, fontSize: 10),
        ),
        const SizedBox(width: 8),
        for (final host in _mesh.scanResults)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ActionChip(
              label: Text(host, style: const TextStyle(fontSize: 10)),
              visualDensity: VisualDensity.compact,
              backgroundColor: _panelLight,
              labelStyle: const TextStyle(color: _text),
              side: const BorderSide(color: Color(0xFF9B7048)),
              onPressed: _mesh.connected
                  ? null
                  : () {
                      _host.text = host;
                      _mesh.setHost(host);
                    },
            ),
          ),
      ],
    ),
  );

  Widget _conversations() {
    final channels = _mesh.channels.isEmpty
        ? const [MeshChannel(index: 0, name: '', primary: true)]
        : _mesh.channels;
    final peers = _mesh.directPeers;
    final candidates =
        _mesh.nodes.values.where((n) => n.num != _mesh.myNodeNum).toList()
          ..sort(
            (a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()),
          );
    return Container(
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              children: [
                _section('KANÄLE'),
                for (final c in channels)
                  _conversationTile(
                    MeshConversation.channel(c.index),
                    '# ${_mesh.channelLabel(c.index)}',
                  ),
                _section('DIREKT'),
                if (peers.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    child: Text(
                      'Noch keine',
                      style: TextStyle(color: _textDim, fontSize: 10),
                    ),
                  ),
                for (final peer in peers)
                  _conversationTile(
                    MeshConversation.direct(peer),
                    _mesh.nameOf(peer),
                  ),
              ],
            ),
          ),
          const Divider(height: 1, color: _border),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: DropdownButton<int>(
              value: null,
              isExpanded: true,
              isDense: true,
              hint: const Text(
                '+ Direktnachricht an …',
                style: TextStyle(color: _accent, fontSize: 10),
              ),
              dropdownColor: _panelLight,
              style: const TextStyle(color: _text, fontSize: 11),
              underline: const SizedBox.shrink(),
              items: [
                for (final node in candidates)
                  DropdownMenuItem(
                    value: node.num,
                    child: Text(
                      node.hopsAway == null
                          ? node.label
                          : '${node.label} · ${node.hopsAway} Hops',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (nodeNum) {
                if (nodeNum != null) {
                  _mesh.select(MeshConversation.direct(nodeNum));
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _section(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
    child: Text(
      label,
      style: const TextStyle(
        color: _title,
        fontSize: 9,
        fontWeight: FontWeight.w800,
      ),
    ),
  );

  Widget _conversationTile(MeshConversation c, String label) {
    final selected = _mesh.selected == c;
    final unread = _mesh.unread[c] ?? 0;
    return InkWell(
      onTap: () => _mesh.select(c),
      child: Container(
        color: selected ? const Color(0xFF4A2E1C) : null,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? _accent : _text,
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                ),
              ),
            ),
            if (unread > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                decoration: BoxDecoration(
                  color: _accent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '$unread',
                  style: const TextStyle(
                    color: _panel,
                    fontSize: 9,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _messages() {
    final list = _mesh.messagesFor(_mesh.selected);
    final c = _mesh.selected;
    final heading = c.isDirect
        ? 'Direkt mit ${_mesh.nameOf(c.peer!)}'
        : 'Kanal ${_mesh.channelLabel(c.channel!)}';
    return Container(
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
            child: Text(
              heading,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: _title,
                fontSize: 10,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const Divider(height: 1, color: _border),
          Expanded(
            child: list.isEmpty
                ? const Center(
                    child: Text(
                      'Noch keine Nachrichten',
                      style: TextStyle(color: _textDim, fontSize: 11),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    reverse: true,
                    padding: const EdgeInsets.all(8),
                    itemCount: list.length,
                    itemBuilder: (context, index) =>
                        _bubble(list[list.length - 1 - index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _bubble(MeshMessage m) {
    final t = m.time;
    String two(int v) => v.toString().padLeft(2, '0');
    final today = DateTime.now();
    final sameDay =
        t.year == today.year && t.month == today.month && t.day == today.day;
    final stamp =
        '${sameDay ? '' : '${two(t.day)}.${two(t.month)}. '}'
        '${two(t.hour)}:${two(t.minute)}';
    final name = m.outgoing ? 'Ich' : _mesh.nameOf(m.from);
    return Align(
      alignment: m.outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 360),
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: m.outgoing ? const Color(0xFF4A2E1C) : _panelLight,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: m.outgoing ? const Color(0xFF9B7048) : _border,
          ),
        ),
        child: Column(
          crossAxisAlignment: m.outgoing
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            Text(
              '$name · $stamp',
              style: const TextStyle(
                color: _accent,
                fontSize: 9,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 2),
            SelectableText(
              m.text,
              style: const TextStyle(color: _text, fontSize: 12),
            ),
            if (m.outgoing && _mesh.delivery[m.id] != null)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _mesh.delivery[m.id]!.text,
                  style: TextStyle(
                    fontSize: 9,
                    color: switch (_mesh.delivery[m.id]!.state) {
                      MeshDeliveryState.delivered => const Color(0xFF7CC97A),
                      MeshDeliveryState.failed => const Color(0xFFE07060),
                      _ => _textDim,
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _inputRow() {
    final bytes = MeshService.textBytes(_message.text);
    final tooLong = bytes > meshMaxTextBytes;
    final canSend =
        _mesh.connected && !tooLong && _message.text.trim().isNotEmpty;
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _message,
            enabled: _mesh.connected,
            style: const TextStyle(color: _text, fontSize: 12),
            decoration: _field(
              _mesh.connected
                  ? 'Nachricht (Enter sendet)'
                  : 'Erst mit der Node verbinden',
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => canSend ? _send() : null,
          ),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 62,
          child: Text(
            '$bytes/$meshMaxTextBytes',
            textAlign: TextAlign.right,
            style: TextStyle(
              color: tooLong ? const Color(0xFFFF8C78) : _textDim,
              fontSize: 9,
            ),
          ),
        ),
        const SizedBox(width: 6),
        _button('SENDEN', onPressed: canSend ? _send : null),
      ],
    );
  }

  InputDecoration _field(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: _textDim, fontSize: 11),
    isDense: true,
    filled: true,
    fillColor: _panelDark,
    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
    enabledBorder: OutlineInputBorder(
      borderSide: const BorderSide(color: _border),
      borderRadius: BorderRadius.circular(6),
    ),
    disabledBorder: OutlineInputBorder(
      borderSide: const BorderSide(color: Color(0xFF3E2A1B)),
      borderRadius: BorderRadius.circular(6),
    ),
    focusedBorder: OutlineInputBorder(
      borderSide: const BorderSide(color: _accent),
      borderRadius: BorderRadius.circular(6),
    ),
  );

  Widget _button(
    String label, {
    required VoidCallback? onPressed,
    bool active = false,
  }) => OutlinedButton(
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      foregroundColor: _text,
      backgroundColor: active
          ? const Color(0xFF6A321E)
          : const Color(0xFF3B2618),
      side: BorderSide(color: active ? _accent : const Color(0xFF9B7048)),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      minimumSize: const Size(0, 32),
      textStyle: const TextStyle(fontSize: 9, fontWeight: FontWeight.w800),
    ),
    child: Text(label),
  );
}

/// Bearbeitungsstand der MQTT-Einstellungen
class _MqttDraft {
  _MqttDraft(MeshMqttSettings s)
    : port = TextEditingController(text: '${s.port}'),
      root = TextEditingController(text: s.root),
      user = TextEditingController(text: s.username),
      pass = TextEditingController(text: s.password),
      longName = TextEditingController(text: s.longName),
      shortName = TextEditingController(text: s.shortName),
      tls = s.tls,
      channels = [
        for (final c in s.channels) _ChannelDraft(c.name, c.psk),
        if (s.channels.isEmpty) _ChannelDraft('LongFast', 'AQ=='),
      ];

  final TextEditingController port;
  final TextEditingController root;
  final TextEditingController user;
  final TextEditingController pass;
  final TextEditingController longName;
  final TextEditingController shortName;
  bool tls;
  bool hidePass = true;
  final List<_ChannelDraft> channels;
  String? error;

  void addChannel() => channels.add(_ChannelDraft('', ''));

  void removeChannel(int i) => channels.removeAt(i).dispose();

  MeshMqttSettings build(MeshMqttSettings base) => base.copyWith(
    port: int.tryParse(port.text.trim()) ?? -1,
    root: root.text.trim(),
    username: user.text.trim(),
    password: pass.text,
    tls: tls,
    longName: longName.text.trim(),
    shortName: shortName.text.trim(),
    channels: [
      for (final c in channels)
        MeshMqttChannel(name: c.name.text.trim(), psk: c.psk.text.trim()),
    ],
  );

  void dispose() {
    for (final c in [port, root, user, pass, longName, shortName]) {
      c.dispose();
    }
    for (final c in channels) {
      c.dispose();
    }
  }
}

class _ChannelDraft {
  _ChannelDraft(String name, String psk)
    : name = TextEditingController(text: name),
      psk = TextEditingController(text: psk);

  final TextEditingController name;
  final TextEditingController psk;
  bool hidden = true;

  void dispose() {
    name.dispose();
    psk.dispose();
  }
}
