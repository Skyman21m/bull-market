import 'dart:io';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/widgets/big_button.dart';

/// Each of the feature's big buttons found by [buttons] (`BigButton`) drawn whole (#357, #379, #381): at [scale] above 1, its label whole inside it, from top to bottom and from side to side, never ended with « … » nor broken inside a word, Bull's own button taller than its 52 points, a wrapped label's button at least as tall; at 1, Bull's own `BullButton.big` of 52 points, as before. Returns how many were checked.
///
/// The label is the button's [RichText] that reads its label: the icon's glyph is a [RichText] too.
int expectBigButtonsWhole(
  WidgetTester tester,
  Finder buttons, {
  required double scale,
}) {
  final found = buttons.evaluate().toList();
  for (var i = 0; i < found.length; i++) {
    final button = buttons.at(i);
    final label = tester.widget<BigButton>(button).label;
    final frame = tester.getRect(button);
    if (scale == 1) {
      expect(
        find.descendant(of: button, matching: find.byType(BullButton)),
        findsOneWidget,
        reason: '$label: Bull\'s own button at the usual size',
      );
      expect(frame.height, moreOrLessEquals(52), reason: label);
      continue;
    }
    // Bull's own button grown to its label's line (#379), or the label wrapped, the button at least Bull's height (#381).
    final bulls = find
        .descendant(of: button, matching: find.byType(BullButton))
        .evaluate()
        .isNotEmpty;
    expect(
      frame.height,
      bulls ? greaterThan(52) : greaterThanOrEqualTo(52),
      reason: label,
    );
    final line = find.descendant(
      of: button,
      matching: find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText() == label,
      ),
    );
    expect(line, findsOneWidget, reason: label);
    final paragraph = tester.renderObject<RenderParagraph>(line);
    expect(
      paragraph.didExceedMaxLines,
      isFalse,
      reason: '$label: ended with « … »',
    );
    expect(
      paragraph.getMinIntrinsicHeight(paragraph.size.width),
      lessThanOrEqualTo(paragraph.size.height + 0.01),
      reason: '$label: its lines taller than the room they have',
    );
    // Its lines broken at spaces only, never inside a word: each word on one line.
    var start = 0;
    for (final word in label.split(' ')) {
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + word.length),
      );
      expect(
        {for (final box in boxes) box.top.round()},
        hasLength(lessThanOrEqualTo(1)),
        reason: '$label: « $word » broken across lines',
      );
      start += word.length + 1;
    }
    final drawn = tester.getRect(line);
    expect(drawn.top, greaterThanOrEqualTo(frame.top - 0.01), reason: label);
    expect(drawn.bottom, lessThanOrEqualTo(frame.bottom + 0.01), reason: label);
    expect(drawn.left, greaterThanOrEqualTo(frame.left - 0.01), reason: label);
    expect(drawn.right, lessThanOrEqualTo(frame.right + 0.01), reason: label);
  }
  return found.length;
}

/// Loads the app's font (`assets/fonts/GolosText.ttf`) under its own family, « Golos Text », once, leaving the tests' default font (« Roboto », every glyph a square) as it is: for a test that wants its buttons as the phone draws them ([inAppFont]) without changing the font of the tests that follow it in its file, as `loadAppFont` does.
Future<void> loadAppFontFamily() async {
  if (_appFontFamilyLoaded) return;
  _appFontFamilyLoaded = true;
  final bytes = File('../../assets/fonts/GolosText.ttf').readAsBytesSync();
  final loader = FontLoader(_appFontFamily)
    ..addFont(Future.value(ByteData.sublistView(bytes)));
  await loader.load();
}

var _appFontFamilyLoaded = false;

const _appFontFamily = 'Golos Text';

/// [theme] with its text styles in the app's font, loaded by [loadAppFontFamily].
ThemeData inAppFont(ThemeData theme) => theme.copyWith(
  textTheme: theme.textTheme.apply(fontFamily: _appFontFamily),
);
