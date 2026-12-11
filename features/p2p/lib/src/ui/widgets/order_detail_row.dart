import 'dart:math' show max, min;

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:robosats/robosats.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/robot_avatar_port.dart';
import '../../presentation/coordinator_text.dart';
import '../../presentation/p2p_formats.dart';
import 'coordinator_avatar.dart';
import 'robot_avatar.dart';
import 'word_fit_text.dart';

/// The coordinator that hosts an order, and the number of the order on it, as the official client's order details open (`components/OrderDetails/index.tsx:300-328`); a tap does [onTap].
///
/// When a word of the name does not fit beside the avatar and the number, at a large text on a narrow phone, the number goes under the name rather than the word being broken in its middle (#357); only when the word then fits beside the avatar alone, since a word wider than that breaks either way (#379).
class OrderHostRow extends StatelessWidget {
  static const double _avatarSize = 44;

  final Coordinator coordinator;
  final int orderId;
  final VoidCallback? onTap;

  const OrderHostRow({
    super.key,
    required this.coordinator,
    required this.orderId,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final name = CoordinatorText.of(
      coordinator.longAlias,
      maxCodePoints: CoordinatorText.name,
    );
    final nameStyle = text.headlineLarge?.copyWith(color: colors.text);
    final hostStyle = text.labelMedium?.copyWith(color: colors.textMuted);
    final number = '# $orderId';
    final numberStyle = text.headlineMedium?.copyWith(
      color: colors.textMuted,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final row = LayoutBuilder(
      builder: (context, box) {
        final names = Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: nameStyle),
              Text(l10n.p2pOrderHost, style: hostStyle),
            ],
          ),
        );
        Widget numberIn(double maxWidth) => ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Semantics(
              label: l10n.p2pOrderId,
              child: Text(number, style: numberStyle),
            ),
          ),
        );
        // The width the number takes beside the name: its own, at most 40 % of the row.
        final numberWidth = min(
          _TextWidths.of(context, number, numberStyle).whole,
          box.maxWidth * 0.4,
        );
        final room = box.maxWidth - _avatarSize - BullSpacing.sm - numberWidth;
        final widest = max(
          _TextWidths.of(context, name, nameStyle).widestWord,
          _TextWidths.of(context, l10n.p2pOrderHost, hostStyle).widestWord,
        );
        // The width the name has beside the avatar alone, the number under it.
        final whole = box.maxWidth - _avatarSize - BullSpacing.sm;
        if (widest > room && widest <= whole) {
          // A word of the name or of « Order host » wider than the room the number leaves it, as « Temple » on a phone of 320 points with the text three times as large (#357): the number goes under them, on the side it stands, and the name takes the row's width beside the avatar. A word wider than that breaks either way, and its row stays as it was, as the rows of the details do (#379).
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                children: [
                  CoordinatorAvatar(
                    coordinator: coordinator,
                    size: _avatarSize,
                  ),
                  const Gap(BullSpacing.sm),
                  names,
                ],
              ),
              numberIn(box.maxWidth),
            ],
          );
        }
        return Row(
          children: [
            CoordinatorAvatar(coordinator: coordinator, size: _avatarSize),
            const Gap(BullSpacing.sm),
            names,
            // At most 40 % of the row, shrunk rather than overflowing on a narrow phone with a large text, where the avatar and the number left the name no width (seen with the sheet of a found order, #354; the trade screen too); at its natural size whenever it fits, as before.
            numberIn(box.maxWidth * 0.4),
          ],
        );
      },
    );
    final onTap = this.onTap;
    if (onTap == null) return row;
    return InkWell(onTap: onTap, child: row);
  }
}

/// One row of the order details: label and value share the width equally, so that a long label wraps on two lines at most.
///
/// When a word of the label or of the value is wider than its half, at a large text on a narrow phone, the label goes over the value, each on the whole width, rather than the word being broken in its middle (#357). A word wider than the whole width (a Bitcoin address) breaks either way, as any text does: for it alone the row is not stacked, and stays as it was.
///
/// With [warning], the row shows the orange warning of the official client and opens it when tapped.
///
/// With [map], the row shows the official client's map button before it, under the tooltip « F2F location », which opens the map of the order's place (`components/OrderDetails/index.tsx:409-421`, #262).
///
/// With [changed], its value differs from the read the user saw before (#119): the label and the value take the warning colour, the value bold, and a screen reader hears « New value: … ». The label marks a changed row apart from an expiry near its end, whose value only is coloured, as in the official client.
class OrderDetailRow extends StatelessWidget {
  static const double _warningSize = 20;

