import 'dart:async';

import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/trade/make_price_check.dart';
import 'package:p2p/src/domain/trade/take_changes.dart';
import 'package:p2p/src/domain/trade/taken_price_check.dart';
import 'package:p2p/src/domain/trade/trade_take.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart' show TradeRole;
import 'package:p2p/src/presentation/take_order_cubit.dart';
import 'package:test/test.dart';

import 'support/fakes.dart' show bookOrder, parseOrders;
import 'support/prepared_takes.dart';
import 'support/trade_screens.dart';

/// The comparison of the read with the Bull wallet's price in `TakeOrderCubit` (#249, slice 4; design note `docs/design/phase-3-taken-order-price-check.md` § 8, point 4): read once the order is read and before the read is ready (#319), at most once per 3 minutes per currency, again at « Retry », which « Continue » waits for, never checked again at the confirmation; and what there is to read before the take.
///
/// The read of the tests is the book's order 42 on temple, 100 EUR for 106,900 sats at +2 %: the coordinator's price without the premium is 1e10 / 106,900 / 1.02 = 91,711.15… EUR/BTC.
void main() {
  late PreparedTake read;
  late PreparedTake readUsd;
  late PreparedTake readFree;
  late PreparedTake readOutOfBounds;
  late PublicOrder order;

  setUpAll(() async {
    read = await preparedTake();
    readUsd = await preparedTake(changes: {'currency': 1});
    readFree = await preparedTake(changes: {'premium': '-100.00'});
    // 0.01 EUR for 1,000 BTC: a price of 0.00001 EUR/BTC, below the lowest a coordinator can give (`TradePriceBounds.lowest`), at a premium of +2 %.
    readOutOfBounds = await preparedTake(
      changes: {'amount': '0.01000000', 'satoshis_now': 100000000000},
    );
    order = (await parseOrders([bookOrder(id: 42, type: 1)])).single;
  });

  test('the price of the read of the tests', () {
    expect(
      TakenPriceCheck.coordinatorPrice(read.terms),
      closeTo(1e10 / 106900 / 1.02, 1e-6),
    );
  });

  group('TakeOrderCubit and the Bull wallet\'s price', () {
    late _Prices prices;
    late _Take take;
    late DateTime clock;
    late TakeOrderCubit cubit;

    TakeOrderCubit build({bool wallet = true, MakePriceMemory? memory}) {
      final built = TakeOrderCubit(
        order,
        RobosatsNetwork.mainnet,
        take.calls,
        (_) async => const Ok(true),
        checkPrice: wallet ? prices.check : null,
        now: () => clock,
        prices: memory,
      );
      addTearDown(built.close);
      return built;
    }

    /// What the dialog would say of the comparison, once the read is ready.
    TakenPriceShown shown() => (cubit.state as TakeReady).priceShown;

    setUp(() {
      prices = _Prices();
      take = _Take([Ok(read)]);
      clock = DateTime.utc(2026, 11, 25, 9);
      cubit = build();
    });

    test(
      'nothing is read when the page opens; the price is read once the order is read, before the read is ready: « Take Order » busy meanwhile (#319)',
      () async {
        await pumpEventQueue();
        expect(prices.asked, isEmpty);
        final preparing = take.preparing = Completer();
        prices.held = Completer();
        unawaited(cubit.take());
        await pumpEventQueue();
        expect(cubit.state, isA<TakePreparing>());
        expect(prices.asked, isEmpty);
        preparing.complete(Ok(read));
        await pumpEventQueue();
        expect(prices.asked, hasLength(1));
        // The verdict not known yet: still preparing, nothing ready to show or send.
        expect(cubit.state, isA<TakePreparing>());
        prices.held?.complete();
        await pumpEventQueue();
        expect(cubit.state, isA<TakeReady>());
      },
    );

    test(
      'once the order is read: the coordinator\'s price without the premium, of the terms, in their currency',
      () async {
        await cubit.take();
        final (currency, price) = prices.asked.single;
        expect(currency, read.terms.currency);
        expect(price, TakenPriceCheck.coordinatorPrice(read.terms));
        final state = cubit.state as TakeReady;
        expect(identical(state.prepared, read), isTrue);
        expect(state.price, isA<TakePriceChecked>());
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'a price 20 % below for a buyer: the red alert « far below »',
      () async {
        prices.rate = P2pWalletRateRead(91711.15 * 1.25);
        await cubit.take();
        expect(read.terms.role, TradeRole.buyer);
        expect(shown(), TakenPriceShown.farBelow);
      },
    );

    test(
      'compared on the terms the take is sent on, never on the read\'s `price_now`',
      () async {
        final odd = await preparedTake(changes: {'price_now': 50000.0});
        take = _Take([Ok(odd)]);
        cubit = build();
        await cubit.take();
        expect(prices.asked.single.$2, closeTo(1e10 / 106900 / 1.02, 1e-6));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test('no wallet\'s port lent: nothing compared, nothing read', () async {
      cubit = build(wallet: false);
      await cubit.take();
      final state = cubit.state as TakeReady;
      expect(state.price, isA<TakePriceNone>());
      expect(shown(), TakenPriceShown.nothing);
    });

    test(
      'a premium of −100 %: « Price not usable », its own sentence, nothing read, no « Retry » to offer (it reads nothing either); « Continue » still sends the take (#270, Q9)',
      () async {
        take = _Take([Ok(readFree)]);
        cubit = build();
        await cubit.take();
        expect(prices.asked, isEmpty);
        expect(TakenPriceCheck.coordinatorPrice(readFree.terms), isNull);
        final state = cubit.state as TakeReady;
        expect(state.price, isA<TakePriceUnusable>());
        expect(state.price.shownCheck, isNull);
        expect(shown(), TakenPriceShown.unusable);
        expect(state.somethingToRead, isTrue);
        await cubit.retryPrice();
        expect(prices.asked, isEmpty);
        expect(shown(), TakenPriceShown.unusable);
        // Never a lock.
        await cubit.confirm();
        expect(take.confirmed, hasLength(1));
      },
    );

    test(
      'a price out of bounds, at an ordinary premium: « Price not usable » as for a premium of −100 %, nothing read, no « Retry »; « Continue » still sends the take (#270, Q9)',
      () async {
        expect(readOutOfBounds.terms.premium.percent, 2);
        expect(TakenPriceCheck.coordinatorPrice(readOutOfBounds.terms), isNull);
        take = _Take([Ok(readOutOfBounds)]);
        cubit = build();
        await cubit.take();
        expect(prices.asked, isEmpty);
        final state = cubit.state as TakeReady;
        expect(state.price, isA<TakePriceUnusable>());
        expect(state.price.shownCheck, isNull);
        expect(shown(), TakenPriceShown.unusable);
        expect(state.somethingToRead, isTrue);
        await cubit.retryPrice();
        expect(prices.asked, isEmpty);
        expect(shown(), TakenPriceShown.unusable);
        // Never a lock.
        await cubit.confirm();
        expect(take.confirmed, hasLength(1));
      },
    );

    test(
      'at most one read per 3 minutes per currency: taken again within them, compared from the last read',
      () async {
        await cubit.take();
        cubit.back();
        clock = clock.add(const Duration(minutes: 2, seconds: 59));
        await cubit.take();
        expect(prices.asked, hasLength(1));
        expect((cubit.state as TakeReady).price, isA<TakePriceChecked>());
        cubit.back();
        clock = clock.add(const Duration(seconds: 1));
        await cubit.take();
        expect(prices.asked, hasLength(2));
      },
    );

    test(
      'the last read kept is the price, compared again with a new read\'s price',
      () async {
        await cubit.take();
        cubit.back();
        // The same Bull wallet's price, a coordinator's price now 20 % higher: red for a buyer, nothing read.
        final dearer = await preparedTake(changes: {'satoshis_now': 89083});
        take.prepared = [Ok(dearer)];
        await cubit.take();
        expect(prices.asked, hasLength(1));
        expect(shown(), TakenPriceShown.against);
      },
    );

    test('another currency is read anew', () async {
      take.prepared = [Ok(read), Ok(readUsd)];
      await cubit.take();
      cubit.back();
      await cubit.take();
      expect(prices.asked.map((asked) => asked.$1.code), ['EUR', 'USD']);
    });

    test(
      '« Retry » reads again at once, « Price not checked » still drawn meanwhile; the take is not sent while it reads',
      () async {
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        prices.rate = P2pWalletRateRead(91711);
        prices.held = Completer();
        unawaited(cubit.retryPrice());
        await pumpEventQueue();
        expect(prices.asked, hasLength(2));
        expect((cubit.state as TakeReady).price, isA<TakePriceReading>());
        expect(shown(), TakenPriceShown.unverified);
        // A second « Retry » meanwhile reads nothing more, and « Continue » sends nothing.
        await Future.wait([cubit.retryPrice(), pumpEventQueue()]);
        await cubit.confirm();
        expect(prices.asked, hasLength(2));
        expect(take.confirmed, isEmpty);
        prices.held?.complete();
        await pumpEventQueue();
        expect(shown(), TakenPriceShown.nothing);
        await cubit.confirm();
        expect(take.confirmed, hasLength(1));
      },
    );

    test(
      'a read that ends in an error (a bug, not a failure the service answers) is « Price not checked », the error reported to the zone with its stack: « Take Order » no longer waits on it, « Retry » reads again (#270)',
      () async {
        final bug = StateError('a bug of the read');
        prices
          ..error = bug
          ..held = Completer();
        final reported = <(Object, StackTrace)>[];
        // The take started in a zone of the test's, which receives what the cubit reports.
        runZonedGuarded(
          () => unawaited(cubit.take()),
          (error, stack) => reported.add((error, stack)),
        );
        await pumpEventQueue();
        expect(reported, isEmpty);
        expect(cubit.state, isA<TakePreparing>());
        prices.held?.complete();
        await pumpEventQueue();
        final state = cubit.state as TakeReady;
        expect(state.price, isA<TakePriceChecked>());
        expect(state.price.shownCheck, isA<MakePriceUnverified>());
        expect(shown(), TakenPriceShown.unverified);
        // Reported once, as thrown, with the stack of the read that threw.
        expect(reported, hasLength(1));
        expect(reported.single.$1, same(bug));
        expect(
          '${reported.single.$2}',
          contains('take_order_price_cubit_test.dart'),
        );
        prices
          ..error = null
          ..held = null;
        await cubit.retryPrice();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'a slow read that answers after a newer one does not replace it: the read that started last is the one kept (#270)',
      () async {
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        // « Retry » a minute later starts a read of a price 25 % above the coordinator's, which answers slowly.
        clock = clock.add(const Duration(minutes: 1));
        prices
          ..rate = P2pWalletRateRead(91711.15 * 1.25)
          ..held = Completer();
        final slow = prices.held;
        unawaited(cubit.retryPrice());
        await pumpEventQueue();
        cubit.back();
        // Two minutes later the first read is 3 minutes old: « Take Order » reads anew, a price within the threshold, which answers at once.
        clock = clock.add(const Duration(minutes: 2));
        prices
          ..rate = P2pWalletRateRead(91711)
          ..held = null;
        await cubit.take();
        expect(prices.asked, hasLength(3));
        expect(shown(), TakenPriceShown.nothing);
        // The slow read answers now, its price older than the one kept.
        slow?.complete();
        await pumpEventQueue();
        cubit.back();
        await cubit.take();
        expect(prices.asked, hasLength(3));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'the age of a read counts from its answer (#270): a read that took 10 s is compared again until 3 minutes after it answered',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        final slow = prices.held = Completer();
        unawaited(cubit.take());
        await pumpEventQueue();
        clock = clock.add(const Duration(seconds: 10));
        slow.complete();
        await pumpEventQueue();
        expect(cubit.state, isA<TakeReady>());
        await cubit.close();
        prices.held = null;
        // 3 minutes and 9 seconds after the read started, 2 minutes and 59 seconds after its answer.
        clock = clock.add(const Duration(minutes: 2, seconds: 59));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(1));
        await cubit.close();
        clock = clock.add(const Duration(seconds: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
      },
    );

    test(
      'a successful « Retry » replaces the « Price not checked » the pages share (#270): the next page compares from it, nothing read',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        await cubit.close();
        // Another page a minute later: the shared « Price not checked », nothing read; its « Retry » reads the price of the day.
        clock = clock.add(const Duration(minutes: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(1));
        expect(shown(), TakenPriceShown.unverified);
        prices.rate = P2pWalletRateRead(91711);
        await cubit.retryPrice();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
        await cubit.close();
        clock = clock.add(const Duration(minutes: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'the phone\'s clock set back an hour (#270): the read kept before is no longer compared, a fresh read is made and kept',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        prices.rate = P2pWalletRateRead(91711.15 * 1.25);
        await cubit.take();
        expect(shown(), TakenPriceShown.farBelow);
        await cubit.close();
        clock = clock.subtract(const Duration(hours: 1));
        prices.rate = P2pWalletRateRead(91711);
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
        await cubit.close();
        clock = clock.add(const Duration(minutes: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'a successful « Retry » after the phone\'s clock was set back is kept (#270): the next page compares from it, nothing read',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        clock = clock.subtract(const Duration(hours: 1));
        prices.rate = P2pWalletRateRead(91711);
        await cubit.retryPrice();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
        await cubit.close();
        clock = clock.add(const Duration(minutes: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'the clock set back while a read runs (#270): a page that reads after it is the read kept, never the slow read that started before it',
      () async {
        final memory = MakePriceMemory();
        final first = cubit = build(memory: memory);
        prices
          ..rate = P2pWalletRateRead(91711.15 * 1.25)
          ..held = Completer();
        final slow = prices.held;
        unawaited(first.take());
        await pumpEventQueue();
        // The clock set back an hour; another page reads the price of the day, at once.
        clock = clock.subtract(const Duration(hours: 1));
        prices
          ..rate = P2pWalletRateRead(91711)
          ..held = null;
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
        await cubit.close();
        // The first page's read answers now, its price from before.
        clock = clock.add(const Duration(seconds: 5));
        slow?.complete();
        await pumpEventQueue();
        await first.close();
        clock = clock.add(const Duration(minutes: 1));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'one memory for the whole feature (#270): a second page taken within 3 minutes compares from the first page\'s read, even once that page is left; 3 minutes after that read, it reads anew',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        prices.rate = P2pWalletRateRead(91711.15 * 1.25);
        await cubit.take();
        expect(prices.asked, hasLength(1));
        await cubit.close();
        clock = clock.add(const Duration(minutes: 2, seconds: 59));
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(1));
        expect(shown(), TakenPriceShown.farBelow);
        await cubit.close();
        clock = clock.add(const Duration(seconds: 1));
        prices.rate = P2pWalletRateRead(91711);
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(2));
        expect(shown(), TakenPriceShown.nothing);
      },
    );

    test(
      'a read that answers once its page is left is kept for the next page (#270)',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        prices.held = Completer();
        unawaited(cubit.take());
        await pumpEventQueue();
        expect(prices.asked, hasLength(1));
        await cubit.close();
        prices.held?.complete();
        await pumpEventQueue();
        prices.held = null;
        cubit = build(memory: memory);
        await cubit.take();
        expect(prices.asked, hasLength(1));
        expect(cubit.state, isA<TakeReady>());
      },
    );

    test(
      'another network is read anew: the memory is per network and currency',
      () async {
        final memory = MakePriceMemory();
        cubit = build(memory: memory);
        await cubit.take();
        final testnet = TakeOrderCubit(
          order,
          RobosatsNetwork.testnet,
          take.calls,
          (_) async => const Ok(true),
          checkPrice: prices.check,
          now: () => clock,
          prices: memory,
        );
        addTearDown(testnet.close);
        await testnet.take();
        expect(prices.asked, hasLength(2));
      },
    );

    test(
      '« Retry » of a comparison that is not « Price not checked » reads nothing',
      () async {
        await cubit.take();
        await cubit.retryPrice();
        expect(prices.asked, hasLength(1));
      },
    );

    test(
      'the page left while the price is read: what was prepared is abandoned, nothing ready, nothing sent; the read kept for the next comparison',
      () async {
        prices.held = Completer();
        unawaited(cubit.take());
        await pumpEventQueue();
        expect(cubit.state, isA<TakePreparing>());
        await cubit.close();
        prices.held?.complete();
        await pumpEventQueue();
        expect(take.abandoned, [read]);
        expect(take.confirmed, isEmpty);
      },
    );

    test(
      'the take is sent on the very terms compared, the verdict not checked again at the confirmation',
      () async {
        prices.rate = P2pWalletRateRead(91711.15 * 1.25);
        await cubit.take();
        await cubit.confirm();
        expect(identical(take.confirmed.single, read), isTrue);
        expect(prices.asked, hasLength(1));
        final sent = cubit.state as TakeSent;
        expect(identical(sent.prepared, read), isTrue);
      },
    );

    test(
      'the order changed at the confirmation: the new read compared anew, from the price already read, said changed with its sats from the read shown',
      () async {
        final dearer = await preparedTake(changes: {'satoshis_now': 89083});
        take
          ..prepared = [Ok(read), Ok(dearer)]
          ..answer = () => const Err(TakeOrderChanged());
        await cubit.take();
        expect(shown(), TakenPriceShown.nothing);
        await cubit.confirm();
        final state = cubit.state as TakeReady;
        expect(identical(state.prepared, dearer), isTrue);
        expect(state.changed, isTrue);
        expect(state.orderChanged, isTrue);
        expect(state.changes, [TakeChangedFromRead(TakeTerm.sats, read)]);
        expect(state.somethingToRead, isTrue);
        expect(shown(), TakenPriceShown.against);
        expect(prices.asked, hasLength(1));
      },
    );

    test(
      'the preparation gone at the confirmation: the new read compared anew, from the price already read; gone a second time, the take stops, said not made',
      () async {
        final dearer = await preparedTake(changes: {'satoshis_now': 89083});
        take
          ..prepared = [Ok(read), Ok(dearer)]
          ..answer = () => const Err(TakePreparationGone());
        await cubit.take();
        expect(shown(), TakenPriceShown.nothing);
        await cubit.confirm();
        final state = cubit.state as TakeReady;
        expect(identical(state.prepared, dearer), isTrue);
        expect(state.price, isA<TakePriceChecked>());
        expect(state.orderChanged, isFalse);
        expect(state.changes.map((change) => change.term), [TakeTerm.sats]);
        expect(shown(), TakenPriceShown.against);
        expect(prices.asked, hasLength(1));
        take.answer = () => const Err(TakePreparationGone());
        await cubit.confirm();
        expect(
          cubit.state,
          isA<TakeIdle>().having(
            (s) => s.problem,
            'problem',
            isA<TakeWasRefused>().having(
              (p) => p.refusal,
              'refusal',
              isA<TakePreparationGone>(),
            ),
          ),
        );
        expect(take.confirmed, hasLength(2));
      },
    );

    test(
      'the preparation gone at the confirmation, read again with another description: said changed, and waited for (review of #319, R2, S8)',
      () async {
        final first = await preparedTake(description: 'Revolut only.');
        final again = await preparedTake(description: 'Pay first.');
        take
          ..prepared = [Ok(first), Ok(again)]
          ..answer = () => const Err(TakePreparationGone());
        await cubit.take();
        await cubit.confirm();
        final state = cubit.state as TakeReady;
        expect(identical(state.prepared, again), isTrue);
        expect(state.orderChanged, isFalse);
        expect(state.changes, [
          TakeChangedFromRead(TakeTerm.description, first),
        ]);
        expect(state.somethingToRead, isTrue);
        expect(take.confirmed, [first]);
      },
    );

    test(
      'the order changed at the confirmation by its description alone: the change listed, never an empty « The order changed. » (review of #319, R2, S9)',
      () async {
        final first = await preparedTake(description: 'Revolut only.');
        final again = await preparedTake(description: 'Pay first.');
        take
          ..prepared = [Ok(first), Ok(again)]
          ..answer = () => const Err(TakeOrderChanged());
        await cubit.take();
        await cubit.confirm();
        final state = cubit.state as TakeReady;
        expect(state.orderChanged, isTrue);
        expect(state.changes, [
          TakeChangedFromRead(TakeTerm.description, first),
        ]);
      },
    );

    test(
      'the taker fee the page showed is handed to each preparation, a preparation made again included (review of #319, C3)',
      () async {
        take
          ..prepared = [Ok(read), Ok(read)]
          ..answer = () => const Err(TakePreparationGone());
        await cubit.take(shownTakerFee: 0.00175);
        await cubit.confirm();
        expect(take.shownFees, [0.00175, 0.00175]);
      },
    );

    test(
      '« Retry » that fails again: « Price not checked » again, « Retry » offered again, and « Continue » sends the take, as the create form lets « Create order » go (#270, Q15)',
      () async {
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        await cubit.retryPrice();
        expect(prices.asked, hasLength(2));
        final state = cubit.state as TakeReady;
        expect(state.price, isA<TakePriceChecked>());
        expect(shown(), TakenPriceShown.unverified);
        await cubit.retryPrice();
        expect(prices.asked, hasLength(3));
        await cubit.confirm();
        expect(take.confirmed, hasLength(1));
      },
    );

    test(
      'a comparison never stops the take: « Continue » sends it, red or not checked',
      () async {
        prices.rate = const P2pWalletRateUnavailable();
        await cubit.take();
        expect(shown(), TakenPriceShown.unverified);
        await cubit.confirm();
        expect(take.confirmed, hasLength(1));
      },
    );

    group('what there is to read before the take (#319)', () {
      test(
        'nothing: no description, no change, the price within the threshold',
        () async {
          take = _Take([Ok(await preparedTake())]);
          cubit = build();
          await cubit.take();
          expect((cubit.state as TakeReady).somethingToRead, isFalse);
        },
      );

      test('the maker\'s description alone', () async {
        take = _Take([Ok(await preparedTake(description: 'Revolut only.'))]);
        cubit = build();
        await cubit.take();
        expect((cubit.state as TakeReady).description, 'Revolut only.');
        expect((cubit.state as TakeReady).somethingToRead, isTrue);
      });

      test('a description of spaces only is none', () async {
        take = _Take([Ok(await preparedTake(description: '   '))]);
        cubit = build();
        await cubit.take();
        expect((cubit.state as TakeReady).description, isNull);
        expect((cubit.state as TakeReady).somethingToRead, isFalse);
      });

      test(
        'a description drawn as nothing is none: invisible characters, alone or with spaces (#323)',
        () async {
          for (final blank in const [
            '\u200B',
            '\u2060\u2060',
            '\u3164',
            '\u00A0\u200B \uFEFF',
            '\u200D\uFE0F',
            '\u2800',
          ]) {
            take = _Take([Ok(await preparedTake(description: blank))]);
            cubit = build();
            await cubit.take();
            final ready = cubit.state as TakeReady;
            expect(ready.description, isNull, reason: blank.runes.toString());
            expect(
              ready.somethingToRead,
              isFalse,
              reason: blank.runes.toString(),
            );
            await cubit.close();
          }
          // A word among them is something to read; so is the Ogham space mark, which `String.trim` takes for a space but its script draws as a stroke (security review of PR 329, R5).
          for (final inked in const ['\u200BCash', '\u1680', ' \u1680 ']) {
            take = _Take([Ok(await preparedTake(description: inked))]);
            cubit = build();
            await cubit.take();
            expect(
              (cubit.state as TakeReady).description,
              inked,
              reason: inked.runes.toString(),
            );
            expect(
              (cubit.state as TakeReady).somethingToRead,
              isTrue,
              reason: inked.runes.toString(),
            );
            await cubit.close();
          }
        },
      );

      for (final (name, rate) in [
        ('the red alert', P2pWalletRateRead(91711.15 * 1.25)),
        ('« Price not checked »', const P2pWalletRateUnavailable()),
        ('« not quoted »', const P2pWalletRateNotPriced()),
      ]) {
        test('$name alone', () async {
          prices.rate = rate;
          take = _Take([Ok(await preparedTake())]);
          cubit = build();
          await cubit.take();
          expect((cubit.state as TakeReady).somethingToRead, isTrue);
        });
      }

      test('a change found from the page alone', () async {
        final changed = await preparedTake(
          takeChanges: [TakeChangedFromShown(TakeTerm.premium, order)],
        );
        take = _Take([Ok(changed)]);
        cubit = build();
        await cubit.take();
        final state = cubit.state as TakeReady;
        expect(state.changes, changed.changes);
        expect(state.somethingToRead, isTrue);
      });

      test(
        'a price in the taker\'s favour, beyond the threshold, alone: nothing',
        () async {
          // A taker seller (a buy order), the coordinator's price 25 % above the Bull wallet's: fewer sats to lock.
          prices.rate = P2pWalletRateRead(91711.15 / 1.25);
          take = _Take([
            Ok(await preparedTake(changes: {'type': 0})),
          ]);
          cubit = build();
          await cubit.take();
          expect(shown(), TakenPriceShown.nothing);
          expect((cubit.state as TakeReady).somethingToRead, isFalse);
        },
      );
    });
  });
}

/// `CheckMakePriceUsecase.execute` over a Bull wallet's price set by the test, held while [held] runs.
final class _Prices {
  P2pWalletBitcoinRate rate = P2pWalletRateRead(91711);
  Completer<void>? held;

  /// While set, the read throws it, once [held] is completed: a bug of the price's service.
  Error? error;
  final List<(RobosatsCurrency, double)> asked = [];

  Future<MakePriceCheck> check(
    RobosatsNetwork network,
    RobosatsCurrency currency,
    double coordinatorPrice,
  ) async {
    asked.add((currency, coordinatorPrice));
    // The price of the moment the read starts, whenever it answers.
    final wallet = rate;
    final gate = held;
    if (gate != null) await gate.future;
    if (error case final thrown?) throw thrown;
    return MakePriceCheck.of(
      currency: currency,
      coordinatorPrice: coordinatorPrice,
      wallet: wallet,
    );
  }
}

/// The take in two steps, played by the test.
final class _Take {
  List<Result<PreparedTake, TakeRefusal>> prepared;
  Completer<Result<PreparedTake, TakeRefusal>>? preparing;
  Result<TakeOutcome, TakeRefusal> Function()? answer;
  final List<PreparedTake> confirmed = [];
  final List<PreparedTake> abandoned = [];
  final List<PreparedTake> goneBack = [];
  final List<double?> shownFees = [];

  _Take(this.prepared);

  TakeCalls get calls => TakeCalls(
    prepare:
        (
          shown, {
          required network,
          amount,
          onStep,
          garageRobot,
          shownTakerFee,
          previous,
          required orderChanged,
        }) async {
          shownFees.add(shownTakerFee);
          final waiting = preparing;
          if (waiting != null) {
            preparing = null;
            return waiting.future;
          }
          return prepared.length > 1 ? prepared.removeAt(0) : prepared.single;
        },
    confirm: (prepared, {password, onStep}) async {
      confirmed.add(prepared);
      final result =
          (answer ??
          () => Ok(TakeOutcomeUnknown(TradeScreenStatuses.record)))();
      answer = null;
      return result;
    },
    abandon: abandoned.add,
    goBack: goneBack.add,
    abandonOrder: (shown, {required network}) {},
  );
}
