import 'package:robosats/robosats.dart' show displayText;

/// What a text a coordinator or a maker chose shows on screen, as `CoordinatorText` draws it: the one rule the screens show such a text by and the take compares it by (#323), so that two texts that read the same are never a change and two that read otherwise always are.
///
/// It is cleaned by the rule of the package, `displayText`, then cleared of the default ignorable code points and of the interlinear annotation characters, which are drawn as nothing. Nothing is bounded here.
abstract final class ShownText {
  /// What prose keeps of the default ignorable code points: the zero width non-joiner and joiner, which Persian, the Indic scripts and emoji sequences need, and the variation selectors 15 and 16, which choose the text or emoji form of a symbol.
  static const _keptInProse = {0x200C, 0x200D, 0xFE0E, 0xFE0F};

  /// What prose may hold and still leave no ink (#323): the spaces that draw nothing (tab to carriage return, space, next line, no-break space, the spaces U+2000 to U+200A, the line and paragraph separators, the narrow no-break space, the medium mathematical space, the ideographic space), the Braille blank, drawn as a space, and what [_keptInProse] keeps, drawn as nothing on its own. Never the Ogham space mark U+1680, which `String.trim` takes for a space but its script draws as a stroke (security review of PR 329, R5).
  static const _blank = {
    0x09,
    0x0A,
    0x0B,
    0x0C,
    0x0D,
    0x20,
    0x85,
    0xA0,
    0x2000,
    0x2001,
    0x2002,
    0x2003,
    0x2004,
    0x2005,
    0x2006,
    0x2007,
    0x2008,
    0x2009,
    0x200A,
    0x2028,
    0x2029,
    0x202F,
    0x205F,
    0x3000,
    0x2800,
    ..._keptInProse,
  };

  /// The code points a text renders as nothing (Unicode `Default_Ignorable_Code_Point`): soft hyphen, zero width space, word joiner, byte order mark, variation selectors, Hangul fillers, tag characters…
  static final RegExp _ignorable = RegExp(
    r'\p{Default_Ignorable_Code_Point}',
    unicode: true,
  );

  /// [text] as prose shows it: the package rule removes the control characters, the bidirectional controls and the unpaired surrogates, and turns line breaks into spaces; every default ignorable code point is removed too, except the joiners that some scripts and emoji need and the two variation selectors that keep an emoji in its form, and so are the interlinear annotation characters (U+FFF9 to U+FFFB), which Unicode leaves out of that set although they are drawn as nothing.
  static String prose(String text) => _clean(text, inProse: true);

  /// [text] cleaned as [prose], with no default ignorable code point at all: what a value offered for copy is checked on.
  static String strict(String text) => _clean(text, inProse: false);

  /// Whether [text], shown as [prose], leaves no ink: only the spaces that draw nothing, the Braille blank, joiners and variation selectors once what is drawn as nothing is gone ([_blank], #323). A maker's description so made is nothing to read.
  static bool showsNothing(String text) =>
      prose(text).runes.every(_blank.contains);

  /// [text] as prose shows it, `null` when it is `null` or draws nothing ([showsNothing]): what the take compares of a maker's description between two reads (#323).
  static String? shownOrNone(String? text) => switch (text) {
    final words? when !showsNothing(words) => prose(words),
    _ => null,
  };

  static String _clean(String text, {required bool inProse}) {
    final shown = StringBuffer();
    for (final rune in displayText(text).runes) {
      if (inProse && _keptInProse.contains(rune)) {
        shown.writeCharCode(rune);
        continue;
      }
      if (rune >= 0xFFF9 && rune <= 0xFFFB) continue;
      final character = String.fromCharCode(rune);
      if (_ignorable.hasMatch(character)) continue;
      shown.write(character);
    }
    return shown.toString();
  }
}
