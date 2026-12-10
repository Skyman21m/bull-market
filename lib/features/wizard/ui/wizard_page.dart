/// Vertical space reserved at the bottom of the SafeArea for the
/// floating chrome (dots + Next button). Step layouts
/// add this much bottom padding to their scrollable so the last item
/// can settle right above the chrome at max-scroll instead of being
/// hidden behind it.
const double kWizardChromeHeight = 140;

/// The 3 fixed pages of the install/upgrade wizard, in render order.
/// Used by `WizardScreen` to gate chrome (header, dots, Next button)
/// and by each step widget to forward its position to
/// `WizardStepLayout`'s eyebrow. This fork has no mission page: it asked
/// for consent to error reports, which the fork never sends (#278).
enum WizardPage {
  welcome,
  customize,
  journey;

  /// 1-indexed step number for the user-facing "PAGE x / total" eyebrow.
  int get number => index + 1;

  static int get total => values.length;

  bool get isFirst => index == 0;
  bool get isLast => index == values.length - 1;
}
