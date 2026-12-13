import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/widgets/text_scale.dart';

/// The text scale every threshold of the feature compares (review of PR 436, C1): from Android 14 the system's scaler is computed in float, so that its settings come a hair under or over their value; rounded to the hundredth, each gives its own.
void main() {
  // The system's ×1.3 and ×1.5 as Android 14 and later give them: 8 sp drawn at 10.4 and 12 (the first step of their tables), in float, divided by 8; 14 sp drawn at 21 at ×1.5, a float a hair under it.
  final under13 = Float32List.fromList([10.4])[0] / 8;
  final over13 = under13 + 1 / (1 << 23);
  final under15At14 = Float32List.fromList([21 - 1 / (1 << 19)])[0] / 14;

  Future<double> scaleOf(
    WidgetTester tester,
    TextScaler scaler, {
    double size = 1,
  }) async {
    late double scale;
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(textScaler: scaler),
        child: Builder(
          builder: (context) {
            scale = textScaleOf(context, size: size);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return scale;
  }

  testWidgets(
    'a setting of the system a hair under or over its value gives its value; the exact values of the tests stay as they are',
    (tester) async {
      expect(under13, lessThan(1.3));
      expect(over13, greaterThan(1.3));
      expect(under15At14, lessThan(1.5));
      expect(await scaleOf(tester, TextScaler.linear(under13)), 1.3);
      expect(await scaleOf(tester, TextScaler.linear(over13)), 1.3);
      expect(
        await scaleOf(tester, TextScaler.linear(under15At14), size: 14),
        1.5,
      );
      for (final scale in const [1.0, 1.15, 1.3, 1.5, 2.0, 2.5, 3.0]) {
        expect(await scaleOf(tester, TextScaler.linear(scale)), scale);
        expect(
          await scaleOf(tester, TextScaler.linear(scale), size: 14),
          scale,
        );
      }
    },
  );

  testWidgets(
    'a scale that is not finite is given as it is, without throwing, as a raw comparison reads it (follow-ups of the review of PR 436, D3)',
    (tester) async {
      expect(await scaleOf(tester, const _Aberrant(double.nan)), isNaN);
      expect(
        await scaleOf(tester, const _Aberrant(double.infinity)),
        double.infinity,
      );
      // A size of 0: 0 / 0.
      expect(await scaleOf(tester, TextScaler.linear(1.3), size: 0), isNaN);
      expect(tester.takeException(), isNull);
    },
  );
}

/// A text scaler that gives [factor] times each size, whatever it is: NaN or an infinity, which `TextScaler.linear` refuses.
class _Aberrant extends TextScaler {
  final double factor;

  const _Aberrant(this.factor);

  @override
  double scale(double fontSize) => fontSize * factor;

  @override
  double get textScaleFactor => factor;
}
