import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// A run of letters a line may not break inside: what lies between breaking spaces (space, tab, line feed), a hyphen or a slash, where the app's line breaker breaks a line too. A group joined by a non-breaking space (an amount's groups) is one word.
final _word = RegExp(r'[^ \t\n\-/​]+');

/// Every word of the paragraphs found by [paragraphs] (every text shown when `null`) drawn on more lines than one, as « word » of « text »: a word broken in its middle, as « Coordin / ator » at three times the text size on a phone of 320 points (#388). Read from each paragraph's own layout.
///
/// With [fittingOnly], a word wider than its paragraph's room even at the usual text size (an onion address, a public key) is left out: nothing can draw it on one line, and `WordFitText` lets it break.
List<String> wordsBroken(
  WidgetTester tester, {
  Finder? paragraphs,
  bool fittingOnly = false,
}) {
  final broken = <String>[];
  for (final element in (paragraphs ?? find.byType(RichText)).evaluate()) {
    final paragraph = element.renderObject;
    if (paragraph is! RenderParagraph || !paragraph.hasSize) continue;
    final text = paragraph.text.toPlainText();
    for (final word in _word.allMatches(text)) {
      final tops = [
        for (final box in paragraph.getBoxesForSelection(
          TextSelection(baseOffset: word.start, extentOffset: word.end),
        ))
          box.top,
      ]..sort();
      var lines = tops.isEmpty ? 0 : 1;
      for (var i = 1; i < tops.length; i++) {
        if (tops[i] - tops[i - 1] > 1) lines++;
      }
      if (lines < 2) continue;
      if (fittingOnly && !_fits(paragraph, word)) continue;
      broken.add('« ${word[0]} » of « $text »');
    }
  }
  return broken;
}

/// Whether [word] of [paragraph], in the style of its span, fits the paragraph's room on one line at the usual text size.
bool _fits(RenderParagraph paragraph, Match word) {
  final span = paragraph.text.getSpanForPosition(
    TextPosition(offset: word.start),
  );
  final style = span is TextSpan
      ? paragraph.text.style?.merge(span.style) ?? span.style
      : paragraph.text.style;
  final painter = TextPainter(
    text: TextSpan(text: word[0], style: style),
    textDirection: paragraph.textDirection,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width <= paragraph.constraints.maxWidth;
}
