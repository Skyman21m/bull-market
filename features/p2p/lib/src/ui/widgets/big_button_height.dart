import 'package:flutter/material.dart';

/// The height to give a `BullButton.big` of [label] so that its line is drawn whole: `null`, the button's own 52 points, while the line fits there; taller with a large text.
///
/// `BullButton` is Bull's (copied into `bull_ui`): its label stays on one line in its theme's `headlineLarge`, in a fixed height of 52 points less 12 above and 12 below; with a large text the label is shrunk down to 12 points to fit there, then cut at the bottom (« Réessayer » at three times the text size, #357). Its own `height` takes the button's place in its own layout, the label centred in it: given only when the label needs it, so that nothing moves at the usual sizes. A label too wide for its line even at 12 points is cut with « … » whatever the height (#381): `BigButton` wraps it then, and gives this height to Bull's button otherwise.
double? bigButtonHeight(BuildContext context, String label) {
  const height = 52.0;
  const padding = 12.0;
  final painter = _labelLine(context, label)..layout();
  final needed = painter.height + 2 * padding;
  painter.dispose();
  return needed > height ? needed : null;
}

/// Whether a `BullButton.big` [width] wide ends [label] with « … » (#381).
///
/// Its label is an `AutoSizeText` of one line (`BullText`, auto_size_text 3.0.0): too wide for the button, it is drawn smaller, down to 12 points times the user's text scale, and cut with « … » only when even that line is wider than the room. So: the line of [label] at that smallest size wider than [width] (a button with an icon has 30 points less). Measured bold when the platform asks for it, as the label is drawn, which `AutoSizeText` does not measure: the more cautious of the two.
bool bigButtonLabelCut(BuildContext context, String label, double width) {
  if (!width.isFinite) return false;
  final painter = _labelLine(context, label, smallest: true)
    ..layout(maxWidth: width);
  final cut = painter.didExceedMaxLines || painter.width > width;
  painter.dispose();
  return cut;
}

/// `AutoSizeText`'s smallest size, before the user's text scale.
const _smallestFontSize = 12.0;

/// The label's line as `BullButton` draws it: its theme's `headlineLarge` over the default text style, bold when the platform asks for it, at the user's text scale, on one line; [smallest], at the size `AutoSizeText` shrinks it down to.
TextPainter _labelLine(
  BuildContext context,
  String label, {
  bool smallest = false,
}) {
  final defaults = DefaultTextStyle.of(context);
  var style = defaults.style.merge(Theme.of(context).textTheme.headlineLarge);
  if (MediaQuery.boldTextOf(context)) {
    style = style.merge(const TextStyle(fontWeight: FontWeight.bold));
  }
  var scaler = MediaQuery.textScalerOf(context);
  if (smallest) {
    final size = style.fontSize ?? 14;
    if (size > _smallestFontSize) {
      // `AutoSizeText` scales its sizes by one factor, the scale of the label's own size; a scale that enlarges small sizes more (Android's) gives the smaller size more: the larger of the two, so that a label is never kept on a line that would be cut.
      final factor = scaler.scale(size) / size;
      final scaled = scaler.scale(_smallestFontSize);
      final linear = _smallestFontSize * factor;
      style = style.copyWith(fontSize: _smallestFontSize);
      scaler = TextScaler.linear(
        (scaled > linear ? scaled : linear) / _smallestFontSize,
      );
    }
  }
  return TextPainter(
    text: TextSpan(text: label, style: style),
    textDirection: Directionality.of(context),
    textScaler: scaler,
    maxLines: 1,
    locale: Localizations.maybeLocaleOf(context),
    textHeightBehavior:
        defaults.textHeightBehavior ??
        DefaultTextHeightBehavior.maybeOf(context),
  );
}
