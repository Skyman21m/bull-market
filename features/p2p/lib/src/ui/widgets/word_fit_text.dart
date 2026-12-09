import 'package:flutter/widgets.dart';

/// A text that wraps at word boundaries only: when its longest word is wider than the room it has, as at three times the text size on a phone of 320 points, its text scale is lowered just enough for that word to fit, rather than breaking the word letter by letter.
///
/// A word is what lies between breaking spaces (space, tab, line feed): a group joined by a non-breaking space (U+00A0, U+202F: an amount's groups, a word and its guillemets), or by a space before closing punctuation (« Peer: ...waiting »), is one word, measured whole, since the line cannot break inside it.
/// The scale is never lowered under the text's own size (a scale of 1, or the user's when smaller): the shrink only takes back part of an enlargement, so that one long word never makes the whole paragraph smaller than it is for someone who did not enlarge the text. A word too wide even at that size (an onion address) breaks as any text does, and is left out of the measure: it does not make the other words smaller.
class WordFitText extends StatelessWidget {
  /// The spaces a line may break at: not `\s`, which in Dart holds the non-breaking spaces too; nor a space before `. , ; : ! ? ) ]`, which the line breaker never breaks before even after spaces (rule LB13 of Unicode's line breaking), so that « Peer: ...waiting » is one word, as the line breaker sees it. The line breaker does break at a space before « … » or « } », so that space stays a break here too. Not followed: a space before « » » or after « « » (ordinary spaces), and « / » or « ( » followed by a space, which the line breaker keeps with their neighbour: such a group is measured in two pieces (review of #388).
  static final _breakingSpaces = RegExp(r'[ \t\n]+(?![.,;:!?)\]])');

  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  /// What a screen reader says in place of [text], as [Text.semanticsLabel].
  final String? semanticsLabel;

  const WordFitText(
    this.text, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
    this.semanticsLabel,
  });

  /// How [text] in [style] is laid out in [maxWidth] as a [WordFitText] lays it out there: its size and its number of lines, the scale lowered as [build] lowers it. For a widget that must hold the room of another text than the one it shows (« Show details » and « Hide details », `DetailToggle`).
  static ({Size size, int lines}) measure(
    BuildContext context,
    String text, {
    TextStyle? style,
    TextAlign textAlign = TextAlign.start,
    required double maxWidth,
  }) {
    final defaults = DefaultTextStyle.of(context);
    final direction = Directionality.of(context);
    final merged = _drawn(context, style);
    final painter = TextPainter(
      text: TextSpan(text: text, style: merged),
      textAlign: textAlign,
      textDirection: direction,
      textScaler: _fitted(
        text,
        merged,
        MediaQuery.textScalerOf(context),
        direction,
        maxWidth,
      ),
      maxLines: defaults.maxLines,
      locale: Localizations.maybeLocaleOf(context),
      textWidthBasis: defaults.textWidthBasis,
      textHeightBehavior:
          defaults.textHeightBehavior ??
          DefaultTextHeightBehavior.maybeOf(context),
    )..layout(maxWidth: maxWidth);
    final measured = (
      size: painter.size,
      lines: painter.computeLineMetrics().length,
    );
    painter.dispose();
    return measured;
  }

  /// [style] as [Text] draws it in [context]: over the default text style, in bold when the user asked the system for bold text ([MediaQuery.boldTextOf]), so that a word is measured as wide as it is drawn (follow-ups of #270).
  static TextStyle _drawn(BuildContext context, TextStyle? style) {
    final merged = DefaultTextStyle.of(context).style.merge(style);
    return MediaQuery.boldTextOf(context)
        ? merged.merge(const TextStyle(fontWeight: FontWeight.bold))
        : merged;
  }

  /// The scale [text] is drawn at in [maxWidth]: [scaler], or lower when its longest word is wider than [maxWidth], never under the text's own size.
  static TextScaler _fitted(
    String text,
    TextStyle merged,
    TextScaler scaler,
    TextDirection direction,
    double maxWidth,
  ) {
    if (!maxWidth.isFinite) return scaler;
    var words = [
      for (final word in text.split(_breakingSpaces))
        if (word.isNotEmpty) word,
    ];
    double widthOf(String word, TextScaler scaler) {
      final painter = TextPainter(
        text: TextSpan(text: word, style: merged),
        textDirection: direction,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    double widestAt(TextScaler scaler) {
      var widest = 0.0;
      for (final word in words) {
        final width = widthOf(word, scaler);
        if (width > widest) widest = width;
      }
      return widest;
    }

    var widest = widestAt(scaler);
    if (widest <= maxWidth) return scaler;
    final size = merged.fontSize ?? 14;
    final scale = scaler.scale(size) / size;
    final floor = scale < 1 ? scale : 1.0;
    if (scale <= floor) return TextScaler.linear(scale);
    // A word too wide even at the floor (an onion address) breaks whatever the scale: it does not make the other words smaller (review of #388).
    final atFloor = TextScaler.linear(floor);
    words = [
      for (final word in words)
        if (widthOf(word, atFloor) <= maxWidth) word,
    ];
    widest = widestAt(scaler);
    if (widest <= maxWidth) return scaler;
    var shrunk = scale;
    // A little under the room, for the rounding of glyphs at another scale; measured again, since a letter spacing does not shrink with the scale (« Pair : ...attente » in the chat's `bodySmall`), at most a few times.
    for (var i = 0; i < 4 && widest > maxWidth && shrunk > floor; i++) {
      shrunk *= maxWidth * 0.97 / widest;
      if (shrunk < floor) shrunk = floor;
      widest = widestAt(TextScaler.linear(shrunk));
    }
    return TextScaler.linear(shrunk);
  }

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final merged = _drawn(context, style);
    return LayoutBuilder(
      builder: (context, constraints) => Text(
        text,
        textAlign: textAlign,
        style: style,
        semanticsLabel: semanticsLabel,
        textScaler: _fitted(
          text,
          merged,
          scaler,
          direction,
          constraints.maxWidth,
        ),
      ),
    );
  }
}
