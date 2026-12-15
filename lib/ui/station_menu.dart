import 'package:flutter/material.dart';

import '../services/moderation/moderation_service.dart';
import '../services/mqtt_service.dart';
import 'theme.dart';

const _menuColor = Color(0xFF30333A);
const _warn = Color(0xFFFFB300);

enum _StationAction { ignore, mute, ban, release }

/// Zeile der Stationsliste. Klick oeffnet das Menue: "Ignorieren" fuer
/// jeden, die Admin-Befehle nur nach Freischaltung im Admin-Bereich.
class StationTile extends StatelessWidget {
  const StationTile({
    super.key,
    required this.station,
    required this.moderation,
  });

  final StationEntry station;
  final ModerationService moderation;

  @override
  Widget build(BuildContext context) {
    final ignored = !station.own && moderation.isIgnored(station.sid);
    final muted =
        !station.own &&
        moderation.isAdmin &&
        moderation.levelOf(station.sid) == ModerationLevel.mute;
    final row = Row(
      children: [
        const Icon(Icons.circle, size: 6, color: CbColors.online),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            station.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: ignored ? CbColors.textDim : const Color(0xFFE8D2B2),
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        if (muted) const Icon(Icons.mic_off, size: 11, color: _warn),
        if (ignored)
          const Icon(Icons.volume_off, size: 11, color: CbColors.textDim),
      ],
    );
    if (station.own) return row;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (details) => _openMenu(context, details.globalPosition),
        child: row,
      ),
    );
  }

  Future<void> _openMenu(BuildContext context, Offset position) async {
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final at = overlay.globalToLocal(position);
    final ignored = moderation.isIgnored(station.sid);
    final level = moderation.levelOf(station.sid);

    PopupMenuItem<_StationAction> item(
      _StationAction action,
      IconData icon,
      String text, {
      Color color = CbColors.text,
    }) => PopupMenuItem(
      value: action,
      height: 38,
      child: Row(
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: color),
            ),
          ),
        ],
      ),
    );

    final action = await showMenu<_StationAction>(
      context: context,
      color: _menuColor,
      constraints: const BoxConstraints(minWidth: 180, maxWidth: 340),
      position: RelativeRect.fromRect(
        at & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        PopupMenuItem(
          enabled: false,
          height: 30,
          child: Text(
            station.label,
            style: const TextStyle(
              fontSize: 12,
              color: CbColors.textDim,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        item(
          _StationAction.ignore,
          ignored ? Icons.volume_up : Icons.volume_off,
          ignored ? 'Nicht mehr ignorieren' : 'Ignorieren (nur für mich)',
        ),
        if (moderation.isAdmin) ...[
          const PopupMenuDivider(),
          if (level == ModerationLevel.none)
            item(
              _StationAction.mute,
              Icons.mic_off,
              'Mikro sperren (für alle)',
              color: _warn,
            )
          else
            item(
              _StationAction.release,
              Icons.mic,
              'Mikro wieder freigeben',
              color: CbColors.online,
            ),
          item(
            _StationAction.ban,
            Icons.block,
            'Rauswerfen / Sperren',
            color: CbColors.accentRed,
          ),
        ],
      ],
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case _StationAction.ignore:
        moderation.setIgnored(station.sid, !ignored);
      case _StationAction.release:
        runModeration(context, () => moderation.releaseStation(station.sid));
      case _StationAction.mute:
        await _confirm(context, ModerationLevel.mute);
      case _StationAction.ban:
        await _confirm(context, ModerationLevel.ban);
    }
  }

  Future<void> _confirm(BuildContext context, ModerationLevel level) async {
    final choice = await showDialog<_Duration>(
      context: context,
      builder: (_) => _RestrictDialog(
        label: station.label,
        level: level,
        gateway: moderation.isGateway(station.sid),
        fixedId: moderation.hasFixedId(station.sid),
      ),
    );
    if (choice == null || !context.mounted) return;
    runModeration(
      context,
      () => moderation.restrict(station.sid, level, duration: choice.value),
    );
  }
}

/// Fuehrt einen Admin-Befehl aus und zeigt Fehler verstaendlich an
void runModeration(BuildContext context, VoidCallback command) {
  try {
    command();
  } on StateError catch (e) {
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(e.message)));
  }
}

enum _Duration {
  hour('1 Stunde', Duration(hours: 1)),
  day('24 Stunden', Duration(hours: 24)),
  forever('Dauerhaft', null);

  const _Duration(this.label, this.value);
  final String label;
  final Duration? value;
}

class _RestrictDialog extends StatefulWidget {
  const _RestrictDialog({
    required this.label,
    required this.level,
    required this.gateway,
    required this.fixedId,
  });

  final String label;
  final ModerationLevel level;
  final bool gateway;
  final bool fixedId;

  @override
  State<_RestrictDialog> createState() => _RestrictDialogState();
}

class _RestrictDialogState extends State<_RestrictDialog> {
  _Duration _duration = _Duration.day;

  @override
  Widget build(BuildContext context) {
    final ban = widget.level == ModerationLevel.ban;
    Widget warning(String text) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(text, style: const TextStyle(fontSize: 13, color: _warn)),
    );
    return AlertDialog(
      backgroundColor: const Color(0xFF26282C),
      title: Text(
        ban ? '${widget.label} sperren?' : '${widget.label}: Mikro sperren?',
        style: const TextStyle(fontSize: 18),
      ),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              ban
                  ? 'Die Station fliegt aus dem Funknetz und kann weder hören '
                        'noch senden. Freigeben kannst du sie im Admin-Bereich '
                        'der Einstellungen.'
                  : 'Die Station kann weiter zuhören, aber nicht mehr senden.',
              style: const TextStyle(fontSize: 14, height: 1.3),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                for (final d in _Duration.values)
                  ChoiceChip(
                    label: Text(d.label),
                    selected: _duration == d,
                    onSelected: (_) => setState(() => _duration = d),
                  ),
              ],
            ),
            if (widget.gateway)
              warning(
                'Achtung: Das ist ein Gateway. Damit verstummt auch die ganze '
                'Funkseite dahinter.',
              ),
            if (!widget.fixedId)
              warning(
                'Diese Station nutzt ein älteres Programm ohne feste ID. '
                'Gesperrt wird das Rufzeichen, also jeder, der es benutzt. '
                'Ihr eigenes Programm beachtet die Sperre nicht, aber alle '
                'aktuellen Programme blenden sie aus.',
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Abbrechen'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: CbColors.accentRed),
          onPressed: () => Navigator.pop(context, _duration),
          child: Text(ban ? 'Sperren' : 'Mikro sperren'),
        ),
      ],
    );
  }
}
