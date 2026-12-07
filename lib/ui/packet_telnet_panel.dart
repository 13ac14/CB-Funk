import 'dart:async';

import 'package:flutter/material.dart';

import '../services/packet_telnet_service.dart';

const Color _panelDark = Color(0xFF100C09);
const Color _border = Color(0xFF6D482C);
const Color _text = Color(0xFFFFE1B4);
const Color _textDim = Color(0xFFBAA084);
const Color _accent = Color(0xFFFFC666);
const Color _title = Color(0xFFE9C99C);

/// Kompakter Umschalter FUNK / TELNET fuer das Packet-Fenster
class PacketModeSwitch extends StatelessWidget {
  const PacketModeSwitch({super.key, required this.telnet});

  final PacketTelnetService telnet;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _segment(
        'FUNK',
        tooltip:
            'Funk/Direkt: 1200 Baud über Kanal 24 bzw. Programm zu Programm',
        active: telnet.mode == PacketMode.radio,
        left: true,
        onTap: () => telnet.setMode(PacketMode.radio),
      ),
      _segment(
        'TELNET',
        tooltip: 'Packet-Knoten über das Internet (${telnet.targetLabel})',
        active: telnet.mode == PacketMode.telnet,
        left: false,
        onTap: () => telnet.setMode(PacketMode.telnet),
      ),
    ],
  );

  Widget _segment(
    String label, {
    required String tooltip,
    required bool active,
    required bool left,
    required VoidCallback onTap,
  }) => Tooltip(
    message: tooltip,
    child: InkWell(
      onTap: active ? null : onTap,
      borderRadius: BorderRadius.horizontal(
        left: left ? const Radius.circular(6) : Radius.zero,
        right: left ? Radius.zero : const Radius.circular(6),
      ),
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? const Color(0xFF6A321E) : const Color(0xFF3B2618),
          border: Border.all(color: active ? _accent : const Color(0xFF9B7048)),
          borderRadius: BorderRadius.horizontal(
            left: left ? const Radius.circular(6) : Radius.zero,
            right: left ? Radius.zero : const Radius.circular(6),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? _accent : _text,
            fontSize: 9,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    ),
  );
}

/// Telnet-Betrieb: Verbinden/Trennen, Einstellungen, Terminal, Eingabe
class PacketTelnetView extends StatefulWidget {
  const PacketTelnetView({super.key, required this.telnet});

  final PacketTelnetService telnet;

  @override
  State<PacketTelnetView> createState() => _PacketTelnetViewState();
}

class _PacketTelnetViewState extends State<PacketTelnetView> {
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  _TelnetDraft? _draft;

  PacketTelnetService get _t => widget.telnet;

  @override
  void dispose() {
    _input.dispose();
    _inputFocus.dispose();
    _draft?.dispose();
    super.dispose();
  }

