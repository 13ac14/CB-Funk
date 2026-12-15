import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/moderation/moderation_service.dart';
import 'theme.dart';

const _lilac = Color(0xFFB9A8FF);

/// Einstellungen -> Admin-Bereich: Freischalten mit Schluessel und Passwort,
/// danach Uebersicht aller Sperren und Passwort aendern.
class AdminPanel extends StatefulWidget {
  const AdminPanel({super.key, required this.moderation});

  final ModerationService moderation;

  @override
  State<AdminPanel> createState() => _AdminPanelState();
}

class _AdminPanelState extends State<AdminPanel> {
  final TextEditingController _key = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _next = TextEditingController();
  final TextEditingController _repeat = TextEditingController();
  bool _busy = false;
  bool _changing = false;
  String? _message;
  bool _error = false;

  ModerationService get _m => widget.moderation;

  @override
  void dispose() {
    _key.dispose();
    _password.dispose();
    _next.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _run(Future<String?> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    String? text;
    var failed = false;
    try {
      text = await action();
    } on AdminKeyException catch (e) {
      text = e.message;
      failed = true;
    } on StateError catch (e) {
      text = e.message;
      failed = true;
    } catch (e) {
      text = 'Fehler: $e';
      failed = true;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = text;
      _error = failed;
    });
  }

  Future<void> _unlock() => _run(() async {
    await _m.unlock(_password.text, keyText: _m.hasAdminKey ? null : _key.text);
    _password.clear();
    _key.clear();
    return null;
  });

  Future<void> _changePassword() => _run(() async {
    if (_next.text != _repeat.text) {
      throw const AdminKeyException('Die neuen Passwörter sind verschieden');
    }
    await _m.changePassword(_password.text, _next.text);
    _password.clear();
    _next.clear();
    _repeat.clear();
    _changing = false;
    return 'Passwort geändert. Es gilt für den Schlüssel auf diesem PC. '
        'Kopiere den Schlüssel jetzt neu in deine Sicherung.';
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _m,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_m.available)
          _text(
            'In dieser Programmversion ist kein Admin-Schlüssel hinterlegt. '
            'Er wird einmalig mit tools\\admin-schluessel.bat erzeugt.',
          )
        else if (_m.isAdmin)
          ..._unlocked(context)
        else
          ..._login(),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              _message!,
              style: TextStyle(
                fontSize: 14,
                color: _error ? CbColors.accentRed : CbColors.online,
              ),
            ),
          ),
      ],
    ),
  );

  List<Widget> _login() => [
    _text(
      _m.hasAdminKey
          ? 'Der Admin-Schlüssel ist auf diesem PC gespeichert. Mit dem '
                'Passwort schaltest du die Admin-Befehle frei, bis das '
                'Programm beendet wird.'
          : 'Nur für Admins. Füge beim ersten Mal den Admin-Schlüssel ein '
                '(Zeile beginnt mit ${AdminKey.prefix}) und gib das '
                'Admin-Passwort ein.',
    ),
    const SizedBox(height: 12),
    if (!_m.hasAdminKey)
      _field('Admin-Schlüssel', _key, key: const ValueKey('admin-key')),
    _field(
      'Admin-Passwort',
      _password,
      secret: true,
      key: const ValueKey('admin-password'),
      onSubmitted: _unlock,
    ),
    Row(
      children: [
        FilledButton(
          onPressed: _busy ? null : _unlock,
          child: Text(_busy ? 'Prüfe …' : 'Freischalten'),
        ),
        const Spacer(),
        if (_m.hasAdminKey)
          TextButton(
            onPressed: _busy ? null : _m.forgetAdminKey,
            child: const Text(
              'Schlüssel von diesem PC entfernen',
              style: TextStyle(color: CbColors.textDim),
            ),
          ),
      ],
    ),
  ];

  List<Widget> _unlocked(BuildContext context) {
    final entries = _m.entries;
    return [
      _text(
        'Freigeschaltet. In der Stationsliste oben links öffnet ein Klick auf '
        'eine Station das Menü mit den Admin-Befehlen.',
      ),
      _heading('Gesperrte Stationen (${entries.length})'),
      if (entries.isEmpty)
        _text('Zurzeit ist niemand gesperrt.')
      else
        for (final e in entries) _entry(e),
      _heading('Admin-Schlüssel'),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: _m.adminKeyText));
              setState(() {
                _error = false;
                _message =
                    'Schlüssel kopiert. Ohne Passwort ist er wertlos, gib '
                    'ihn trotzdem nur an Admins weiter.';
              });
            },
            child: const Text(
              'Schlüssel kopieren',
              style: TextStyle(color: _lilac),
            ),
          ),
          TextButton(
            onPressed: () => setState(() => _changing = !_changing),
            child: const Text(
              'Passwort ändern',
              style: TextStyle(color: _lilac),
            ),
          ),
          TextButton(
            onPressed: _m.lock,
            child: const Text('Abmelden', style: TextStyle(color: _lilac)),
          ),
        ],
      ),
      if (_changing) ...[
        const SizedBox(height: 6),
        _field('Bisheriges Passwort', _password, secret: true),
        _field(
          'Neues Passwort (mindestens ${AdminKey.minPasswordLength} Zeichen)',
          _next,
          secret: true,
        ),
        _field('Neues Passwort wiederholen', _repeat, secret: true),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            onPressed: _busy ? null : _changePassword,
            child: Text(_busy ? 'Einen Moment …' : 'Passwort speichern'),
          ),
        ),
      ],
    ];
  }

  Widget _entry(ModerationEntry e) {
    final ban = e.level == ModerationLevel.ban;
    final details = [
      ban ? 'Komplett gesperrt' : 'Mikro gesperrt',
      ModerationService.untilText(e.until),
      if (e.by.isNotEmpty) 'von ${e.by}',
      if (e.uid.isEmpty) 'nur Rufzeichen',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(
            ban ? Icons.block : Icons.mic_off,
            size: 18,
            color: ban ? CbColors.accentRed : const Color(0xFFFFB300),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  e.label,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  details,
                  style: const TextStyle(fontSize: 12, color: CbColors.textDim),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => _run(() async {
              _m.release(e);
              return '${e.label} ist wieder frei';
            }),
            child: Text(
              ban ? 'Entsperren' : 'Freigeben',
              style: const TextStyle(color: CbColors.online),
            ),
          ),
        ],
      ),
    );
  }

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.only(top: 18, bottom: 6),
    child: Text(
      text,
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
  );

  Widget _text(String text) => Text(
    text,
    style: const TextStyle(fontSize: 14, height: 1.35, color: CbColors.textDim),
  );

  Widget _field(
    String label,
    TextEditingController controller, {
    Key? key,
    bool secret = false,
    VoidCallback? onSubmitted,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextField(
      key: key,
      controller: controller,
      obscureText: secret,
      autocorrect: false,
      enableSuggestions: false,
      onSubmitted: onSubmitted == null ? null : (_) => onSubmitted(),
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        floatingLabelBehavior: FloatingLabelBehavior.always,
      ),
    ),
  );
}
