import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';

import 'amount_row.dart';
import 'detail_toggle.dart';
import 'word_fit_text.dart';

/// An alert in two lines, its explanation behind « Show details », as the alert of the order page (#270): red when money may be at stake ([red]), orange otherwise. A new alert arrives folded (its key changes with it), and the detail never opens by itself.
///
/// The robot panel's alerts after a restore (#345) and the alert « View only » of the sheet of a found order in progress (#354) share it; [alertKey], [toggleKey] and [detailKey] are each screen's own keys, for its tests.
class TwoLineAlert extends StatefulWidget {
  final String label;
  final String line;
  final String detail;
  final bool red;
  final Key? alertKey;
  final Key? toggleKey;
  final Key? detailKey;

  const TwoLineAlert({
    super.key,
    required this.label,
    required this.line,
    required this.detail,
    required this.red,
    this.alertKey,
    this.toggleKey,
    this.detailKey,
  });

  @override
  State<TwoLineAlert> createState() => _TwoLineAlertState();
}

class _TwoLineAlertState extends State<TwoLineAlert> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final tone = widget.red ? colors.error : colors.warning;
    return Column(
      key: widget.alertKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AmountRow(
          label: widget.label,
          tone: widget.red ? AmountRowTone.alert : AmountRowTone.warning,
          icon: Icons.warning_amber_rounded,
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: BullSpacing.xxs / 2),
          child: WordFitText(
            widget.line,
            style: text.bodyMedium?.copyWith(color: tone),
          ),
        ),
        // One node for a screen reader, the button with its state: « Show details » folded, « Hide details » open.
        MergeSemantics(
          child: Semantics(
            expanded: _open,
            child: DetailToggle(
              key: widget.toggleKey,
              centred: false,
              open: _open,
              onPressed: () => setState(() => _open = !_open),
            ),
          ),
        ),
        if (_open)
          Semantics(
            container: true,
            child: WordFitText(
              widget.detail,
              key: widget.detailKey,
              style: text.bodyMedium?.copyWith(color: colors.text),
            ),
          ),
      ],
    );
  }
}
