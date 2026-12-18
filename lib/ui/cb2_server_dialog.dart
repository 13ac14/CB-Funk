import 'package:flutter/material.dart';

import '../services/cb2/cb2_config_store.dart';
import '../services/cb2/cb2_login_check.dart';
import '../services/cb2/cb2_settings.dart';
import '../state/radio_controller.dart';
import 'theme.dart';

/// Serverdaten fuer CB 2: fuer alle veroeffentlichen oder (Notfall) nur auf
/// diesem PC eintragen. Nur nach der vorhandenen Admin-Freischaltung.
Future<void> showCb2ServerDialog(
  BuildContext context,
  RadioController radio,
) async {
  final current = await radio.mqtt.cb2Config.current();
  final overridden = await radio.mqtt.cb2Config.overridden;
  if (!context.mounted || !radio.mqtt.moderation.isAdmin) return;
  await showDialog<void>(
    context: context,
    builder: (_) =>
        Cb2ServerDialog(radio: radio, current: current, overridden: overridden),
  );
}

class Cb2ServerDialog extends StatefulWidget {
  const Cb2ServerDialog({
    super.key,
    required this.radio,
    required this.current,
    this.overridden = false,
    this.checkLogin = checkCb2Login,
  });

  final RadioController radio;
  final Cb2Server current;

  /// Gerade gelten eigene statt der veroeffentlichten Daten
  final bool overridden;

  /// Probe-Anmeldung vor dem Veroeffentlichen (in Tests ersetzt)
  final Future<String?> Function(Cb2Server server) checkLogin;

  @override
  State<Cb2ServerDialog> createState() => _Cb2ServerDialogState();
}

class _Cb2ServerDialogState extends State<Cb2ServerDialog> {
  late final TextEditingController _url = TextEditingController(
    text: widget.current.url,
  );
  late final TextEditingController _user = TextEditingController(
    text: widget.current.user,
  );
  final TextEditingController _password = TextEditingController();
  String? _error;
  String? _progress;

  bool get _busy => _progress != null;
  Cb2ConfigStore get _store => widget.radio.mqtt.cb2Config;
  bool get _hasPassword => widget.current.password.isNotEmpty;

  @override
  void dispose() {
    _url.dispose();
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  /// Eingegebene Daten oder null (dann steht der Grund in [_error])
  Cb2Server? _input() {
    final problem =
        Cb2Server.urlProblem(_url.text) ??
        // Sperre kann inzwischen wieder aktiv sein
        (widget.radio.mqtt.moderation.isAdmin
            ? null
            : 'Der Admin-Bereich ist nicht freigeschaltet');
    if (problem != null) {
      setState(() => _error = problem);
      return null;
    }
    return Cb2Server(
      url: _url.text.trim(),
      user: _user.text.trim(),
      password: _password.text.isEmpty
          ? widget.current.password
          : _password.text,
    );
  }

  void _step(String progress) => setState(() {
    _progress = progress;
    _error = null;
  });

  void _fail(String error) {
    if (!mounted) return;
    setState(() {
      _progress = null;
      _error = error;
    });
  }

  Future<void> _publish() async {
    if (_busy) return;
    final server = _input();
    if (server == null) return;
    _step('Anmeldung am CB-2-Server wird geprüft …');
    final problem = await widget.checkLogin(server);
    if (!mounted) return;
    if (problem != null) {
      return _fail('$problem. Es wurde nichts veröffentlicht.');
    }
    _step('Wird veröffentlicht …');
    try {
      await _store.publish(server);
    } on Cb2ConfigException catch (e) {
      return _fail(e.message);
    } on StateError catch (e) {
      return _fail(e.message);
    } on FormatException catch (e) {
      return _fail(e.message);
    }
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Veröffentlicht – CB 2 ist jetzt für alle bereit'),
        ),
      );
    Navigator.of(context).pop();
  }

  Future<void> _saveHere() async {
    if (_busy) return;
    final server = _input();
    if (server == null) return;
    _step('Wird gespeichert …');
    if (!await _store.saveOverride(server)) {
      return _fail('Konnte auf diesem PC nicht sicher gespeichert werden');
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    await widget.radio.applyCb2Server(server);
  }

  Future<void> _reset() async {
    if (_busy) return;
    _step('Wird zurückgesetzt …');
    await Cb2Settings.reset();
    final server = await _store.current();
    if (!mounted) return;
    Navigator.of(context).pop();
    if (server.complete) await widget.radio.applyCb2Server(server);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('CB-2-Serverdaten'),
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.overridden
                ? 'Auf diesem PC gelten gerade eigene Daten.'
                : _store.hasPublished
                ? 'Es gelten die veröffentlichten Daten.'
                : 'Es sind noch keine Daten veröffentlicht.',
            style: const TextStyle(fontSize: 13, color: CbColors.textDim),
          ),
          if (widget.overridden)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy ? null : _reset,
                child: const Text('Eigene Daten verwerfen'),
              ),
            ),
          const SizedBox(height: 16),
          _field('Adresse (wss://…)', _url, const ValueKey('cb2-url')),
          _field('Benutzer', _user, const ValueKey('cb2-user')),
          _field(
            'Passwort',
            _password,
            const ValueKey('cb2-password'),
            secret: true,
            hint: _hasPassword ? 'gespeichert – leer lassen = behalten' : null,
          ),
          if (_error != null)
            Text(
              _error!,
              style: const TextStyle(fontSize: 13, color: CbColors.accentRed),
            )
          else
            Text(
              _progress ??
                  'Veröffentlichte Daten gehen verschlüsselt über CB 1 an alle '
                      'CB-Funk-Programme.',
              style: const TextStyle(fontSize: 13, color: CbColors.textDim),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.of(context).pop(),
        child: const Text('Abbrechen'),
      ),
      OutlinedButton(
        onPressed: _busy ? null : _saveHere,
        child: const Text('Nur auf diesem PC'),
      ),
      FilledButton(
        onPressed: _busy ? null : _publish,
        child: const Text('Für alle veröffentlichen'),
      ),
    ],
  );

  Widget _field(
    String label,
    TextEditingController controller,
    Key key, {
    bool secret = false,
    String? hint,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      key: key,
      controller: controller,
      obscureText: secret,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        floatingLabelBehavior: FloatingLabelBehavior.always,
      ),
    ),
  );
}
