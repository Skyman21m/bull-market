import 'package:flutter/widgets.dart';

/// The user's text scale at [size] (`MediaQuery.textScalerOf(context).scale(size) / size`), rounded to the hundredth, for every threshold of the text scale the feature compares it with (`>=` or `>`). From Android 14 the system's scaler is the platform's own, computed in float: at the setting ×1.3, `scale(1)` is 1.2999999523, so that a raw `>= 1.3` is never reached there and a raw `> 1.3` could be by a float a hair above it (review of PR 436, C1). Rounded, a setting of the system gives its own value, a test's linear scaler its exact one.
///
/// A scale that is not finite (NaN or an infinity, from an aberrant `TextScaler` or a [size] of 0) is given as it is, without throwing, as a raw comparison would read it: `roundToDouble` keeps it, where `round` threw (follow-ups of the review of PR 436, D3).
double textScaleOf(BuildContext context, {double size = 1}) =>
    (MediaQuery.textScalerOf(context).scale(size) / size * 100)
        .roundToDouble() /
    100;
