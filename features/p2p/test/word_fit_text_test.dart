import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/widgets/word_fit_text.dart';

/// [WordFitText]: its text scale lowered just enough for its longest word to fit, a word being what lies between breaking spaces, and never under the text's own size (second pass of the review of #145). The test font draws each glyph as a square of the text's size.
void main() {
  Future<double> scaleOf(
    WidgetTester tester,
    String text, {
    required double width,
    required double scale,
  }) async {
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: width,
              child: WordFitText(text, style: const TextStyle(fontSize: 10)),
            ),
          ),
        ),
      ),
    );
    return tester.widget<Text>(find.byType(Text)).textScaler!.scale(10) / 10;
  }

  testWidgets('a text whose words fit keeps the user\'s scale', (tester) async {
    expect(await scaleOf(tester, 'ab cd ef', width: 100, scale: 3), 3);
  });

  testWidgets(
    'a space before closing punctuation joins a group too, as the line breaker does not break there: « Peer: ...waiting » is one word (#388)',
    (tester) async {
      // « Peer: ...waiting » is 16 glyphs, 480 wide at ×3, in a room of 200: its pieces, « Peer: » and « ...waiting », would fit at ×2.
      final scale = await scaleOf(
        tester,
        'Peer: ...waiting',
        width: 200,
        scale: 3,
      );
      expect(scale * 10 * 16, lessThanOrEqualTo(200));
      // Before a letter, the space breaks: each word is measured alone.
      expect(
        await scaleOf(tester, 'Peer: waiting', width: 200, scale: 3),
        closeTo(200 * 0.97 / 70, 0.01),
      );
      // Before « … », the line breaker breaks at the space: « …waiting », 8 glyphs, is measured alone (review of #388).
      expect(
        await scaleOf(tester, 'Peer: \u2026waiting', width: 200, scale: 3),
        closeTo(200 * 0.97 / 80, 0.01),
      );
    },
  );

  testWidgets(
    'a group joined by non-breaking spaces is one word: the scale is lowered for the whole group, not its pieces',
    (tester) async {
      // « 1 234 567,1234 », about 400 wide at ×3, in a room of 200.
      final scale = await scaleOf(
        tester,
        'de 1\u202f234\u202f567,1234 EUR',
        width: 200,
        scale: 3,
      );
      final group = TextPainter(
        text: const TextSpan(
          text: '1\u202f234\u202f567,1234',
          style: TextStyle(fontSize: 10),
        ),
        textDirection: TextDirection.ltr,
        textScaler: TextScaler.linear(scale),
        maxLines: 1,
      )..layout();
      expect(group.width, lessThanOrEqualTo(200));
      group.dispose();
      expect(scale, greaterThan(1));
      // The same with U+00A0, whose pieces alone (« 1 », « 234 ») would fit at ×3.
      expect(
        await scaleOf(
          tester,
          'de 1\u00a0234\u00a0567 EUR',
          width: 200,
          scale: 3,
        ),
        lessThan(3),
      );
    },
  );

  testWidgets(
    'never under the text\'s own size: a word that fits only at that size keeps a scale of 1, or the user\'s when smaller',
    (tester) async {
      // 10 glyphs: 100 wide at ×1, in a room of 100; one proportional step from ×3 would land at 0.97.
      final word = 'x' * 10;
      expect(await scaleOf(tester, word, width: 100, scale: 3), 1);
      // 30 glyphs: 300 wide at ×1, in a room of 100, at a scale already under 1.
      expect(await scaleOf(tester, 'x' * 30, width: 100, scale: 0.8), 0.8);
    },
  );

  testWidgets(
    'a word too wide even at the text\'s own size (an onion address) breaks and is left out of the measure: the other words keep the user\'s scale, or shrink for themselves only (review of #388)',
    (tester) async {
      // 30 glyphs: 300 wide at ×1, in a room of 100: it breaks whatever the scale.
      final long = 'x' * 30;
      expect(await scaleOf(tester, long, width: 100, scale: 3), 3);
      // « ab » and « cd », 60 wide each at ×3: they fit.
      expect(await scaleOf(tester, '$long ab cd', width: 100, scale: 3), 3);
      // « abcdef », 180 wide at ×3: lowered for it alone, not down to 1 for the long word.
      expect(
        await scaleOf(tester, '$long abcdef', width: 100, scale: 3),
        closeTo(100 * 0.97 / 60, 0.01),
      );
      // At ×1 nothing changes: the user's scale.
      expect(await scaleOf(tester, '$long abcdef', width: 100, scale: 1), 1);
    },
  );

  testWidgets(
    'the accessibility bold text is measured as `Text` draws it: a word that fits in regular but not in bold is drawn smaller, on one line, and `measure` gives the size drawn (follow-ups of #270)',
    (tester) async {
      // The app's font under a family of this test's own: its bold is drawn a little wider than its regular (about 1 %), where the tests' font draws both alike.
      final bytes = File('../../assets/fonts/GolosText.ttf').readAsBytesSync();
      await (FontLoader(
        'WordFitBold',
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      const style = TextStyle(fontFamily: 'WordFitBold', fontSize: 10);
      const word = 'Wmwmwmwmwm';
      double widthOf(FontWeight weight) {
        final painter = TextPainter(
          text: TextSpan(
            text: word,
            style: style.copyWith(fontWeight: weight),
          ),
          textDirection: TextDirection.ltr,
          textScaler: const TextScaler.linear(3),
          maxLines: 1,
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      final regular = widthOf(FontWeight.normal);
      final bold = widthOf(FontWeight.bold);
      expect(bold, greaterThan(regular + 1));
      final room = (regular + bold) / 2;
      late BuildContext inside;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            textScaler: TextScaler.linear(3),
            boldText: true,
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: room,
                // Loose, as `DetailToggle` lays out its label: the paragraph as wide as its text.
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Builder(
                    builder: (context) {
                      inside = context;
                      return const WordFitText(word, style: style);
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byType(RichText),
      );
      expect(paragraph.textScaler.scale(10) / 10, lessThan(3));
      final measured = WordFitText.measure(
        inside,
        word,
        style: style,
        maxWidth: room,
      );
      expect(measured.lines, 1);
      expect(measured.size, paragraph.size);
      // Without the bold text, the user's scale: the word fits.
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(3)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: room,
                child: const WordFitText(word, style: style),
              ),
            ),
          ),
        ),
      );
      expect(
        tester
                .renderObject<RenderParagraph>(find.byType(RichText))
                .textScaler
                .scale(10) /
            10,
        3,
      );
    },
  );
}