  /// The side of the map button, the tap target the platform asks.
  static const double _mapSize = kMinInteractiveDimension;

  final String label;
  final String value;
  final Color? color;
  final bool bold;
  final VoidCallback? warning;
  final VoidCallback? map;
  final bool changed;

  const OrderDetailRow(
    this.label,
    this.value, {
    super.key,
    this.color,
    this.bold = false,
    this.warning,
    this.map,
    this.changed = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final warning = this.warning;
    final map = this.map;
    final labelStyle = text.bodyMedium?.copyWith(
      color: changed ? colors.warning : colors.textMuted,
    );
    final valueStyle = text.bodyLarge?.copyWith(
      color: color ?? (changed ? colors.warning : colors.text),
      fontWeight: bold || changed ? FontWeight.w700 : null,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    Widget valueText(TextAlign align) => Text(
      value,
      semanticsLabel: changed ? l10n.p2pOrderNewValue(value) : null,
      textAlign: align,
      style: valueStyle,
    );
    final icon = [
      if (map != null) ...[
        const Gap(BullSpacing.xs),
        SizedBox.square(
          dimension: _mapSize,
          child: IconButton(
            tooltip: l10n.p2pTradeMeetingPoint,
            onPressed: map,
            padding: EdgeInsets.zero,
            color: colors.text,
            icon: const Icon(Icons.map),
          ),
        ),
      ],
      if (warning != null) ...[
        const Gap(BullSpacing.xs),
        Tooltip(
          message: l10n.p2pReversibleTitle,
          child: Icon(
            Icons.warning_amber_rounded,
            size: _warningSize,
            color: colors.warning,
          ),
        ),
      ],
    ];
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: BullSpacing.xxs),
      child: LayoutBuilder(
        builder: (context, box) {
          final iconWidth =
              (warning == null ? 0.0 : BullSpacing.xs + _warningSize) +
              (map == null ? 0.0 : BullSpacing.xs + _mapSize);
          // Each of the two columns: half of what the gap, the map button and the warning leave.
          final column = (box.maxWidth - BullSpacing.sm - iconWidth) / 2;
          final labelWord = _TextWidths.of(
            context,
            label,
            labelStyle,
          ).widestWord;
          final valueWord = _TextWidths.of(
            context,
            value,
            valueStyle,
          ).widestWord;
          // Stacked only where it keeps whole a word that its half breaks: a word wider than the whole row, as a Bitcoin address, breaks either way, and its row stays as it was.
          final stacked =
              (labelWord > column && labelWord <= box.maxWidth) ||
              (valueWord > column && valueWord <= box.maxWidth - iconWidth);
          if (stacked) {
            // A word of the label or of the value wider than its half of the row, as at three times the text size on a phone of 320 points (#357): the label over the value, each on the whole width, rather than a word broken in its middle.
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(label, style: labelStyle),
                const Gap(BullSpacing.xxs),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: valueText(TextAlign.start)),
                    ...icon,
                  ],
                ),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: Text(label, style: labelStyle)),
              const Gap(BullSpacing.sm),
              Expanded(child: valueText(TextAlign.end)),
              ...icon,
            ],
          );
        },
      ),
    );
    if (warning == null) return row;
    return InkWell(onTap: warning, child: row);
  }
}

/// The maker's description of an order, once the robot that takes it read the order (#119): « Order description », the title of the reference's dialog, then the maker's words under it, in a frame of their own ([MakerTextFrame], #270, Q10).
///
/// The text is the coordinator's word for the maker's: shown as plain text through [CoordinatorText], never as markup, never opened as a link and never offered for copy; nothing in it is acted on.
class OrderDescriptionRow extends StatelessWidget {
  final String description;

  /// Whether it differs from the read the user saw before: marked as the other rows, its label and words in the warning colour, its words bold, and « New value: … » for a screen reader.
  final bool changed;

