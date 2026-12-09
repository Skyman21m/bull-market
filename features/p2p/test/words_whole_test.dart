import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/words_whole.dart';

/// `wordsBroken`, the detector of the tests of #388: a word broken by force between two letters is one, also just after a full stop, where the line breaker never breaks of itself; a break after a hyphen is not one (review of #388). The test font draws each glyph as a square of the text's size.
void main() {
  Future<void> show(WidgetTester tester, String text) => tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(
          // Three glyphs of 10.
          width: 35,
          child: Text(text, style: const TextStyle(fontSize: 10)),
        ),
      ),
    ),
  );

  testWidgets('a word broken just after a full stop is broken', (tester) async {
    // « ...wa » has no break: the line breaks it by force after « ... ».
    await show(tester, '...wa');
    expect(wordsBroken(tester), ['« ...wa » of « ...wa »']);
  });

  testWidgets('a word broken after its hyphen is not', (tester) async {
    await show(tester, 'ab-cd');
    expect(wordsBroken(tester), isEmpty);
  });
}