  void _send([String? fixed]) {
    final text = fixed ?? _input.text;
    if (!_t.connected) return;
    try {
      _t.send(text);
      if (fixed == null) _input.clear();
    } catch (e) {
      _toast('$e');
    }
    _inputFocus.requestFocus();
  }

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 3)),
    );
  }

  void _openSettings() {
    _draft?.dispose();
    setState(() => _draft = _TelnetDraft(_t.settings));
  }

  void _closeSettings() {
    _draft?.dispose();
    setState(() => _draft = null);
  }

  void _save() {
    final d = _draft;
    if (d == null) return;
    final next = d.build();
    final problem = next.problem;
    if (problem != null) {
      setState(() => d.error = problem);
      return;
    }
    _t.setSettings(next);
    _closeSettings();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _t,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bar(),
        const SizedBox(height: 8),
        Expanded(child: _draft != null ? _settings(_draft!) : _terminal()),
        const SizedBox(height: 6),
        _inputRow(),
        const SizedBox(height: 4),
        Text(
          _t.status,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: _statusColor, fontSize: 9),
        ),
      ],
    ),
  );

  Color get _statusColor => switch (_t.state) {
    TelnetState.connected => const Color(0xFF7CD67C),
    TelnetState.connecting => _accent,
    TelnetState.failed => const Color(0xFFFF8C78),
    TelnetState.off => const Color(0xFFE4CCAA),
  };

  Widget _bar() {
    final online = _t.state == TelnetState.connected;
    final busy = _t.state == TelnetState.connecting;
    return Row(
      children: [
        PacketModeSwitch(telnet: _t),
        const SizedBox(width: 8),
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: _statusColor,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            _t.targetLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: _title,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        _button(
          online || busy ? 'TRENNEN' : 'VERBINDEN',
          active: online,
          onPressed: online || busy
              ? () => unawaited(_t.disconnect())
              : _draft != null
              ? null
              : () => unawaited(_t.connect()),
        ),
        const SizedBox(width: 4),
        IconButton(
          tooltip: 'Telnet-Einstellungen',
          onPressed: _draft != null ? _closeSettings : _openSettings,
          icon: Icon(
            Icons.settings_outlined,
            size: 17,
            color: _draft != null ? _accent : const Color(0xFFFFD89B),
          ),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        ),
      ],
    );
  }

  Widget _terminal() {
    final lines = _t.lines;
    final pending = _t.pending;
    final count = lines.length + (pending.isEmpty ? 0 : 1);
    return Container(
      decoration: BoxDecoration(
        color: _panelDark,
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: count == 0
          ? Center(
              child: Text(
                'Telnet zu ${_t.targetLabel}\n'
                'Login als ${_t.loginCallSign.isEmpty ? '–' : _t.loginCallSign}',
                textAlign: TextAlign.center,
                style: const TextStyle(color: _textDim, fontSize: 11),
              ),
            )
          : SelectionArea(
              child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.all(8),
                itemCount: count,
                itemBuilder: (context, index) {
                  final i = count - 1 - index;
                  if (i == lines.length) return _lineText(pending, null);
                  return _lineText(lines[i].text, lines[i].kind);
                },
              ),
            ),
    );
  }

  Widget _lineText(String text, TelnetLineKind? kind) => Text(
    text.isEmpty ? ' ' : text,
    style: TextStyle(
      fontFamily: 'Consolas',
      fontFamilyFallback: const ['Courier New', 'monospace'],
      fontSize: 11,
      height: 1.25,
      color: switch (kind) {
        TelnetLineKind.sent => _accent,
        TelnetLineKind.system => _textDim,
        _ => const Color(0xFFE6D2B9),
      },
      fontStyle: kind == TelnetLineKind.system
          ? FontStyle.italic
          : FontStyle.normal,
    ),
  );

  Widget _inputRow() {
    final online = _t.connected;
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _input,
            focusNode: _inputFocus,
            enabled: online,
            maxLength: 250,
            style: const TextStyle(
              color: _text,
              fontSize: 12,
              fontFamily: 'Consolas',
              fontFamilyFallback: ['Courier New', 'monospace'],
            ),
            decoration: _decoration(
              online ? 'Befehl (Enter sendet), z. B. MH' : 'Erst verbinden',
            ).copyWith(counterText: ''),
            onSubmitted: (_) => _send(),
          ),
        ),
        const SizedBox(width: 6),
        _button('SENDEN', onPressed: online ? _send : null),
        const SizedBox(width: 4),
        Tooltip(
          message: 'Zuletzt gehörte Stationen (MH)',
          child: _button('MH', onPressed: online ? () => _send('MH') : null),
        ),
        IconButton(
          tooltip: 'Anzeige leeren',
          onPressed: _t.lines.isEmpty ? null : _t.clearScreen,
          icon: const Icon(Icons.delete_sweep_outlined, size: 17),
          color: const Color(0xFFFFD89B),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        ),
      ],
    );
  }

  Widget _settings(_TelnetDraft d) {
    final locked =
        _t.state == TelnetState.connected || _t.state == TelnetState.connecting;
    void changed(String _) {
      if (d.error != null) setState(() => d.error = null);
    }

    Widget label(String text) => SizedBox(
      width: 78,
      child: Text(
        text,
        style: const TextStyle(
          color: _title,
          fontSize: 9,
          fontWeight: FontWeight.w800,
        ),
      ),
    );

    Widget field(
      TextEditingController c,
      String hint, {
      Key? key,
      double? width,
      bool upper = false,
    }) {
      final f = TextField(
        key: key,
        controller: c,
        enabled: !locked,
        textCapitalization: upper
            ? TextCapitalization.characters
            : TextCapitalization.none,
        style: const TextStyle(color: _text, fontSize: 12),
        decoration: _decoration(hint),
        onChanged: changed,
      );
      return width == null
          ? Expanded(child: f)
          : SizedBox(width: width, child: f);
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
                    label('ZIEL'),
                    field(
                      d.name,
                      TelnetSettings.defaultName,
                      key: const ValueKey('telnet-name'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    label('SERVER'),
                    field(
                      d.host,
                      TelnetSettings.defaultHost,
                      key: const ValueKey('telnet-host'),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      'PORT',
                      style: TextStyle(
                        color: _title,
                        fontSize: 9,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(width: 6),
                    field(
                      d.port,
                      '${TelnetSettings.defaultPort}',
                      key: const ValueKey('telnet-port'),
                      width: 70,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    label('RUFZEICHEN'),
                    field(
                      d.call,
                      _t.defaultLoginCallSign.isEmpty
                          ? 'leer = aus den Einstellungen'
                          : 'leer = ${_t.defaultLoginCallSign} (Einstellungen)',
                      key: const ValueKey('telnet-call'),
                      upper: true,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    const SizedBox(width: 78),
                    SizedBox(
                      width: 22,
                      child: Checkbox(
                        value: d.autoLogin,
                        visualDensity: VisualDensity.compact,
                        activeColor: _accent,
                        checkColor: const Color(0xFF21150F),
                        side: const BorderSide(color: Color(0xFF9B7048)),
                        onChanged: locked
                            ? null
                            : (v) => setState(() => d.autoLogin = v ?? true),
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Expanded(
                      child: Text(
                        'Bei „Login:“ automatisch mit dem Rufzeichen anmelden',
                        style: TextStyle(color: _textDim, fontSize: 10),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  'Vorgabe: MO0NET (User only) · www.mo1net.de · Port 10023. '
                  'Ändern, falls der Server wechselt; STANDARD stellt die '
                  'Vorgabe wieder her.',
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
                _button(
                  'STANDARD',
                  onPressed: locked ? null : () => setState(d.restoreDefaults),
                ),
                const SizedBox(width: 6),
                _button('ABBRECHEN', onPressed: _closeSettings),
                const SizedBox(width: 6),
                _button(
                  'SPEICHERN',
                  active: true,
                  onPressed: locked ? null : _save,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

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
      minimumSize: const Size(0, 30),
      textStyle: const TextStyle(fontSize: 9, fontWeight: FontWeight.w800),
    ),
    child: Text(label),
  );

  InputDecoration _decoration(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: _textDim, fontSize: 11),
    isDense: true,
    filled: true,
    fillColor: _panelDark,
    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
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
}

/// Bearbeitungsstand der Telnet-Einstellungen
class _TelnetDraft {
  _TelnetDraft(TelnetSettings s)
    : name = TextEditingController(text: s.name),
      host = TextEditingController(text: s.host),
      port = TextEditingController(text: '${s.port}'),
      call = TextEditingController(text: s.callSign),
      autoLogin = s.autoLogin;

  final TextEditingController name;
  final TextEditingController host;
  final TextEditingController port;
  final TextEditingController call;
  bool autoLogin;
  String? error;

  void restoreDefaults() {
    const d = TelnetSettings();
    name.text = d.name;
    host.text = d.host;
    port.text = '${d.port}';
    autoLogin = d.autoLogin;
    error = null;
  }

  TelnetSettings build() => TelnetSettings(
    name: name.text.trim(),
    host: host.text.trim(),
    port: int.tryParse(port.text.trim()) ?? -1,
    callSign: call.text.trim().toUpperCase(),
    autoLogin: autoLogin,
  );

  void dispose() {
    name.dispose();
    host.dispose();
    port.dispose();
    call.dispose();
  }
}
