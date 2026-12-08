import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';

import 'big_button_height.dart';
import 'word_fit_text.dart';

/// Bull's big button whose label wraps onto several lines rather than ending with « … » (#381), for the feature's dialogs, the wait for Tor, the robot panel and the found order.
///
/// `BullButton` keeps its label on one line: too wide, the label is drawn smaller, down to 12 points times the text scale, then cut with « … » (« I have a Garage Key » at three times the text size on a phone of 320 points). While Bull's button would not cut it (the label's line at Bull's smallest size measured in the room Bull leaves it, beside the icon and inside the border), as at every usual text size, this is `BullButton.big` itself, unchanged, taller only when the label's line needs it (`bigButtonHeight`, #379). When it would, this draws the same button, the same colours, border, icon, tooltip and dimming, with the label at its size, wrapped at word boundaries (`WordFitText`), centred, 16 points from the sides, and the button as tall as its lines. `BullButton` is Bull's and stays untouched; `TradeButton`, which wraps too, is not Bull's tree (spacing, screen reader), so the two drawings of one button would differ.
class BigButton extends StatelessWidget {
  final String label;
  final VoidCallback onPressed;
  final Color bgColor;
  final Color textColor;
  final IconData? iconData;
  final bool iconFirst;
  final bool outlined;
  final Color? borderColor;
  final bool disabled;

  const BigButton({
    super.key,
    required this.label,
    required this.onPressed,
    required this.bgColor,
    required this.textColor,
    this.iconData,
    this.iconFirst = false,
    this.outlined = false,
    this.borderColor,
    this.disabled = false,
  });

  /// `BullButton`'s icon and the gap beside it.
  static const _iconSize = 20.0;
  static const _iconGap = 10.0;

  /// `BullButton`'s border, as it draws it: its `Container` pads the label by the border's width, one point on each side of an outlined button.
  BoxBorder? get _border =>
      outlined ? Border.all(color: borderColor ?? textColor) : null;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final withIcon = iconData != null && label.isNotEmpty;
      // The label's room in Bull's button: its width less the icon and its gap, and less the border (#381).
      final room =
          constraints.maxWidth -
          (withIcon ? _iconSize + _iconGap : 0) -
          (_border?.dimensions.horizontal ?? 0);
      if (!bigButtonLabelCut(context, label, room)) {
        return BullButton.big(
          label: label,
          height: bigButtonHeight(context, label),
          onPressed: onPressed,
          bgColor: bgColor,
          textColor: textColor,
          iconData: iconData,
          iconFirst: iconFirst,
          outlined: outlined,
          borderColor: borderColor,
          disabled: disabled,
        );
      }
      return _wrapped(context);
    },
  );

  /// `BullButton.big`'s tree, the label wrapped.
  Widget _wrapped(BuildContext context) {
    final radius = BorderRadius.circular(BullRadius.xxs);
    final image = Icon(iconData, size: _iconSize, color: textColor);
    final text = Flexible(
      child: WordFitText(
        label,
        style: Theme.of(
          context,
        ).textTheme.headlineLarge?.copyWith(color: textColor),
        textAlign: TextAlign.center,
      ),
    );
    final button = AnimatedOpacity(
      duration: const Duration(milliseconds: 200),
      opacity: disabled ? 0.5 : 1,
      child: IgnorePointer(
        ignoring: disabled,
        child: InkWell(
          onTap: disabled ? null : onPressed,
          borderRadius: radius,
          child: Container(
            constraints: const BoxConstraints(minHeight: 52),
            padding: const EdgeInsets.symmetric(
              horizontal: BullSpacing.md,
              vertical: BullSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: bgColor,
              border: _border,
              borderRadius: radius,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (iconData == null)
                  text
                else if (iconFirst) ...[
                  image,
                  const Gap(_iconGap),
                  text,
                ] else ...[
                  text,
                  const Gap(_iconGap),
                  image,
                ],
              ],
            ),
          ),
        ),
      ),
    );
    // As `BullButton`: the label in a tooltip, when there is an overlay to show it.
    if (Overlay.maybeOf(context) == null) return button;
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 500),
      child: button,
    );
  }
}
