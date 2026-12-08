import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Each of Bull's big buttons found by [buttons] drawn whole (#357, #379): at [scale] above 1, taller than Bull's 52 points, the line of its label inside it; at 1, Bull's own 52 points, as before. Returns how many were checked.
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
    final label = tester.widget<BullButton>(button).label;
    final frame = tester.getRect(button);
    if (scale == 1) {
      expect(frame.height, moreOrLessEquals(52), reason: label);
      continue;
    }
    expect(frame.height, greaterThan(52), reason: label);
    final line = find.descendant(
      of: button,
      matching: find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText() == label,
      ),
    );
    expect(line, findsOneWidget, reason: label);
    final drawn = tester.getRect(line);
    expect(drawn.top, greaterThanOrEqualTo(frame.top - 0.01), reason: label);
    expect(
      drawn.bottom,
      lessThanOrEqualTo(frame.bottom + 0.01),
      reason: label,
    );
  }
  return found.length;
}
