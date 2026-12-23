import 'dart:async';

import 'package:flutter/material.dart';

import '../platform/app_platform.dart';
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
        telnet.unreadTalk > 0 ? 'TELNET ✉' : 'TELNET',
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

  /// Android-Hochformat: schmale Anordnung ohne Seitwaerts-Schieben
  bool get _narrow =>
      AppPlatform.android && MediaQuery.sizeOf(context).width < 600;

  @override
  void initState() {
    super.initState();
    // Nach dem Aufbau: Fenster sichtbar, Nachrichten gelten als gelesen
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _t.setViewVisible(true);
    });
  }

  @override
  void dispose() {
    _t.setViewVisible(false);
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

  /// "TALK <call> " ins Eingabefeld, Text dahinter tippen, Enter sendet
  void _reply(String call) {
    final text = 'TALK $call ';
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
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
        if (_draft == null && _t.connected && _t.stationsAtNode.isNotEmpty) ...[
          const SizedBox(height: 6),
          _stationsRow(),
        ],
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
    final connect = _button(
      online || busy ? 'TRENNEN' : 'VERBINDEN',
      active: online,
      onPressed: online || busy
          ? () => unawaited(_t.disconnect())
          : _draft != null
          ? null
          : () => unawaited(_t.connect()),
    );
    final settings = IconButton(
      tooltip: 'Telnet-Einstellungen',
      onPressed: _draft != null ? _closeSettings : _openSettings,
      icon: Icon(
        Icons.settings_outlined,
        size: 17,
        color: _draft != null ? _accent : const Color(0xFFFFD89B),
      ),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
    );
    if (_narrow) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 6,
            children: [
              PacketModeSwitch(telnet: _t),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [connect, const SizedBox(width: 4), settings],
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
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
            ],
          ),
        ],
      );
    }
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
                  final line = lines[i];
                  if (line.kind == TelnetLineKind.talk) return _talkLine(line);
                  return _lineText(line.text, line.kind);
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

  /// Private Nachricht (TALK): hervorgehoben, mit ANTWORTEN
  Widget _talkLine(TelnetLine line) {
    final from = line.from ?? '?';
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: const EdgeInsets.fromLTRB(6, 3, 3, 3),
      decoration: BoxDecoration(
        color: const Color(0xFF3A2410),
        border: Border.all(color: _accent),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Row(
        children: [
          const Icon(Icons.mail_outline, size: 14, color: _accent),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '$from: ${line.text}',
              style: const TextStyle(
                fontFamily: 'Consolas',
                fontFamilyFallback: ['Courier New', 'monospace'],
                fontSize: 11,
                height: 1.25,
                color: _text,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: 'Antwort an $from (TALK)',
            child: _button(
              'ANTWORTEN',
              active: true,
              onPressed: _t.connected ? () => _reply(from) : null,
            ),
          ),
        ],
      ),
    );
  }

  /// Stationen aus der Nutzerliste: Klick = TALK an diese Station
  Widget _stationsRow() => SizedBox(
    height: 26,
    child: Row(
      children: [
        const Text(
          'AM KNOTEN:',
          style: TextStyle(
            color: _title,
            fontSize: 9,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: _t.stationsAtNode.length,
            separatorBuilder: (_, _) => const SizedBox(width: 4),
            itemBuilder: (context, i) {
              final call = _t.stationsAtNode[i];
              return Tooltip(
                message: 'Nachricht an $call (TALK)',
                child: _button(call, onPressed: () => _reply(call)),
              );
            },
          ),
        ),
      ],
    ),
  );

  Widget _inputRow() {
    final online = _t.connected;
    if (_narrow) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: _commandField(online)),
              const SizedBox(width: 6),
              _button('SENDEN', onPressed: online ? _send : null),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _button('MH', onPressed: online ? () => _send('MH') : null),
                    _button(
                      'WER IST DA?',
                      onPressed: online ? () => _send('U') : null,
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Anzeige leeren',
                onPressed: _t.lines.isEmpty ? null : _t.clearScreen,
                icon: const Icon(Icons.delete_sweep_outlined, size: 17),
                color: const Color(0xFFFFD89B),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
              ),
            ],
          ),
        ],
      );
    }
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
        const SizedBox(width: 4),
        Tooltip(
          message: 'Wer ist gerade am Knoten angemeldet? (USER)',
          child: _button(
            'WER IST DA?',
            onPressed: online ? () => _send('U') : null,
          ),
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

  /// Befehlszeile (Android-Hochformat; am PC steht sie direkt in der Zeile)
  Widget _commandField(bool online) => TextField(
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
  );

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
                if (_narrow) ...[
                  Row(
                    children: [
                      label('SERVER'),
                      field(
                        d.host,
                        TelnetSettings.defaultHost,
                        key: const ValueKey('telnet-host'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      label('PORT'),
                      field(
                        d.port,
                        '${TelnetSettings.defaultPort}',
                        key: const ValueKey('telnet-port'),
                        width: 90,
                      ),
                    ],
                  ),
                ] else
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
          if (_narrow)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (d.error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        d.error!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFFFF8C78),
                          fontSize: 10,
                        ),
                      ),
                    ),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _button(
                        'STANDARD',
                        onPressed: locked
                            ? null
                            : () => setState(d.restoreDefaults),
                      ),
                      _button('ABBRECHEN', onPressed: _closeSettings),
                      _button(
                        'SPEICHERN',
                        active: true,
                        onPressed: locked ? null : _save,
                      ),
                    ],
                  ),
                ],
              ),
            )
          else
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
                    onPressed: locked
                        ? null
                        : () => setState(d.restoreDefaults),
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
