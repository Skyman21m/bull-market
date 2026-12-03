import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';

import 'amount_row.dart';
import 'detail_toggle.dart';
import 'word_fit_text.dart';

/// An alert in two lines, its explanation behind « Show details », as the alert of the order page (#270): red when money may be at stake ([red]), orange otherwise. A new alert arrives folded (its key changes with it), and the detail never opens by itself.
///
/// The robot panel's alerts after a restore (#345) and the alert « View only » of the sheet of a found order in progress (#354) share it; [alertKey], [toggleKey] and [detailKey] are each screen's own keys, for its tests.
///
/// To a screen reader the title and the line are one node, whose label is the title then the line: apart, or merged, the geometric order put the line, which starts at the left edge, before the title, which starts after the icon (functional review of PR 358, C1).
/// In a lazy list ([keptOpen]), an opened detail stays open when the alert is scrolled far away and back (functional review of PR 358, R2); a folded alert is not kept.
class TwoLineAlert extends StatefulWidget {
  final String label;
  final String line;
  final String detail;
  final bool red;
  final Key? alertKey;
  final Key? toggleKey;
  final Key? detailKey;
  final bool keptOpen;

  const TwoLineAlert({
    super.key,
    required this.label,
    required this.line,
    required this.detail,
    required this.red,
    this.alertKey,
    this.toggleKey,
    this.detailKey,
    this.keptOpen = false,
  });

  @override
  State<TwoLineAlert> createState() => _TwoLineAlertState();
}

class _TwoLineAlertState extends State<TwoLineAlert>
    with AutomaticKeepAliveClientMixin {
  var _open = false;

  @override
  bool get wantKeepAlive => widget.keptOpen && _open;

  void _toggle() {
    setState(() => _open = !_open);
    updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final tone = widget.red ? colors.error : colors.warning;
    return Column(
      key: widget.alertKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // One node, its label the title then the line: merged, the two would still be read in the geometric order, the line first.
        Semantics(
          container: true,
          label: '${widget.label}\n${widget.line}',
          child: ExcludeSemantics(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AmountRow(
                  label: widget.label,
                  tone: widget.red
                      ? AmountRowTone.alert
                      : AmountRowTone.warning,
                  icon: Icons.warning_amber_rounded,
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: BullSpacing.xxs / 2),
                  child: WordFitText(
                    widget.line,
                    style: text.bodyMedium?.copyWith(color: tone),
                  ),
                ),
              ],
            ),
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
              onPressed: _toggle,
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
