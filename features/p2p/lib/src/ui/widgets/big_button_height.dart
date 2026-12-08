import 'package:flutter/material.dart';

/// The height to give a `BullButton.big` of [label] so that its line is drawn whole: `null`, the button's own 52 points, while the line fits there; taller with a large text.
///
/// `BullButton` is Bull's (copied into `bull_ui`): its label stays on one line in its theme's `headlineLarge`, in a fixed height of 52 points less 12 above and 12 below; with a large text the label is shrunk down to 12 points to fit there, then cut at the bottom (« Réessayer » at three times the text size, #357). Its own `height` takes the button's place in its own layout, the label centred in it: given only when the label needs it, so that nothing moves at the usual sizes.
double? bigButtonHeight(BuildContext context, String label) {
  const height = 52.0;
  const padding = 12.0;
  final defaults = DefaultTextStyle.of(context);
  var style = defaults.style.merge(Theme.of(context).textTheme.headlineLarge);
  if (MediaQuery.boldTextOf(context)) {
    style = style.merge(const TextStyle(fontWeight: FontWeight.bold));
  }
  final painter = TextPainter(
    text: TextSpan(text: label, style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
    locale: Localizations.maybeLocaleOf(context),
    textHeightBehavior:
        defaults.textHeightBehavior ??
        DefaultTextHeightBehavior.maybeOf(context),
  )..layout();
  final needed = painter.height + 2 * padding;
  painter.dispose();
  return needed > height ? needed : null;
}
