import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// What lies between breaking spaces (space, tab, line feed): a group joined by a non-breaking space (an amount's groups) is one word.
final _word = RegExp(r'[^ \t\n]+');

/// The characters a line may break after inside a word, as the app's line breaker does: a hyphen, a slash, an ellipsis « … » (« Pair : … / attente »), a zero-width space. Not a full stop: the line breaker never breaks after it before a letter (« ... / waiting » is a word broken by force), so such a break is one (review of #388).
const _breaksAfter = {'-', '/', '…', '​'};

/// Every word of the paragraphs found by [paragraphs] (every text shown when `null`) broken in its middle, between two letters, as « word » of « text »: « Coordin / ator » at three times the text size on a phone of 320 points (#388). Read from each paragraph's own layout; a break after a hyphen, a slash or an ellipsis « … » is not one.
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
      double? top(int offset) {
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: offset, extentOffset: offset + 1),
        );
        return boxes.isEmpty ? null : boxes.first.top;
      }

      var previous = top(word.start);
      var cut = false;
      for (var i = word.start + 1; i < word.end && !cut; i++) {
        final here = top(i);
        if (here == null) continue;
        if (previous != null &&
            (here - previous).abs() > 1 &&
            !_breaksAfter.contains(text[i - 1])) {
          cut = true;
        }
        previous = here;
      }
      if (!cut) continue;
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

/// Every rate's unit (« USD/BTC », « EUR/BTC ») of the paragraphs found by [paragraphs] (every text shown when `null`) drawn on two lines, cut after its slash, as « USD/ » then « BTC » at three times the text size on a phone of 320 points (#270): the line breaker may break after a slash, which [wordsBroken] lets pass.
List<String> rateUnitsCut(WidgetTester tester, {Finder? paragraphs}) {
  final cut = <String>[];
  final unit = RegExp(r'[A-Z]{3}/\u2060?BTC');
  for (final element in (paragraphs ?? find.byType(RichText)).evaluate()) {
    final paragraph = element.renderObject;
    if (paragraph is! RenderParagraph || !paragraph.hasSize) continue;
    final text = paragraph.text.toPlainText();
    for (final match in unit.allMatches(text)) {
      double? top(int offset) {
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: offset, extentOffset: offset + 1),
        );
        return boxes.isEmpty ? null : boxes.first.top;
      }

      final first = top(match.start);
      final last = top(match.end - 1);
      if (first != null && last != null && (first - last).abs() > 1) {
        cut.add('« ${match[0]} » of « $text »');
      }
    }
  }
  return cut;
}
