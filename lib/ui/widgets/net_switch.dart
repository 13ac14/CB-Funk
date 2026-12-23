import 'package:flutter/material.dart';

import '../../services/mqtt_service.dart';
import '../theme.dart';
import 'baked_paint.dart';

/// Block "NETZ" ueber der PTT-Taste: CB 1 oder CB 2, immer genau eines.
/// Die LED zeigt den Zustand des gewaehlten Netzes: gruen = verbunden,
/// gelb = verbindet, rot = keine Verbindung.
class NetSwitch extends StatelessWidget {
  const NetSwitch({
    super.key,
    required this.network,
    required this.link,
    required this.power,
    required this.onSelect,
    this.inline = false,
    this.inlineKeyHeight = 38,
  });

  /// Tastenhoehe in der einzeiligen Form (Android)
  final double inlineKeyHeight;

  /// Android-Hochformat: "NETZ" links neben den beiden Tasten (eine Zeile)
  final bool inline;

  final FunkNet network;
  final LinkState link;
  final bool power;
  final ValueChanged<FunkNet> onSelect;

  @override
  Widget build(BuildContext context) => inline
      ? BakedPaint(
          painter: const MetalPanelPainter(),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
            child: Row(
              children: [
                const Text(
                  'NETZ',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1,
                    color: CbMetal.text,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(child: _key('CB 1', FunkNet.cb1)),
                const SizedBox(width: 8),
                Expanded(child: _key('CB 2', FunkNet.cb2)),
              ],
            ),
          ),
        )
      : BakedPaint(
          painter: const MetalPanelPainter(),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(11, 8, 11, 11),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'NETZ',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1,
                    color: CbMetal.text,
                  ),
                ),
                const SizedBox(height: 7),
                Row(
                  children: [
                    Expanded(child: _key('CB 1', FunkNet.cb1)),
                    const SizedBox(width: 8),
                    Expanded(child: _key('CB 2', FunkNet.cb2)),
                  ],
                ),
              ],
            ),
          ),
        );

  Widget _led(Color? led) => Container(
    width: 8,
    height: 8,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      color: led ?? const Color(0xFF15181A),
      border: Border.all(color: const Color(0xFF0B0D0F)),
      boxShadow: led == null
          ? null
          : [
              BoxShadow(
                color: led.withValues(alpha: 0.75),
                blurRadius: 6,
                spreadRadius: 0.5,
              ),
            ],
    ),
  );

  Widget _key(String label, FunkNet net) {
    final active = net == network;
    final led = !active || !power
        ? null
        : switch (link) {
            LinkState.online => CbMetal.green,
            LinkState.connecting => const Color(0xFFFFC34D),
            LinkState.offline => const Color(0xFFFF5849),
          };
    return Semantics(
      button: true,
      selected: active,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey('net-${net.name}'),
          borderRadius: BorderRadius.circular(8),
          onTap: () => onSelect(net),
          child: Ink(
            height: inline ? inlineKeyHeight : 46,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0xFF474B4F),
                  Color(0xFF34383B),
                  Color(0xFF25282A),
                ],
              ),
              border: Border.all(
                color: active ? CbMetal.goldBright : CbMetal.gold,
                width: 1.4,
              ),
              boxShadow: [
                const BoxShadow(
                  color: Color(0xCC0E1011),
                  spreadRadius: 1.6,
                  offset: Offset(0, 1),
                  blurRadius: 1,
                ),
                if (active)
                  const BoxShadow(
                    color: Color(0x8CFFC766),
                    blurRadius: 9,
                    spreadRadius: 0.5,
                  ),
              ],
            ),
            child: inline
                // Android-Hochformat: LED links neben der Beschriftung
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _led(led),
                      const SizedBox(width: 8),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.8,
                              color: active
                                  ? CbMetal.goldBright
                                  : CbMetal.cream,
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                : Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: led ?? const Color(0xFF15181A),
                          border: Border.all(color: const Color(0xFF0B0D0F)),
                          boxShadow: led == null
                              ? null
                              : [
                                  BoxShadow(
                                    color: led.withValues(alpha: 0.75),
                                    blurRadius: 6,
                                    spreadRadius: 0.5,
                                  ),
                                ],
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.5,
                          color: active ? CbMetal.goldBright : CbMetal.cream,
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