  const OrderDescriptionRow(
    this.description, {
    super.key,
    this.changed = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final label = l10n.p2pOrderDescription;
    final words = CoordinatorText.of(
      description,
      maxCodePoints: CoordinatorText.paragraph,
    );
    return Semantics(
      container: true,
      label: label,
      value: changed ? l10n.p2pOrderNewValue(words) : words,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: BullSpacing.xxs),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WordFitText(
                label,
                style: text.bodyMedium?.copyWith(
                  color: changed ? colors.warning : colors.textMuted,
                ),
              ),
              const Gap(BullSpacing.xxs),
              MakerTextFrame(
                child: Text(
                  words,
                  style: text.bodyLarge?.copyWith(
                    color: changed ? colors.warning : colors.text,
                    fontWeight: changed ? FontWeight.w700 : null,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A sentence of the official client cut where its value starts, so that « You send via Revolut 100 EUR » reads as a label and a value.
final class OrderSentence {
  final String label;
  final String value;

  const OrderSentence(this.label, this.value);

  /// Stands for the value in the translated sentence: a control character, which no coordinator text can contain.
  static const mark = '\u0001';

  /// [sentence] translated with [mark] in place of [value]: the text before it is the label, the rest is the value.
  static OrderSentence split(String sentence, String value) {
    final at = sentence.indexOf(mark);
    if (at <= 0) return OrderSentence(sentence.replaceAll(mark, value), '');
    return OrderSentence(
      sentence.substring(0, at).trim(),
      sentence.substring(at).replaceAll(mark, value).trim(),
    );
  }
}

/// « M 0.025% · T 0.175% » and the on-chain payout fee, as the coordinator announces them; nothing until it answers.
///
/// [takerFee], once a take is prepared, is the taker fee of its terms, shown in place of the announced one (#119).
class OrderFeeRow extends StatelessWidget {
  final CoordinatorInfo? info;
  final double? takerFee;

  /// Whether [takerFee] differs from the read the user saw before (#119): marked as a changed row of the order details, and « New value: … » for a screen reader.
  final bool takerFeeChanged;

  const OrderFeeRow({
    super.key,
    required this.info,
    this.takerFee,
    this.takerFeeChanged = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final info = this.info;
    final style = text.labelLarge?.copyWith(color: colors.textMuted);
    if (info == null) return SizedBox(height: style?.fontSize ?? 12);
    final swapRate = info.currentSwapFeeRate;
    return Wrap(
      spacing: BullSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Tooltip(
          message: l10n.p2pOrderFeeMakerTooltip,
          child: Text(
            '${_initial(l10n.p2pOrderFeeMaker)} ${formats.fee(info.makerFee)}',
            style: style,
          ),
        ),
        Text('·', style: style),
        Tooltip(
          message: l10n.p2pOrderFeeTakerTooltip,
          child: Builder(
            builder: (context) {
              final taker =
                  '${_initial(l10n.p2pOrderFeeTaker)} ${formats.fee(takerFee ?? info.takerFee)}';
              return Text(
                taker,
                semanticsLabel: takerFeeChanged
                    ? l10n.p2pOrderNewValue(taker)
                    : null,
                style: takerFeeChanged
                    ? style?.copyWith(
                        color: colors.warning,
                        fontWeight: FontWeight.w700,
                      )
                    : style,
              );
            },
          ),
        ),
        Text('·', style: style),
        Tooltip(
          message: info.swapEnabled
              ? l10n.p2pOrderOnchainEnabled
              : l10n.p2pOrderOnchainDisabled,
          child: info.swapEnabled && swapRate != null
              ? BullBadge(
                  label: formats.swapFee(swapRate),
                  icon: Icons.link,
                  background: colors.surfaceContainer,
                  foreground: colors.success,
                )
              : Icon(Icons.link_off, size: 16, color: colors.textMuted),
        ),
      ],
    );
  }

  /// The first letter of a role, as the official client writes the fee row.
  static String _initial(String word) =>
      word.isEmpty ? word : String.fromCharCode(word.runes.first);
}

/// The maker of an order, with how recently its coordinator saw it (`components/OrderDetails/index.tsx:357-364`).
///
/// When a word of the robot's nickname, or of the line under it, does not fit beside the avatar, at a large text on a narrow phone, the avatar goes over them rather than the word being broken in its middle (#379), as the rows of the details do (#357). A word wider than the whole width, as a nickname of one word at twice the text size on a phone of 320 points, is drawn smaller to fit the line ([WordFitText], #388), never under the usual size.
class OrderMakerRow extends StatelessWidget {
  static const double _avatarSize = 36;

  final RobotHashId maker;
  final MakerActivity? activity;

  const OrderMakerRow({super.key, required this.maker, required this.activity});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final activity = switch (this.activity) {
      MakerActivity.active => l10n.p2pBookMakerStatusActive,
      MakerActivity.seenRecently => l10n.p2pBookMakerStatusSeenRecently,
      MakerActivity.inactive => l10n.p2pBookMakerStatusInactive,
      null => null,
    };
    final nameStyle = text.headlineLarge?.copyWith(color: colors.text);
    final line = [l10n.p2pOrderMaker, ?activity].join(' · ');
    final lineStyle = text.labelMedium?.copyWith(color: colors.textMuted);
    final names = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        WordFitText(maker.nickname, style: nameStyle),
        WordFitText(line, style: lineStyle),
      ],
    );
    return LayoutBuilder(
      builder: (context, box) {
        final widest = max(
          _TextWidths.of(context, maker.nickname, nameStyle).widestWord,
          _TextWidths.of(context, line, lineStyle).widestWord,
        );
        final beside = box.maxWidth - _avatarSize - BullSpacing.sm;
        if (widest > beside) {
          // A word of the nickname or of its line wider than the room the avatar leaves it, as a short nickname on a phone of 320 points with the text three times as large (#379): the avatar over them, and they take the row's width, a word wider than the row drawn smaller to fit it (#388).
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              RobotAvatar(
                seed: maker.hex,
                size: _avatarSize,
                // The official client's order page (`OrderDetails/index.tsx:359`): large, its two mirrorings cancelling out.
                resolution: RobotAvatarResolution.large,
              ),
              const Gap(BullSpacing.xxs),
              names,
            ],
          );
        }
        return Row(
          children: [
            RobotAvatar(
              seed: maker.hex,
              size: _avatarSize,
              // The official client's order page (`OrderDetails/index.tsx:359`): large, its two mirrorings cancelling out.
              resolution: RobotAvatarResolution.large,
            ),
            const Gap(BullSpacing.sm),
            Expanded(child: names),
          ],
        );
      },
    );
  }
}

/// How wide a [Text] of [text] in [style] is drawn under [context]: [whole] on one line, and [widestWord], its widest piece that a line cannot break inside (a word, or a group joined by non-breaking spaces, as an amount's): in a narrower room, that piece is broken in its middle (#357).
///
/// Measured as [Text] lays it out: the default text style merged under [style], the bold text of the accessibility settings, the user's text scale, the locale.
final class _TextWidths {
  final double whole;
  final double widestWord;

