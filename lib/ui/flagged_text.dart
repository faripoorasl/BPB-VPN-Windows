import 'package:flutter/material.dart';

/// The bundled flags-only emoji font (see pubspec.yaml). Windows ships no flag
/// glyphs in any of its system fonts, so 🇩🇪 would otherwise draw as "DE".
const flagFontFamily = 'Noto Color Emoji Flags';

/// True when [text] starts with a flag emoji (a pair of regional indicators).
bool startsWithFlag(String text) {
  if (text.isEmpty) return false;
  final first = text.runes.first;
  return first >= 0x1F1E6 && first <= 0x1F1FF;
}

/// Text whose leading flag emoji draws with the bundled flag font (the rest keeps
/// the inherited style). Without a leading flag this is just a [Text].
class FlaggedText extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow overflow;

  const FlaggedText(
    this.text, {
    super.key,
    this.style,
    this.maxLines = 1,
    this.overflow = TextOverflow.ellipsis,
  });

  @override
  Widget build(BuildContext context) {
    if (!startsWithFlag(text)) {
      return Text(text, style: style, maxLines: maxLines, overflow: overflow);
    }
    final flag = String.fromCharCodes(text.runes.take(2));
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          TextSpan(
            text: flag,
            style: const TextStyle(fontFamily: flagFontFamily),
          ),
          TextSpan(text: text.substring(flag.length)),
        ],
      ),
      maxLines: maxLines,
      overflow: overflow,
    );
  }
}
