import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/widgets/big_button_height.dart';
import 'package:p2p/src/ui/widgets/order_detail_row.dart';
import 'package:p2p/src/ui/widgets/robot_avatar.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart' show coordinator;
import 'support/harness.dart';

/// Words broken in their middle at a large text on a narrow phone (#357): a row of the order details puts its label over its value, and the host's row its number under the name, only when a word does not fit beside; a big button of Bull is given the height its label needs. The test font draws each glyph as a square of the text's size: at three times, a glyph of `bodyLarge` (14) is 42 points wide.
void main() {
  Future<void> show(
    WidgetTester tester,
    Widget child, {
    required double width,
    required double scale,
  }) async {
    await tester.pumpWidget(
      harness(
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            // In a column, as on the screens: the height is the child's own.
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [SizedBox(width: width, child: child)],
            ),
          ),
        ),
      ),
    );
  }

  group('a row of the order details', () {
    testWidgets('side by side while each word fits its half', (tester) async {
      // A half of (288 - 12) / 2 = 138: « Revolut » is 98 wide at ×1.
      await show(
        tester,
        const OrderDetailRow('Payment methods', 'Revolut · Wise'),
        width: 288,
        scale: 1,
      );
      final label = tester.getTopLeft(find.text('Payment methods'));
      final value = tester.getTopRight(find.text('Revolut · Wise'));
      expect(value.dy, label.dy);
      expect(value.dx, 288);
    });

    testWidgets(
      'a value whose words fit stays beside its label, on several lines',
      (tester) async {
        // Six words of 28 at ×1, three a line (112 with their spaces) in a half of 138: two lines, no word broken.
        await show(
          tester,
          const OrderDetailRow('Amount', 'ab cd ef gh ij kl'),
          width: 288,
          scale: 1,
        );
        final label = tester.getTopLeft(find.text('Amount'));
        final value = tester.getRect(find.text('ab cd ef gh ij kl'));
        expect(value.top, label.dy);
        expect(value.height, greaterThan(14 * 1.5));
      },
    );

    testWidgets(
      'the label over the value when a word of the value is wider than its half',
      (tester) async {
        // « Revolut » is 7 × 28 = 196 wide at ×2, its half 138, the row 288.
        await show(
          tester,
          const OrderDetailRow('Payment methods', 'Revolut · Wise'),
          width: 288,
          scale: 2,
        );
        final label = tester.getRect(find.text('Payment methods'));
        final value = tester.getRect(find.text('Revolut · Wise'));
        expect(value.top, greaterThanOrEqualTo(label.bottom));
        expect(value.left, label.left);
      },
    );

    testWidgets(
      'the label over the value when a word of the label is wider than its half',
      (tester) async {
        // « Deposit » is 7 × 28 = 196 wide at ×2; « 3h » fits beside.
        await show(
          tester,
          const OrderDetailRow('Deposit', '3h'),
          width: 288,
          scale: 2,
        );
        final label = tester.getRect(find.text('Deposit'));
        final value = tester.getRect(find.text('3h'));
        expect(value.top, greaterThanOrEqualTo(label.bottom));
      },
    );

    testWidgets(
      'a group joined by non-breaking spaces is one word: its pieces fitting is not enough',
      (tester) async {
        // At ×2 a glyph is 28: « 1 000 000 » is 9 × 28 = 252 wide, its pieces at most 84, the half 138.
        await show(
          tester,
          const OrderDetailRow('Sum', '1 000 000 EUR'),
          width: 288,
          scale: 2,
        );
        final label = tester.getRect(find.text('Sum'));
        final value = tester.getRect(find.text('1 000 000 EUR'));
        expect(value.top, greaterThanOrEqualTo(label.bottom));
        // The same pieces joined by breaking spaces fit beside the label.
        await show(
          tester,
          const OrderDetailRow('Sum', '1 000 000 EUR'),
          width: 288,
          scale: 2,
        );
        expect(
          tester.getTopLeft(find.text('1 000 000 EUR')).dy,
          tester.getTopLeft(find.text('Sum')).dy,
        );
      },
    );

    testWidgets(
      'a word wider than the whole row breaks either way: its row stays side by side, as before',
      (tester) async {
        // A Bitcoin address of 42 glyphs is 588 wide at ×1, wider than the 288 of the row.
        const address = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
        await show(
          tester,
          const OrderDetailRow('Address', address),
          width: 288,
          scale: 1,
        );
        expect(
          tester.getTopLeft(find.text(address)).dy,
          tester.getTopLeft(find.text('Address')).dy,
        );
        // At ×2 « Address » (196) no longer fits its half but fits the row: stacked for it.
        await show(
          tester,
          const OrderDetailRow('Address', address),
          width: 288,
          scale: 2,
        );
        expect(
          tester.getTopLeft(find.text(address)).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(find.text('Address')).dy),
        );
      },
    );

    testWidgets('the warning narrows the value\'s half', (tester) async {
      // A half of (288 - 12 - 8 - 20) / 2 = 124 with the warning, 138 without: « abcdefghi » is 9 × 14 = 126 at ×1.
      await show(
        tester,
        const OrderDetailRow('ab', 'abcdefghi'),
        width: 288,
        scale: 1,
      );
      expect(
        tester.getTopLeft(find.text('abcdefghi')).dy,
        tester.getTopLeft(find.text('ab')).dy,
      );
      await show(
        tester,
        OrderDetailRow('ab', 'abcdefghi', warning: () {}),
        width: 288,
        scale: 1,
      );
      expect(
        tester.getTopLeft(find.text('abcdefghi')).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(find.text('ab')).dy),
      );
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    });
  });

  group('the host\'s row', () {
    testWidgets('the number beside the name while the name fits', (
      tester,
    ) async {
      await show(
        tester,
        OrderHostRow(coordinator: coordinator('temple'), orderId: 1717),
        width: 360,
        scale: 1,
      );
      final name = tester.getRect(find.text('Temple of Sats'));
      final number = tester.getRect(find.text('# 1717'));
      expect(number.left, greaterThanOrEqualTo(name.right));
      expect(number.top, lessThan(name.bottom));
    });

    testWidgets(
      'the number under the name when a word of the name does not fit beside it',
      (tester) async {
        // At ×2, « Temple » is 6 × 32 = 192 wide; beside the avatar and the number (« # 1717 » held to 40 % of 288) it would have 117, under it 232.
        await show(
          tester,
          OrderHostRow(coordinator: coordinator('temple'), orderId: 1717),
          width: 288,
          scale: 2,
        );
        final name = tester.getRect(find.text('Temple of Sats'));
        final number = tester.getRect(find.text('# 1717'));
        expect(number.top, greaterThanOrEqualTo(name.bottom));
        expect(number.right, 288);
        expect(name.width, greaterThanOrEqualTo(192));
      },
    );

    testWidgets(
      'a word wider than the row beside the avatar alone breaks either way: the number stays beside the name, as before (review of PR 376, R2)',
      (tester) async {
        // At ×3, « Temple » is 6 × 48 = 288 wide; beside the avatar alone it would have 288 - 44 - 12 = 232: broken under the number as beside it.
        await show(
          tester,
          OrderHostRow(coordinator: coordinator('temple'), orderId: 1717),
          width: 288,
          scale: 3,
        );
        final name = tester.getRect(find.text('Temple of Sats'));
        final number = tester.getRect(find.text('# 1717'));
        expect(number.left, greaterThanOrEqualTo(name.right));
        expect(number.top, lessThan(name.bottom));
      },
    );
  });

  group('the maker\'s row', () {
    /// A robot whose nickname is [length] characters long, found among fixed hash ids: never a real robot's.
    RobotHashId makerOf(int length) {
      for (var i = 1; i < 100000; i++) {
        final hex = i.toRadixString(16).padLeft(64, '0');
        if (RobotHashId.parse(hex) case Ok(:final value)
            when value.nickname.length == length &&
                !value.nickname.contains(' ')) {
          return value;
        }
      }
      throw StateError('no nickname of $length characters');
    }

    Rect avatar(WidgetTester tester) =>
        tester.getRect(find.byType(RobotAvatar));

    testWidgets('the nickname beside the avatar while its word fits there', (
      tester,
    ) async {
      // At ×1 a glyph of `headlineLarge` is 16: 9 glyphs are 144 wide, beside the avatar 288 - 36 - 12 = 240.
      final maker = makerOf(9);
      await show(
        tester,
        OrderMakerRow(maker: maker, activity: MakerActivity.active),
        width: 288,
        scale: 1,
      );
      final name = tester.getRect(find.text(maker.nickname));
      expect(name.left, greaterThanOrEqualTo(avatar(tester).right));
      expect(name.top, lessThan(avatar(tester).bottom));
    });

    testWidgets(
      'the avatar over the nickname when it does not fit beside it but fits the row',
      (tester) async {
        // At ×2 a glyph is 32: 9 glyphs are 288, wider than the 240 beside the avatar, as wide as the row.
        for (final length in [8, 9]) {
          final maker = makerOf(length);
          await show(
            tester,
            OrderMakerRow(maker: maker, activity: MakerActivity.active),
            width: 288,
            scale: 2,
          );
          final name = tester.getRect(find.text(maker.nickname));
          expect(
            name.top,
            greaterThanOrEqualTo(avatar(tester).bottom),
            reason: maker.nickname,
          );
          expect(name.left, 0, reason: maker.nickname);
          expect(name.width, greaterThanOrEqualTo(length * 32.0));
        }
      },
    );

    testWidgets(
      'a nickname wider than the row breaks either way: beside the avatar, as before',
      (tester) async {
        // At ×2, 10 glyphs are 320, wider than the row of 288.
        final maker = makerOf(10);
        await show(
          tester,
          OrderMakerRow(maker: maker, activity: null),
          width: 288,
          scale: 2,
        );
        final name = tester.getRect(find.text(maker.nickname));
        expect(name.left, greaterThanOrEqualTo(avatar(tester).right));
        expect(name.top, lessThan(avatar(tester).bottom));
      },
    );
  });

  group('the height of a big button', () {
    testWidgets('none at the usual size: the button keeps its own', (
      tester,
    ) async {
      double? height;
      await show(
        tester,
        Builder(
          builder: (context) {
            height = bigButtonHeight(context, 'Retry');
            return const SizedBox();
          },
        ),
        width: 288,
        scale: 1,
      );
      expect(height, isNull);
    });

    testWidgets('at three times, the label\'s line and Bull\'s margins', (
      tester,
    ) async {
      await show(
        tester,
        Builder(
          builder: (context) => BullButton.big(
            label: 'Retry',
            height: bigButtonHeight(context, 'Retry'),
            onPressed: () {},
            bgColor: context.bull.transparent,
            textColor: context.bull.primary,
          ),
        ),
        width: 288,
        scale: 3,
      );
      // The label's line at 16 × 3, whole, with Bull's 12 above and below.
      final button = tester.getRect(find.byType(BullButton));
      final label = tester.getRect(find.text('Retry'));
      expect(button.height, greaterThan(52));
      expect(label.height, greaterThanOrEqualTo(48));
      expect(label.top, button.top + 12);
      expect(label.bottom, button.bottom - 12);
    });
  });
}