  const _TextWidths._(this.whole, this.widestWord);

  static _TextWidths of(BuildContext context, String text, TextStyle? style) {
    final defaults = DefaultTextStyle.of(context);
    var merged = defaults.style.merge(style);
    if (MediaQuery.boldTextOf(context)) {
      merged = merged.merge(const TextStyle(fontWeight: FontWeight.bold));
    }
    final painter = TextPainter(
      text: TextSpan(text: text, style: merged),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      textWidthBasis: defaults.textWidthBasis,
      textHeightBehavior:
          defaults.textHeightBehavior ??
          DefaultTextHeightBehavior.maybeOf(context),
    )..layout();
    final widths = _TextWidths._(
      painter.maxIntrinsicWidth,
      painter.minIntrinsicWidth,
    );
    painter.dispose();
    return widths;
  }
}

/// A maker's own words set apart from the app's lines (#270, Q10, decided on 2026-12-10): the kit's bordered surface ([BullBorderedTile]), its colours the theme's, so that a description can never pass for a line the app writes (« price checked by Bull Wallet »). It draws [child] as it is: what is shown of the words, and how they are cleaned, is the caller's ([CoordinatorText]).
class MakerTextFrame extends StatelessWidget {
  final Widget child;

  const MakerTextFrame({super.key, required this.child});

  @override
  Widget build(BuildContext context) => BullBorderedTile(child: child);
}
