import 'package:flutter/material.dart';
import '../theme.dart';

class RadioKey extends StatelessWidget {
  const RadioKey({
    super.key,
    required this.label,
    required this.onTap,
    this.active = false,
    this.textColor,
    this.height = 46,
    this.fontSize = 14,
    this.warmStyle = false,
    this.raisedStyle = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;
  final Color? textColor;
  final double height;
  final double fontSize;
  final bool warmStyle;
  final bool raisedStyle;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(raisedStyle ? 8 : 12),
        onTap: onTap,
        child: Ink(
          height: height,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(raisedStyle ? 8 : 12),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: raisedStyle
                  ? const [
                      Color(0xFF474B4F),
                      Color(0xFF34383B),
                      Color(0xFF25282A),
                    ]
                  : warmStyle
                  ? const [Color(0xFF8A4B2C), Color(0xFF492315)]
                  : const [CbColors.metal, CbColors.metalDark],
            ),
            border: Border.all(
              color: active
                  ? (warmStyle
                        ? const Color(0xFFFFD17F)
                        : raisedStyle
                        ? CbMetal.goldBright
                        : CbColors.displayBlue)
                  : (warmStyle
                        ? const Color(0xFFB87945)
                        : raisedStyle
                        ? CbMetal.gold
                        : Colors.black54),
              width: 1.4,
            ),
            boxShadow: raisedStyle
                ? [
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
                  ]
                : null,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            // Einzeilig; bei grosser Handyschrift lieber etwas kleiner als umbrechen
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: fontSize,
                  letterSpacing: 0.5,
                  color:
                      textColor ??
                      (active
                          ? (warmStyle
                                ? const Color(0xFFFFDC9A)
                                : raisedStyle
                                ? CbMetal.goldBright
                                : CbColors.displayBlue)
                          : (warmStyle
                                ? const Color(0xFFFFE1B4)
                                : raisedStyle
                                ? CbMetal.cream
                                : CbColors.text)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
