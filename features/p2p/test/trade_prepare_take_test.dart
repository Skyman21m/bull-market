import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/trade/take_changes.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_take.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/trade/prepared_takes.dart';
import 'package:p2p/src/domain/usecases/trade/trade_reader.dart';
import 'package:p2p/testing.dart'
    show ScriptedCoordinator, ScriptedFault, ScriptedRequest;
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        CoordinatorHttpMethod,
        OrderType,
        PublicOrder,
        RobotHashId,
        RobotIdentity;
import 'package:test/test.dart';

import 'support/key_output.dart';
import 'support/prepared_takes.dart';
import 'support/trade_harness.dart';

/// The take in two steps (#119): prepared up to a read of the order by the robot that will take it, the maker's description and the read's figures shown, then confirmed, or abandoned with nothing more sent.
void main() {
  const take = ScriptedRequest.take;
  int count(TradeHarness app, ScriptedRequest kind) =>
      app.coordinator.received.where((k) => k == kind).length;
  Future<int> bindings(TradeHarness app) async =>
      (await app.database.customSelect('SELECT * FROM robot_bindings').get())
          .length;

  Matcher refused<T>() => isA<Err<Object?, TakeRefusal>>().having(
    (err) => err.failure,
    'refusal',
    isA<T>(),
  );

  Future<(TradeHarness, PreparedTake)> prepareOne({
    String? description = 'Revolut only, no notes in the transfer.',
    bool range = false,
  }) async {
    final app = await TradeHarness.start(range: range);
    app.coordinator.description = description;
    final shown = await app.shownOrder();
    final result = await app.take.prepare(
      shown,
      network: app.network,
      amount: range ? TakeAmount.tryCreate(120) : null,
      orderChanged: false,
    );
    return switch (result) {
      Ok(:final value) => (app, value),
      Err(:final failure) => fail('not prepared: $failure'),
    };
  }

  group('prepare', () {
    test(
      'reads the order with the fresh robot, shows its description, writes no trade and sends no take',
      () async {
        final (app, prepared) = await prepareOne();
        expect(prepared.description, 'Revolut only, no notes in the transfer.');
        expect(
          prepared.order.satoshisNow?.value.toInt(),
          app.coordinator.satoshisNow,
        );
        expect(prepared.terms.orderId, 42);
        expect(prepared.readAt, app.now);
        expect(prepared.expectedBond, closeTo(3207, 1));
        // The most the state machine takes of the bond invoice: 3,207 and 2 % of it, plus one sat (3,272.14).
        expect(prepared.bondCeiling, 3272);
        // The page's book, the fresh book and info, the robot read back then its first contact, the robot's read of the order: no take.
        expect(app.coordinator.received, [
          ScriptedRequest.book,
          ScriptedRequest.book,
          ScriptedRequest.info,
          ScriptedRequest.robot,
          ScriptedRequest.robot,
          ScriptedRequest.order,
        ]);
        expect(await app.allTrades(), isEmpty);
        expect(await bindings(app), 1);
        expect(app.coordinator.holdsPreTake(app.robot(0)), isFalse);
      },
    );

    test(
      'a buy order is prepared as a sell order is: its taker sells (#96)',
      () async {
        final app = await TradeHarness.start(orderType: 0);
        final shown = await app.shownOrder();
        final prepared = switch (await app.take.prepare(
          shown,
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('not prepared: $failure'),
        };
        expect(prepared.terms.role, TradeRole.seller);
        expect(prepared.terms.type, OrderType.buy);
        expect(app.coordinator.received.last, ScriptedRequest.order);
        expect(await app.allTrades(), isEmpty);
      },
    );

    test(
      'a coordinator that answers the robot with another bond size or escrow duration is refused; nothing is taken, and a new preparation of the order reuses the robot',
      () async {
        for (final (label, change) in [
          ('bond', {'bond_size': '4.00'}),
          ('escrow', {'escrow_duration': 7200}),
        ]) {
          final app = await TradeHarness.start();
          app.coordinator.robotView.addAll(change);
          final shown = await app.shownOrder();
          expect(
            await app.take.prepare(
              shown,
              network: app.network,
              orderChanged: false,
            ),
            refused<TakeOrderChanged>(),
            reason: label,
          );
          expect(count(app, take), 0, reason: label);
          expect(await app.allTrades(), isEmpty, reason: label);
          app.coordinator.robotView.clear();
          expect(
            await app.take.prepare(
              shown,
              network: app.network,
              orderChanged: false,
            ),
            isA<Ok<PreparedTake, TakeRefusal>>(),
            reason: label,
          );
          expect(await bindings(app), 1, reason: label);
          expect(count(app, take), 0, reason: label);
        }
      },
    );

    test(
      'a robot\'s read with another premium, or sats beyond the tolerance, is prepared with that change from the page, for the user to see; nothing is taken (#319)',
      () async {
        for (final (label, change, term) in [
          ('premium', {'premium': '5.00'}, TakeTerm.premium),
          ('sats', {'satoshis_now': 110107}, TakeTerm.sats),
        ]) {
          final app = await TradeHarness.start();
          app.coordinator.robotView.addAll(change);
          final shown = await app.shownOrder();
          final prepared = switch (await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          )) {
            Ok(:final value) => value,
            Err(:final failure) => fail('$label: not prepared: $failure'),
          };
          expect(prepared.changes, [
            TakeChangedFromShown(term, shown),
          ], reason: label);
          expect(count(app, take), 0, reason: label);
          expect(await app.allTrades(), isEmpty, reason: label);
        }
      },
    );

    test(
      'the robot\'s sats beyond the tolerance of the page\'s are prepared as a change of the sats from the page (#319)',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        // The book 1.9 % above the page, the robot's read 1.8 % above the book: 3.7 % above what the user saw.
        app.coordinator.satoshisNow = 108900;
        app.coordinator.robotView['satoshis_now'] = 110900;
        final prepared = switch (await app.take.prepare(
          shown,
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('not prepared: $failure'),
        };
        expect(prepared.changes, [TakeChangedFromShown(TakeTerm.sats, shown)]);
        expect(prepared.order.satoshisNow?.value.toInt(), 110900);
        expect(count(app, take), 0);
      },
    );

    test(
      'a second preparation of the order reuses its robot, and replaces the first',
      () async {
        final (app, first) = await prepareOne();
        final again = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(await bindings(app), 1);
        expect(count(app, ScriptedRequest.robot), 2);
        expect(await app.take.confirm(first), refused<TakePreparationGone>());
        expect(
          await app.take.confirm(again),
          isA<Ok<TakeOutcome, TakeRefusal>>().having(
            (ok) => ok.value,
            'outcome',
            isA<TakeStarted>(),
          ),
        );
        expect(count(app, take), 1);
      },
    );

    test(
      'a read by the robot that fails keeps the robot for the next preparation',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.failNext(
          ScriptedRequest.order,
          ScriptedFault.unreachable,
        );
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          refused<TakeCoordinatorUnreadable>(),
        );
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 1);
      },
    );

    test('an order with an open trade here is not prepared', () async {
      final app = await TradeHarness.start();
      final record = TradeHarness.recordOf(await app.takeShown());
      expect(
        await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        ),
        isA<Err<PreparedTake, TakeRefusal>>().having(
          (err) => err.failure,
          'refusal',
          isA<TakeOrderAlreadyTraded>().having(
            (r) => r.record,
            'record',
            record,
          ),
        ),
      );
    });
  });

  group('confirm', () {
    test('sends the take once, on the terms the user saw', () async {
      final (app, prepared) = await prepareOne();
      final taken = await app.take.confirm(prepared);
      final started = switch (taken) {
        Ok(value: final TakeStarted started) => started,
        final other => fail('$other'),
      };
      expect(started.stored, isTrue);
      expect(started.status, isA<WaitingForTakerBond>());
      expect(count(app, take), 1);
      // The robot read again just before the take.
      expect(count(app, ScriptedRequest.order), 2);
      final history = switch (await app.trails.historyOf(started.record)) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(history.terms, prepared.terms.record);
      // Used once.
      expect(
        await app.take.confirm(prepared),
        refused<TakeOrderAlreadyTraded>(),
      );
      expect(count(app, take), 1);
    });

    test('a range order is taken for the amount prepared', () async {
      final (app, prepared) = await prepareOne(range: true);
      expect(prepared.terms.amount.value, 120);
      expect(
        await app.take.confirm(prepared),
        isA<Ok<TakeOutcome, TakeRefusal>>().having(
          (ok) => ok.value,
          'outcome',
          isA<TakeStarted>(),
        ),
      );
    });

    test(
      'figures moved beyond the price tolerance since the read: refused, then prepared again with the same robot',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.satoshisNow = 110107; // 3 % more
        expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
        expect(
          await app.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        final again = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(await bindings(app), 1);
        expect(
          await app.take.confirm(again),
          isA<Ok<TakeOutcome, TakeRefusal>>().having(
            (ok) => ok.value,
            'outcome',
            isA<TakeStarted>(),
          ),
        );
      },
    );

    test(
      'figures moved within the price tolerance: taken, on the terms the user saw',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.satoshisNow = 108900; // 1.9 % more
        final taken = await app.take.confirm(prepared);
        expect(taken, isA<Ok<TakeOutcome, TakeRefusal>>());
        final history = switch (await app.trails.historyOf(
          TradeHarness.recordOf(taken),
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(history.terms, prepared.terms.record);
      },
    );

    test('a description changed since the read is refused', () async {
      final (app, prepared) = await prepareOne();
      app.coordinator.description = 'Now pay first to this other account.';
      expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
      expect(count(app, take), 0);
    });

    test('an order taken by another since the read is gone', () async {
      final (app, prepared) = await prepareOne();
      app.coordinator.takenByAnother();
      expect(await app.take.confirm(prepared), refused<TakeOrderGone>());
      expect(count(app, take), 0);
      expect(await app.allTrades(), isEmpty);
    });

    test('two confirmations at once send one take', () async {
      final (app, prepared) = await prepareOne();
      final both = await Future.wait([
        app.take.confirm(prepared),
        app.take.confirm(prepared),
      ]);
      expect(both.whereType<Ok<TakeOutcome, TakeRefusal>>(), hasLength(1));
      expect(count(app, take), 1);
    });

    test(
      'after a restart nothing is prepared, and the robot stays unused',
      () async {
        final (app, prepared) = await prepareOne();
        final again = app.restart();
        expect(
          await again.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        expect(count(app, take), 0);
      },
    );
  });

  group('the page against the book read again (security review of #133, I1)', () {
    final maker = switch (RobotHashId.parse(
      '0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0',
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    for (final (label, book, robot)
        in <(String, Map<String, Object?>, Map<String, Object?>)>[
          (
            'payment methods',
            {'payment_method': 'Wise'},
            {'payment_method': 'Wise'},
          ),
          (
            'maker',
            {'maker_hash_id': maker.hex},
            {'maker_hash_id': maker.hex, 'maker_nick': maker.nickname},
          ),
        ]) {
      test(
        'the $label of the book read again other than the page\'s: a take in one step is refused before any robot; a take in two steps refuses another maker, and shows other payment methods before it is sent (#319)',
        () async {
          final app = await TradeHarness.start();
          final shown = await app.shownOrder();
          app.coordinator.bookView.addAll(book);
          app.coordinator.robotView.addAll(robot);
          expect(
            await app.take.execute(shown, network: app.network),
            refused<TakeOrderChanged>(),
          );
          expect(count(app, ScriptedRequest.robot), 0);
          final prepared = await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          );
          if (label == 'maker') {
            expect(prepared, refused<TakeOrderChanged>());
            expect(count(app, ScriptedRequest.robot), 0);
          } else {
            expect(
              prepared,
              isA<Ok<PreparedTake, TakeRefusal>>().having(
                (ok) => ok.value.changes,
                'changes',
                [TakeChangedFromShown(TakeTerm.paymentMethods, shown)],
              ),
            );
          }
          expect(count(app, take), 0);
        },
      );
    }
  });

  group('the steps a take says (#119)', () {
    test(
      'a first preparation: the order checked, the robot built, the order read; a confirmation: read again, the take sent',
      () async {
        final app = await TradeHarness.start();
        final steps = <TakeStep>[];
        final prepared = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          onStep: steps.add,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(steps, [
          TakeStep.checkingOrder,
          TakeStep.creatingRobot,
          TakeStep.readingOrder,
        ]);
        steps.clear();
        await app.take.confirm(prepared, onStep: steps.add);
        expect(steps, [TakeStep.readingOrderAgain, TakeStep.sendingTake]);
      },
    );

    test('a preparation that reuses its robot builds none', () async {
      final (app, _) = await prepareOne();
      final steps = <TakeStep>[];
      await app.take.prepare(
        await app.shownOrder(),
        network: app.network,
        onStep: steps.add,
        orderChanged: false,
      );
      expect(steps, [TakeStep.checkingOrder, TakeStep.readingOrder]);
    });

    test(
      'a take refused before its robot says no later step; a confirmation refused at its read sends no take step',
      () async {
        final app = await TradeHarness.start(takerFee: 0.05);
        final steps = <TakeStep>[];
        await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          onStep: steps.add,
          orderChanged: false,
        );
        expect(steps, [TakeStep.checkingOrder]);

        final (other, prepared) = await prepareOne();
        other.coordinator.takenByAnother();
        steps.clear();
        await other.take.confirm(prepared, onStep: steps.add);
        expect(steps, [TakeStep.readingOrderAgain]);
      },
    );
  });

  group('abandon', () {
    test(
      'sends nothing; the robot is never used again; a later take uses another',
      () async {
        final (app, prepared) = await prepareOne();
        final before = app.coordinator.requests.length;
        app.take.abandon(prepared);
        expect(app.coordinator.requests, hasLength(before));
        expect(
          await app.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        final taken = await app.takeShown();
        expect(TradeHarness.recordOf(taken).robot.accountIndex, isNot(0));
        expect(await bindings(app), 2);
        expect(app.coordinator.hasPenalty(app.robot(0)), isFalse);
      },
    );
  });

  group('orders priced in sats (review of #126, I1)', () {
    Future<TradeHarness> explicitOrder() async {
      final app = await TradeHarness.start();
      app.coordinator.explicitSatoshis = 106900;
      return app;
    }

    test(
      'prepared from the robot\'s read, whose premium is null, then taken: the premium is the coordinator\'s at the price now',
      () async {
        final app = await explicitOrder();
        final prepared = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('not prepared: $failure'),
        };
        expect(prepared.order.premium, isNull);
        expect(prepared.terms.explicitSatoshis?.value.toInt(), 106900);
        expect(prepared.terms.premium.percent, 2.0);
        final taken = await app.take.confirm(prepared);
        final started = switch (taken) {
          Ok(value: final TakeStarted started) => started,
          final other => fail('$other'),
        };
        expect(started.stored, isTrue);
        expect(started.status, isA<WaitingForTakerBond>());
        // The terms stored are read back, and the trade is followed.
        final history = switch (await app.trails.historyOf(started.record)) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(history.terms, prepared.terms.record);
        expect(await app.reader.open(started.record), isA<TradeOpened>());
      },
    );

    test('taken in one step as before', () async {
      final app = await explicitOrder();
      final taken = await app.takeShown();
      expect(
        taken,
        isA<Ok<TakeOutcome, TakeRefusal>>().having(
          (ok) => ok.value,
          'outcome',
          isA<TakeStarted>(),
        ),
      );
      expect(
        await app.reader.open(TradeHarness.recordOf(taken)),
        isA<TradeOpened>(),
      );
    });

    test(
      'the robot\'s sats of the order otherwise than the book\'s: shown as a change at the preparation (#319), refused at the confirmation',
      () async {
        final app = await explicitOrder();
        app.coordinator.robotView['satoshis'] = 107000;
        final shown = await app.shownOrder();
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>().having(
            (ok) => ok.value.changes.map((change) => change.term),
            'changes',
            contains(TakeTerm.explicitSatoshis),
          ),
        );
        app.coordinator.robotView.clear();
        final prepared = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('not prepared: $failure'),
        };
        app.coordinator.robotView['satoshis'] = 107000;
        expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
      },
    );
  });

  group('a refusal that needs no robot costs none (review of #126, I2)', () {
    // Each case: how to start, what to do to the coordinator once the page is shown, and the amount taken.
    final cases =
        <
          (
            String,
            Future<TradeHarness> Function(),
            void Function(TradeHarness),
            TakeAmount?,
          )
        >[
          (
            'a taker fee above the ceiling',
            () => TradeHarness.start(takerFee: 0.05),
            (_) {},
            null,
          ),
          (
            'an order gone from the book',
            TradeHarness.start,
            (app) => app.coordinator.takenByAnother(),
            null,
          ),
          (
            'an amount out of the range',
            () => TradeHarness.start(range: true),
            (_) {},
            TakeAmount.tryCreate(300),
          ),
          (
            'a coordinator that cannot be read',
            TradeHarness.start,
            (app) => app.coordinator.failNext(
              ScriptedRequest.info,
              ScriptedFault.unreachable,
            ),
            null,
          ),
        ];
    for (final (label, start, change, amount) in cases) {
      test(label, () async {
        final one = await start();
        final shownOne = await one.shownOrder();
        change(one);
        final executed = await one.take.execute(
          shownOne,
          network: one.network,
          amount: amount,
        );
        final two = await start();
        final shownTwo = await two.shownOrder();
        change(two);
        final prepared = await two.take.prepare(
          shownTwo,
          network: two.network,
          amount: amount,
          orderChanged: false,
        );
        final refusalOne = switch (executed) {
          Err(:final failure) => failure,
          Ok() => fail('taken'),
        };
        final refusalTwo = switch (prepared) {
          Err(:final failure) => failure,
          Ok() => fail('prepared'),
        };
        expect(refusalTwo.runtimeType, refusalOne.runtimeType);
        if ((refusalOne, refusalTwo) case (
          TakeTermsRefused(reason: final a),
          TakeTermsRefused(reason: final b),
        )) {
          expect(b.runtimeType, a.runtimeType);
        }
        for (final app in [one, two]) {
          expect(await bindings(app), 0);
          expect(count(app, ScriptedRequest.robot), 0);
          expect(count(app, ScriptedRequest.order), 0);
        }
      });
    }
  });

  group('the book read again otherwise than the page, before any robot (#319)', () {
    test(
      'figures changed since the page: a take in one step refused before any robot; a take in two steps compares the page with the robot\'s read, which the take is sent on',
      () async {
        final one = await TradeHarness.start();
        final shownOne = await one.shownOrder();
        one.coordinator.bookView['premium'] = '5.00';
        expect(
          await one.take.execute(shownOne, network: one.network),
          refused<TakeOrderChanged>(),
        );
        expect(count(one, ScriptedRequest.robot), 0);
        final two = await TradeHarness.start();
        final shownTwo = await two.shownOrder();
        two.coordinator.bookView['premium'] = '5.00';
        expect(
          await two.take.prepare(
            shownTwo,
            network: two.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>().having(
            (ok) => ok.value.changes,
            'changes',
            isEmpty,
          ),
        );
        expect(count(two, take), 0);
      },
    );

    test(
      'no sats at the current price in the book: both ways refused before any robot',
      () async {
        for (final twoSteps in [false, true]) {
          final app = await TradeHarness.start();
          final shown = await app.shownOrder();
          app.coordinator.bookView['satoshis_now'] = null;
          final refused = twoSteps
              ? switch (await app.take.prepare(
                  shown,
                  network: app.network,
                  orderChanged: false,
                )) {
                  Err(:final failure) => failure,
                  Ok() => fail('prepared'),
                }
              : switch (await app.take.execute(shown, network: app.network)) {
                  Err(:final failure) => failure,
                  Ok() => fail('taken'),
                };
          expect(
            refused,
            twoSteps ? isA<TakeTermsRefused>() : isA<TakeOrderChanged>(),
          );
          expect(await bindings(app), 0);
          expect(count(app, ScriptedRequest.robot), 0);
        }
      },
    );
  });

  group('the Garage Key changed since the preparation (review of #126, I3)', () {
    for (final (label, change) in [
      ('deleted', (TradeHarness app) => app.deleteKey()),
      ('replaced by another', (TradeHarness app) => app.replaceKey()),
    ]) {
      test(
        '$label: the take is not sent, and the preparation is gone',
        () async {
          final (app, prepared) = await prepareOne();
          change(app);
          expect(
            await app.take.confirm(prepared),
            refused<TakePreparationGone>(),
          );
          expect(count(app, take), 0);
          expect(await app.allTrades(), isEmpty);
          expect(
            await app.take.confirm(prepared),
            refused<TakePreparationGone>(),
          );
          // No second read: the preparation was forgotten.
          expect(count(app, ScriptedRequest.order), 2);
        },
      );
    }

    test(
      'deleted while a take in one step puts its robot on the coordinator: not sent',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.onRequest = (request) {
          if (request.url.path == '/api/robot/') app.deleteKey();
        };
        expect(
          await app.take.execute(shown, network: app.network),
          isA<Err<TakeOutcome, TakeRefusal>>().having(
            (err) => err.failure,
            'refusal',
            isA<TakeRobotRefused>().having(
              (r) => r.failure,
              'failure',
              isA<TradeKeyMissingFailure>(),
            ),
          ),
        );
        expect(count(app, take), 0);
        expect(await app.allTrades(), isEmpty);
      },
    );

    for (final (label, change, refusal) in [
      (
        'deleted',
        (TradeHarness app) => app.deleteKey(),
        isA<GarageKeyMissingFailure>(),
      ),
    ]) {
      test(
        '$label: a new preparation of the order does not use the robot kept for it (second review of #126, n1)',
        () async {
          final (app, _) = await prepareOne();
          final reads = count(app, ScriptedRequest.order);
          change(app);
          expect(
            await app.take.prepare(
              await app.shownOrder(),
              network: app.network,
              orderChanged: false,
            ),
            isA<Err<PreparedTake, TakeRefusal>>().having(
              (err) => err.failure,
              'refusal',
              isA<TakeRobotRefused>().having(
                (r) => r.failure,
                'failure',
                refusal,
              ),
            ),
          );
          // The robot of the earlier key read nothing more.
          expect(count(app, ScriptedRequest.order), reads);
        },
      );
    }
  });

  group('the robot\'s read again at the confirmation (review of #126, I4)', () {
    final maker = switch (RobotHashId.parse(
      '0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0',
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    for (final (label, change) in <(String, Map<String, Object?>)>[
      ('bond size', {'bond_size': '4.00'}),
      ('amount', {'amount': '101.00000000'}),
      ('premium', {'premium': '2.50', 'premium_now': 2.5}),
      ('escrow duration', {'escrow_duration': 7200}),
      ('currency', {'currency': 1}),
      ('type', {'type': 0}),
      ('payment methods', {'payment_method': 'Wise'}),
      ('maker', {'maker_hash_id': maker.hex, 'maker_nick': maker.nickname}),
    ]) {
      test(
        'a $label changed since the read is refused, and the robot kept for a new preparation',
        () async {
          final (app, prepared) = await prepareOne();
          app.coordinator.robotView.addAll(change);
          expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
          expect(count(app, take), 0);
          expect(await app.allTrades(), isEmpty);
          app.coordinator.robotView.clear();
          expect(
            await app.take.prepare(
              await app.shownOrder(),
              network: app.network,
              orderChanged: false,
            ),
            isA<Ok<PreparedTake, TakeRefusal>>(),
          );
          expect(await bindings(app), 1);
        },
      );
    }
  });

  group('the robot\'s read against the book (review of #126, I4, m4)', () {
    final maker = switch (RobotHashId.parse(
      '0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0ddba11c0ffee5ca1ab1e0',
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    for (final (label, change, term)
        in <(String, Map<String, Object?>, TakeTerm?)>[
          ('type', {'type': 0}, null),
          ('currency', {'currency': 1}, null),
          ('amount', {'amount': '101.00000000'}, TakeTerm.amount),
          (
            'range',
            {
              'has_range': true,
              'amount': null,
              'min_amount': '50.00000000',
              'max_amount': '200.00000000',
            },
            null,
          ),
          (
            'payment methods',
            {'payment_method': 'Wise'},
            TakeTerm.paymentMethods,
          ),
          (
            'maker',
            {'maker_hash_id': maker.hex, 'maker_nick': maker.nickname},
            null,
          ),
        ]) {
      test(
        term == null
            ? 'a $label otherwise than the book\'s is refused'
            : 'a $label otherwise than the page\'s is prepared as a change, for the user to see (#319)',
        () async {
          final app = await TradeHarness.start();
          app.coordinator.robotView.addAll(change);
          final shown = await app.shownOrder();
          final prepared = await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          );
          if (term == null) {
            expect(prepared, refused<TakeOrderChanged>());
          } else {
            expect(
              prepared,
              isA<Ok<PreparedTake, TakeRefusal>>().having(
                (ok) => ok.value.changes,
                'changes',
                [TakeChangedFromShown(term, shown)],
              ),
            );
          }
          expect(count(app, take), 0);
        },
      );
    }

    test(
      'the robot\'s sats beyond the tolerance of the book\'s, each within it of the page\'s: prepared with nothing changed, the take going out on the robot\'s read (#319)',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        // The book 1.9 % above the page, the robot's read 1.8 % below it: 3.6 % apart, each within the tolerance of what the user saw.
        app.coordinator.satoshisNow = 108900;
        app.coordinator.robotView['satoshis_now'] = 104950;
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>().having(
            (ok) => ok.value.changes,
            'changes',
            isEmpty,
          ),
        );
        expect(count(app, take), 0);
      },
    );

    // A read of an order that is not public by a robot that takes no part in it is refused by the package itself (`CoordinatorOrder`): only a participant's read can show one.
    for (final (label, change)
        in <(String, Map<String, Object?> Function(RobotIdentity))>[
          (
            'a public order the robot is said to have taken',
            (robot) => {
              'is_participant': true,
              'is_taker': true,
              'taker': 8,
              'taker_hash_id': robot.hashId.hex,
              'taker_nick': robot.nickname,
              'is_buyer': true,
              'is_seller': false,
              'ur_nick': robot.nickname,
            },
          ),
          ('an order with a password', (_) => {'has_password': true}),
        ]) {
      test('$label is gone, and its robot is never used again', () async {
        final app = await TradeHarness.start();
        app.coordinator.robotView.addAll(change(app.robot(0)));
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          refused<TakeOrderGone>(),
        );
        app.coordinator.robotView.clear();
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      });
    }
  });

  group('the robot of a preparation (review of #126, I4, m1, m2, m3)', () {
    test(
      'a take refused after its confirmation: a new preparation takes a fresh robot',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.takesNotMade = true;
        expect(
          await app.take.confirm(prepared),
          isA<Ok<TakeOutcome, TakeRefusal>>().having(
            (ok) => ok.value,
            'outcome',
            isA<TakeNotMade>(),
          ),
        );
        app.coordinator.takesNotMade = false;
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'an order gone at the confirmation: the preparation is forgotten with its robot',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.takenByAnother();
        expect(await app.take.confirm(prepared), refused<TakeOrderGone>());
        expect(
          await app.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        expect(count(app, ScriptedRequest.order), 2);
        app.coordinator.backToPublic();
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'an order gone from the book at a new preparation: its robot is forgotten',
      () async {
        final (app, _) = await prepareOne();
        final shown = await app.shownOrder();
        app.coordinator.takenByAnother();
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          refused<TakeOrderGone>(),
        );
        app.coordinator.backToPublic();
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'a preparation, then a take in one step, then its confirmation: already traded, nothing more sent',
      () async {
        final (app, prepared) = await prepareOne();
        final record = TradeHarness.recordOf(await app.takeShown());
        final orderReads = count(app, ScriptedRequest.order);
        expect(
          await app.take.confirm(prepared),
          isA<Err<TakeOutcome, TakeRefusal>>().having(
            (err) => err.failure,
            'refusal',
            isA<TakeOrderAlreadyTraded>().having(
              (r) => r.record,
              'record',
              record,
            ),
          ),
        );
        expect(count(app, ScriptedRequest.order), orderReads);
        expect(count(app, take), 1);
        // Its robot was forgotten: once that trade is closed, a new preparation takes a third robot.
        expect(
          await app.records.closeTrade(record),
          isA<Ok<Object?, Object?>>(),
        );
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 3);
      },
    );

    test(
      'a confirmation behind a take in one step of the same order waits for it, and sends nothing',
      () async {
        final (app, prepared) = await prepareOne();
        final shown = await app.shownOrder();
        final orderReads = count(app, ScriptedRequest.order);
        final results = await Future.wait([
          app.take.execute(shown, network: app.network),
          app.take.confirm(prepared),
        ]);
        expect(results.first, isA<Ok<TakeOutcome, TakeRefusal>>());
        expect(results.last, refused<TakeOrderAlreadyTraded>());
        expect(count(app, ScriptedRequest.order), orderReads);
        expect(count(app, take), 1);
      },
    );

    test(
      'abandoned while the confirmation reads the order: the take is not sent',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.onRequest = (request) {
          if (request.url.path == '/api/order/' &&
              request.method == CoordinatorHttpMethod.get) {
            app.take.abandon(prepared);
          }
        };
        expect(
          await app.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        expect(count(app, take), 0);
        expect(await app.allTrades(), isEmpty);
      },
    );

    test(
      'the abandon of a preparation replaced by a newer one leaves the newer one',
      () async {
        final (app, first) = await prepareOne();
        final second = switch (await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        app.take.abandon(first);
        expect(
          await app.take.confirm(second),
          isA<Ok<TakeOutcome, TakeRefusal>>().having(
            (ok) => ok.value,
            'outcome',
            isA<TakeStarted>(),
          ),
        );
      },
    );

    test(
      'the abandon of a preparation refused at its confirmation forgets its robot',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.satoshisNow = 110107;
        expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
        app.take.abandon(prepared);
        app.coordinator.satoshisNow = ScriptedCoordinator.bookSats;
        expect(
          await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'a screen that leaves after a preparation that failed abandons the order: its robot is forgotten',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.failNext(
          ScriptedRequest.order,
          ScriptedFault.unreachable,
        );
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          refused<TakeCoordinatorUnreadable>(),
        );
        app.take.abandonOrder(shown, network: app.network);
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'abandoned while it reads the order: the preparation is gone, and its robot not kept',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.onRequest = (request) {
          if (request.url.path == '/api/order/') {
            app.take.abandonOrder(shown, network: app.network);
          }
        };
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          refused<TakePreparationGone>(),
        );
        app.coordinator.onRequest = null;
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
          isA<Ok<PreparedTake, TakeRefusal>>(),
        );
        expect(await bindings(app), 2);
      },
    );

    test(
      'one order prepared at a time: another order\'s forgets the first\'s robot',
      () async {
        final app = await TradeHarness.start();
        final coordinator = app.coordinator.coordinator;
        final first = switch (await app.robots.robotForNewTrade(
          app.network,
          coordinator,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        final second = switch (await app.robots.robotForNewTrade(
          app.network,
          coordinator,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        final takes = PreparedTakes()
          ..keepRobot(
            app.network,
            coordinator.shortAlias,
            42,
            first,
            garageRobot: null,
          );
        expect(takes.robotFor(app.network, coordinator.shortAlias, 42), first);
        takes.keepRobot(
          app.network,
          coordinator.shortAlias,
          43,
          second,
          garageRobot: null,
        );
        expect(takes.robotFor(app.network, coordinator.shortAlias, 42), isNull);
        expect(takes.robotFor(app.network, coordinator.shortAlias, 43), second);
        takes.releaseOrder(app.network, coordinator.shortAlias, 42);
        expect(takes.robotFor(app.network, coordinator.shortAlias, 43), second);
        takes.releaseOrder(app.network, coordinator.shortAlias, 43);
        expect(takes.robotFor(app.network, coordinator.shortAlias, 43), isNull);
      },
    );
  });

  test(
    'nothing is printed or logged through a preparation, its confirmation and an abandon',
    () async {
      final output = await captureKeyOutput(() async {
        final (app, first) = await prepareOne();
        app.take.abandon(first);
        final (other, second) = await prepareOne();
        await other.take.confirm(second);
        expect(app, isNotNull);
      });
      expect(
        output
            .trim()
            .split('\n')
            .where(
              (line) =>
                  line.trim().isNotEmpty &&
                  !line.contains('print capture works') &&
                  !line.contains('logger capture works'),
            ),
        isEmpty,
      );
    },
  );

  group('the review of #319: the fee, the amount, the description', () {
    test(
      'the taker fee read again otherwise than the page showed it is listed; the same, or none shown, lists nothing (C3)',
      () async {
        for (final (shownFee, listed) in <(double?, bool)>[
          (0.001, true),
          (0.00175, false),
          (null, false),
        ]) {
          final app = await TradeHarness.start();
          final shown = await app.shownOrder();
          final prepared = switch (await app.take.prepare(
            shown,
            network: app.network,
            shownTakerFee: shownFee,
            orderChanged: false,
          )) {
            Ok(:final value) => value,
            Err(:final failure) => fail('not prepared: $failure'),
          };
          expect(
            prepared.changes,
            listed ? [TakeChangedFromShown(TakeTerm.takerFee, shown)] : isEmpty,
            reason: '$shownFee',
          );
          expect(count(app, take), 0);
        }
      },
    );

    test(
      'an amount chosen within the range of the page and of the book, outside the range the robot read: refused as an amount out of the range, nothing taken (C2)',
      () async {
        final app = await TradeHarness.start(range: true);
        final shown = await app.shownOrder();
        app.coordinator.robotView['min_amount'] = '130.00000000';
        expect(
          await app.take.prepare(
            shown,
            network: app.network,
            amount: TakeAmount.tryCreate(120),
            orderChanged: false,
          ),
          refused<TakeAmountRefused>(),
        );
        expect(count(app, take), 0);
        expect(await app.allTrades(), isEmpty);
      },
    );

    test(
      'a description given, changed or taken away between two reads is listed (R2)',
      () async {
        final none = await preparedTake();
        final one = await preparedTake(description: 'Revolut only.');
        final other = await preparedTake(description: 'Pay first.');
        expect(TakeChanges.afterRead(none, one), [
          TakeChangedFromRead(TakeTerm.description, none),
        ]);
        expect(TakeChanges.afterRead(one, other), [
          TakeChangedFromRead(TakeTerm.description, one),
        ]);
        expect(TakeChanges.afterRead(one, none), [
          TakeChangedFromRead(TakeTerm.description, one),
        ]);
        expect(TakeChanges.afterRead(one, one), isEmpty);
      },
    );
  });

  group(
    'TakeChanges.afterRead: a read made again, compared with the read shown (#319)',
    () {
      test('the same read: nothing changed', () async {
        expect(
          TakeChanges.afterRead(await preparedTake(), await preparedTake()),
          isEmpty,
        );
      });

      test('another taker fee alone: the taker fee', () async {
        final before = await preparedTake();
        expect(TakeChanges.afterRead(before, await preparedTake(fee: 0.002)), [
          TakeChangedFromRead(TakeTerm.takerFee, before),
        ]);
      });

      test(
        'sats moved beyond the tolerance: the sats; within it: nothing',
        () async {
          final before = await preparedTake();
          final sats = before.order.satoshisNow?.value.toInt() ?? 0;
          final far = await preparedTake(
            changes: {'satoshis_now': (sats * 1.03).round()},
          );
          final near = await preparedTake(
            changes: {'satoshis_now': (sats * 1.01).round()},
          );
          expect(TakeChanges.afterRead(before, far).map((c) => c.term), [
            TakeTerm.sats,
          ]);
          expect(TakeChanges.afterRead(before, near), isEmpty);
        },
      );

      test('another expiry alone: the expiry', () async {
        final read = await preparedTake();
        final later = await preparedTake(
          changes: {
            'expires_at': read.order.expiresAt
                .add(const Duration(hours: 1))
                .toIso8601String(),
          },
        );
        expect(TakeChanges.afterRead(read, later).map((c) => c.term), [
          TakeTerm.expiry,
        ]);
      });

      test(
        'the sats of a read made again are said against where the user saw them: the page\'s while no change of the sats was listed (#323)',
        () async {
          final pageRead = await preparedTake();
          final page =
              PublicOrder.ofRead(pageRead.order) ??
              (throw StateError('not a public order'));
          final sats = pageRead.order.satoshisNow?.value.toInt() ?? 0;
          // The read shown within the tolerance of the page, the page's sats seen; the new read within the tolerance of the read shown, beyond it from the page.
          final before = await preparedTake(
            changes: {'satoshis_now': (sats * 1.019).round()},
            satsSeen: SatsSeenOnPage(page),
          );
          final after = await preparedTake(
            changes: {'satoshis_now': (sats * 1.038).round()},
          );
          expect(TakeChanges.afterRead(before, after), [
            TakeChangedFromShown(TakeTerm.sats, page),
          ]);
          // Within the tolerance of the page: nothing said.
          final near = await preparedTake(
            changes: {'satoshis_now': (sats * 0.99).round()},
          );
          expect(TakeChanges.afterRead(before, near), isEmpty);
        },
      );

      test(
        'the sats seen on a read shown with their change: a read within the tolerance of it says nothing and keeps them; one beyond it says them against that read (#323)',
        () async {
          final pageRead = await preparedTake();
          final page =
              PublicOrder.ofRead(pageRead.order) ??
              (throw StateError('not a public order'));
          final sats = pageRead.order.satoshisNow?.value.toInt() ?? 0;
          final change = TakeChangedFromShown(TakeTerm.sats, page);
          final listed = (sats * 1.05).round();
          final first = await preparedTake(
            changes: {'satoshis_now': listed},
            takeChanges: [change],
          );
          final second = await preparedTake(
            changes: {'satoshis_now': (listed * 1.019).round()},
            takeChanges: [change],
            satsSeen: SatsSeenOnRead(first),
          );
          expect(TakeChanges.afterRead(first, second), isEmpty);
          expect(
            TakeChanges.satsSeen(
              page,
              second.order,
              second.terms,
              [change],
              amount: second.amount,
              previous: first,
              orderChanged: false,
            ),
            SatsSeenOnRead(first),
          );
          // By small steps past the tolerance of the sats seen: said, against the read that showed them.
          final third = await preparedTake(
            changes: {'satoshis_now': (listed * 1.038).round()},
            takeChanges: [change],
          );
          expect(TakeChanges.afterRead(second, third), [
            TakeChangedFromRead(TakeTerm.sats, first),
          ]);
          expect(
            TakeChanges.satsSeen(
              page,
              third.order,
              third.terms,
              [change],
              amount: third.amount,
              previous: second,
              orderChanged: false,
            ),
            const SatsSeenOwn(),
          );
        },
      );

      test(
        'payment methods or a description that differ only by what is drawn as nothing are no change; ones that read otherwise are (#323)',
        () async {
          final methods = await preparedTake(
            changes: {'payment_method': 'Revolut Wise'},
          );
          final page =
              PublicOrder.ofRead(methods.order) ??
              (throw StateError('not a public order'));
          Future<PreparedTake> readAs(String text) =>
              preparedTake(changes: {'payment_method': text});
          // Drawn as nothing, the same methods recognised: no change, at the first read as between two reads.
          for (final invisible in const [
            'Revolut\u200B Wise',
            'Revolut Wise\u2060',
          ]) {
            final same = await readAs(invisible);
            expect(
              TakeChanges.afterRead(methods, same),
              isEmpty,
              reason: invisible,
            );
            expect(
              TakeChanges.ofFirstRead(page, same.order, same.terms),
              isEmpty,
              reason: invisible,
            );
          }
          // Another method, or a mark drawn as nothing inside a name, which takes it off the page's methods and its reversible payments' warning (security review of PR 329, R1): a change, at the first read as between two reads.
          for (final otherwise in const [
            'Revolut Wise Zelle',
            'Revo\u00ADlut Wise',
            'Revo\u200Blut Wise',
          ]) {
            final other = await readAs(otherwise);
            expect(TakeChanges.afterRead(methods, other), [
              TakeChangedFromRead(TakeTerm.paymentMethods, methods),
            ], reason: otherwise);
            expect(
              TakeChanges.ofFirstRead(page, other.order, other.terms),
              [TakeChangedFromShown(TakeTerm.paymentMethods, page)],
              reason: otherwise,
            );
          }
          expect(
            (await readAs(
              'Revo\u00ADlut Wise',
            )).order.paymentMethods.hasReversible,
            isNot(methods.order.paymentMethods.hasReversible),
          );
          final words = await preparedTake(description: 'Revolut only.');
          final hidden = await preparedTake(description: 'Revolut\u200B only.');
          final none = await preparedTake();
          final blank = await preparedTake(description: '\u200B\u3164');
          expect(TakeChanges.afterRead(words, hidden), isEmpty);
          expect(TakeChanges.afterRead(none, blank), isEmpty);
          expect(TakeChanges.afterRead(blank, none), isEmpty);
          expect(TakeChanges.afterRead(blank, words), [
            TakeChangedFromRead(TakeTerm.description, blank),
          ]);
        },
      );
    },
  );

  group('the confirmation compares what is shown (#323)', () {
    test(
      'payment methods and a description read again otherwise only by what is drawn as nothing: taken',
      () async {
        final (app, prepared) = await prepareOne();
        app.coordinator.robotView['payment_method'] =
            'Revolut\u200B Instant SEPA';
        app.coordinator.description =
            'Revolut only,\u2060 no notes in the transfer.';
        expect(
          await app.take.confirm(prepared),
          isA<Ok<TakeOutcome, TakeRefusal>>().having(
            (ok) => ok.value,
            'outcome',
            isA<TakeStarted>(),
          ),
        );
        expect(count(app, take), 1);
      },
    );

    test(
      'payment methods or a description read again otherwise to the eye: refused, read again, and shown',
      () async {
        for (final (term, change) in <(TakeTerm, void Function(TradeHarness))>[
          (
            TakeTerm.paymentMethods,
            (app) => app.coordinator.robotView['payment_method'] = 'Wise',
          ),
          (
            TakeTerm.description,
            (app) => app.coordinator.description = 'Now pay first.',
          ),
        ]) {
          final (app, prepared) = await prepareOne();
          change(app);
          expect(
            await app.take.confirm(prepared),
            refused<TakeOrderChanged>(),
            reason: '$term',
          );
          expect(count(app, take), 0, reason: '$term');
          final again = switch (await app.take.prepare(
            await app.shownOrder(),
            network: app.network,
            previous: prepared,
            orderChanged: false,
          )) {
            Ok(:final value) => value,
            Err(:final failure) => fail('$failure'),
          };
          expect(
            TakeChanges.afterRead(prepared, again).map((c) => c.term),
            contains(term),
            reason: '$term',
          );
        }
      },
    );
  });

  test(
    '« Go back »: the read given up can no longer be confirmed, nothing sent, its robot kept for the next read of the order (#324, security review of PR 329, R4)',
    () async {
      final (app, prepared) = await prepareOne();
      final requests = app.coordinator.requests.length;
      app.take.goBack(prepared);
      expect(app.take.externalRobotOf(prepared), isNull);
      expect(await app.take.confirm(prepared), refused<TakePreparationGone>());
      expect(app.coordinator.requests, hasLength(requests));
      expect(count(app, take), 0);
      // Read again with the same robot: none made, none bound.
      final robots = count(app, ScriptedRequest.robot);
      expect(
        await app.take.prepare(
          await app.shownOrder(),
          network: app.network,
          orderChanged: false,
        ),
        isA<Ok<PreparedTake, TakeRefusal>>(),
      );
      expect(count(app, ScriptedRequest.robot), robots);
      expect(await bindings(app), 1);
    },
  );

  test(
    'the premium of an order priced in sats moved by small steps: said from the page once past the tolerance, though within that of the read shown (the fallback of afterRead, security review of PR 329, R3)',
    () async {
      final app = await TradeHarness.start();
      app.coordinator.explicitSatoshis = 106900;
      final shown = await app.shownOrder();
      // The page's premium 2 %; the read shown at 3.9 % (a factor of 1.0186 against the page: within the tolerance), then 5.8 % (1.0373 against the page, 1.0183 against the read shown).
      app.coordinator.robotView['premium_now'] = 3.9;
      final first = switch (await app.take.prepare(
        shown,
        network: app.network,
        orderChanged: false,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(first.changes, isEmpty);
      // Refused at the confirmation for another reason, then read again.
      app.coordinator.description = 'Now pay first.';
      expect(await app.take.confirm(first), refused<TakeOrderChanged>());
      app.coordinator.robotView['premium_now'] = 5.8;
      final second = switch (await app.take.prepare(
        shown,
        network: app.network,
        previous: first,
        orderChanged: false,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(second.changes, [TakeChangedFromShown(TakeTerm.premium, shown)]);
      expect(TakeChanges.afterRead(first, second), [
        TakeChangedFromShown(TakeTerm.premium, shown),
        TakeChangedFromRead(TakeTerm.description, first),
      ]);
    },
  );

  group('the confirmation held to the sats the user saw (#323)', () {
    const page = ScriptedCoordinator.bookSats;
    // Within the tolerance of the page (+1.87 %), then within the tolerance of that read (+1.84 %): 3.7 % from the page.
    final near = (page * 1.0187).round();
    final drifted = (near * 1.0184).round();
    PreparedTake ok(Result<PreparedTake, TakeRefusal> result) =>
        switch (result) {
          Ok(:final value) => value,
          Err(:final failure) => fail('not prepared: $failure'),
        };

    test(
      'no change of the sats listed: the page\'s seen, and a read at the confirmation beyond them refused, though within the tolerance of the read',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.robotView['satoshis_now'] = near;
        final prepared = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        expect(prepared.changes, isEmpty);
        expect(prepared.satsSeen, SatsSeenOnPage(shown));
        expect(prepared.seenSats?.value.toInt(), page);
        app.coordinator.robotView['satoshis_now'] = drifted;
        expect(await app.take.confirm(prepared), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
        // Read again from the read shown, as the take's screen does: the sats said against the page, then seen on that read, and taken there.
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: prepared,
            orderChanged: false,
          ),
        );
        expect(TakeChanges.afterRead(prepared, again), [
          TakeChangedFromShown(TakeTerm.sats, shown),
        ]);
        expect(again.satsSeen, const SatsSeenOwn());
        expect(
          await app.take.confirm(again),
          isA<Ok<TakeOutcome, TakeRefusal>>(),
        );
        expect(count(app, take), 1);
        expect(await bindings(app), 1);
      },
    );

    test(
      'a change of the sats shown: the read\'s seen, the confirmation held within the tolerance of them',
      () async {
        for (final (moved, taken) in const [(1.019, true), (1.03, false)]) {
          final app = await TradeHarness.start();
          final shown = await app.shownOrder();
          final listed = (page * 1.05).round();
          app.coordinator.robotView['satoshis_now'] = listed;
          final prepared = ok(
            await app.take.prepare(
              shown,
              network: app.network,
              orderChanged: false,
            ),
          );
          expect(prepared.changes.map((c) => c.term), [TakeTerm.sats]);
          expect(prepared.satsSeen, const SatsSeenOwn());
          expect(prepared.seenSats?.value.toInt(), listed);
          app.coordinator.robotView['satoshis_now'] = (listed * moved).round();
          final confirmed = await app.take.confirm(prepared);
          expect(
            confirmed,
            taken
                ? isA<Ok<TakeOutcome, TakeRefusal>>()
                : refused<TakeOrderChanged>(),
            reason: '$moved',
          );
          expect(count(app, take), taken ? 1 : 0, reason: '$moved');
        }
      },
    );

    test(
      'a preparation gone, read again from the read shown: the page\'s sats still seen',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.robotView['satoshis_now'] = near;
        final prepared = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        app.take.abandon(prepared);
        expect(
          await app.take.confirm(prepared),
          refused<TakePreparationGone>(),
        );
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: prepared,
            orderChanged: false,
          ),
        );
        expect(TakeChanges.afterRead(prepared, again), isEmpty);
        expect(again.satsSeen, SatsSeenOnPage(shown));
        app.coordinator.robotView['satoshis_now'] = drifted;
        expect(await app.take.confirm(again), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
      },
    );

    test(
      'the row of information after « The order changed. » is the figure accepted: the line says 106,900 → 107,434, and the take is held within the tolerance of 107,434, never sent at 104,869 (#331)',
      () async {
        // The example of #331: 104,869 is −1.9 % of the page's 106,900, −2.4 % of the 107,434 just shown.
        expect(page, 106900);
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        final first = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        expect(first.satsSeen, SatsSeenOnPage(shown));
        // Beyond the tolerance at the confirmation: the order changed, read again.
        app.coordinator.robotView['satoshis_now'] = 110000;
        expect(await app.take.confirm(first), refused<TakeOrderChanged>());
        app.coordinator.robotView['satoshis_now'] = 107434;
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: first,
            orderChanged: true,
          ),
        );
        // Within the tolerance of the page: the dialog says the sats as information, 106,900 → 107,434.
        final listed = TakeChanges.listed(
          again,
          previous: first,
          orderChanged: true,
        );
        expect(listed, [TakeChangedFromShown(TakeTerm.sats, shown)]);
        expect(TakeChanges.afterRead(first, again), isEmpty);
        // « Continue » accepts 107,434: the confirmation is held to it.
        expect(again.satsSeen, const SatsSeenOwn());
        expect(again.seenSats?.value.toInt(), 107434);
        app.coordinator.robotView['satoshis_now'] = 104869;
        expect(await app.take.confirm(again), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
        // Read again once more: 104,869 said against 107,434, the figure accepted, and taken there.
        final third = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: again,
            orderChanged: true,
          ),
        );
        expect(TakeChanges.listed(third, previous: again, orderChanged: true), [
          TakeChangedFromRead(TakeTerm.sats, again),
        ]);
        expect(third.seenSats?.value.toInt(), 104869);
        expect(
          await app.take.confirm(third),
          isA<Ok<TakeOutcome, TakeRefusal>>(),
        );
        expect(count(app, take), 1);
      },
    );

    test(
      'within the tolerance of the figure accepted, the take goes on: 107,434 shown, 109,300 at the confirmation (+1.7 % of it, +2.2 % of the page\'s 106,900, refused there) (#331)',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        final first = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        app.coordinator.robotView['satoshis_now'] = 110000;
        expect(await app.take.confirm(first), refused<TakeOrderChanged>());
        app.coordinator.robotView['satoshis_now'] = 107434;
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: first,
            orderChanged: true,
          ),
        );
        // Beyond the tolerance of the page (106,900 + 2 % = 109,038), within that of the figure accepted (107,434 + 2 % = 109,583): held to the page's sats, the take would be refused here.
        app.coordinator.robotView['satoshis_now'] = 109300;
        expect(
          await app.take.confirm(again),
          isA<Ok<TakeOutcome, TakeRefusal>>(),
        );
        expect(count(app, take), 1);
      },
    );

    test(
      'the order changed with another term listed and the sats moved within the tolerance, not shown: the sats seen do not move, and the confirmation stays held to the page (#331)',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        final first = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        app.coordinator.robotView['satoshis_now'] = 110000;
        expect(await app.take.confirm(first), refused<TakeOrderChanged>());
        // Read again: the payment methods changed, and the sats moved +1.8 % from the page, within the tolerance.
        app.coordinator.robotView['payment_method'] = 'Wise';
        app.coordinator.robotView['satoshis_now'] = 108800;
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: first,
            orderChanged: true,
          ),
        );
        // The dialog lists the payment methods only: the sats are not shown, so « Continue » accepts no new figure of them.
        final listed = TakeChanges.listed(
          again,
          previous: first,
          orderChanged: true,
        );
        expect(listed.map((change) => change.term), [TakeTerm.paymentMethods]);
        expect(again.satsSeen, SatsSeenOnPage(shown));
        expect(again.seenSats?.value.toInt(), 106900);
        // 110,300: +1.4 % of the read never shown, +3.2 % of the page's 106,900. Never sent.
        app.coordinator.robotView['satoshis_now'] = 110300;
        expect(await app.take.confirm(again), refused<TakeOrderChanged>());
        expect(count(app, take), 0);
        // Read again once more: the sats said against the page, the figure the user saw.
        final third = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: again,
            orderChanged: true,
          ),
        );
        expect(TakeChanges.listed(third, previous: again, orderChanged: true), [
          TakeChangedFromShown(TakeTerm.sats, shown),
        ]);
      },
    );

    test(
      'a preparation gone, read again: no row of information is shown, and the sats seen do not move (#331)',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        app.coordinator.robotView['satoshis_now'] = 107434;
        final first = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        app.take.abandon(first);
        expect(await app.take.confirm(first), refused<TakePreparationGone>());
        final again = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: first,
            orderChanged: false,
          ),
        );
        expect(
          TakeChanges.listed(again, previous: first, orderChanged: false),
          isEmpty,
        );
        expect(again.satsSeen, SatsSeenOnPage(shown));
        expect(again.seenSats?.value.toInt(), 106900);
      },
    );

    test(
      'a read made again within the tolerance of the sats seen on an earlier read keeps them: small steps never add up',
      () async {
        final app = await TradeHarness.start();
        final shown = await app.shownOrder();
        final listed = (page * 1.05).round();
        app.coordinator.robotView['satoshis_now'] = listed;
        final first = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        // Within the tolerance of the sats seen, and another description: refused at the confirmation, read again.
        app.coordinator.robotView['satoshis_now'] = (listed * 1.019).round();
        app.coordinator.description = 'Now pay first.';
        expect(await app.take.confirm(first), refused<TakeOrderChanged>());
        final second = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: first,
            orderChanged: false,
          ),
        );
        expect(TakeChanges.afterRead(first, second).map((c) => c.term), [
          TakeTerm.description,
        ]);
        expect(second.satsSeen, SatsSeenOnRead(first));
        // Within the tolerance of the second read, beyond that of the first: refused, then said against the first.
        app.coordinator.robotView['satoshis_now'] = (listed * 1.038).round();
        expect(await app.take.confirm(second), refused<TakeOrderChanged>());
        final third = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            previous: second,
            orderChanged: false,
          ),
        );
        expect(TakeChanges.afterRead(second, third), [
          TakeChangedFromRead(TakeTerm.sats, first),
        ]);
        expect(
          await app.take.confirm(third),
          isA<Ok<TakeOutcome, TakeRefusal>>(),
        );
        expect(count(app, take), 1);
      },
    );

    test(
      'no sats on the page: the change of the sats listed, the read\'s seen',
      () async {
        final app = await TradeHarness.start();
        app.coordinator.bookView['satoshis_now'] = null;
        final shown = await app.shownOrder();
        expect(shown.satoshisNow, isNull);
        app.coordinator.bookView.clear();
        final prepared = ok(
          await app.take.prepare(
            shown,
            network: app.network,
            orderChanged: false,
          ),
        );
        expect(prepared.changes.map((c) => c.term), [TakeTerm.sats]);
        expect(prepared.satsSeen, const SatsSeenOwn());
        expect(prepared.seenSats, isNotNull);
        expect(
          await app.take.confirm(prepared),
          isA<Ok<TakeOutcome, TakeRefusal>>(),
        );
      },
    );

    test('a read shown of another order is a bug of the caller', () async {
      final app = await TradeHarness.start();
      final other = await TradeHarness.start(orderId: 43);
      final shown = await app.shownOrder();
      final elsewhere = ok(
        await other.take.prepare(
          await other.shownOrder(),
          network: other.network,
          orderChanged: false,
        ),
      );
      await expectLater(
        app.take.prepare(
          shown,
          network: app.network,
          previous: elsewhere,
          orderChanged: false,
        ),
        throwsArgumentError,
      );
    });
  });
}
