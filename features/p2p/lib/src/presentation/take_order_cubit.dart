import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../../public/p2p_wallet_port.dart';
import '../domain/p2p_failure.dart';
import '../domain/robot_binding.dart';
import '../domain/shown_text.dart';
import '../domain/trade/make_price_check.dart';
import '../domain/trade/take_changes.dart';
import '../domain/trade/taken_price_check.dart';
import '../domain/trade/trade_take.dart';
import '../domain/trade_record.dart';
import '../domain/usecases/has_garage_key_usecase.dart';
import '../domain/usecases/trade/take_order_usecase.dart';

/// [TakeOrderUsecase.prepare], which the locator gives the cubit.
typedef PrepareTake =
    Future<Result<PreparedTake, TakeRefusal>> Function(
      PublicOrder shown, {
      required RobosatsNetwork network,
      TakeAmount? amount,
      TakeProgress? onStep,
      RobotSlot? garageRobot,
      double? shownTakerFee,
      PreparedTake? previous,
      required bool orderChanged,
    });

/// [TakeOrderUsecase.prepareUnlisted], which the locator gives the cubit (#245).
typedef PrepareUnlistedTake =
    Future<Result<PreparedTake, TakeRefusal>> Function(
      UnlistedOrder shown, {
      TakeAmount? amount,
      TakeProgress? onStep,
      RobotSlot? garageRobot,
      double? shownTakerFee,
      PreparedTake? previous,
      required bool orderChanged,
    });

/// [TakeOrderUsecase.confirm], which the locator gives the cubit.
typedef ConfirmTake =
    Future<Result<TakeOutcome, TakeRefusal>> Function(
      PreparedTake prepared, {
      OrderPassword? password,
      TakeProgress? onStep,
    });

/// [TakeOrderUsecase.abandon], which the locator gives the cubit.
typedef AbandonTake = void Function(PreparedTake prepared);

/// [TakeOrderUsecase.goBack], which the locator gives the cubit (#324).
typedef GoBackFromTake = void Function(PreparedTake prepared);

/// [TakeOrderUsecase.abandonOrder], which the locator gives the cubit.
typedef AbandonOrderTake =
    void Function(PublicOrder shown, {required RobosatsNetwork network});

/// `GarageRobotUsecase.execute`, the robot the Garage of a network would show, which the locator gives the take's screens for the line of the order page only (#251).
typedef GarageRobotOf = Future<RobotSlot?> Function(RobosatsNetwork network);

/// [HasGarageKeyUsecase.execute], which the locator gives the cubit.
typedef HasGarageKey =
    Future<Result<bool, P2pFailure>> Function(RobosatsNetwork network);

/// `CheckMakePriceUsecase.execute`, as it is, which the locator gives the cubit where the wallet's port was lent (#249): the coordinator's price without the premium compared with the Bull wallet's.
typedef CheckTakePrice =
    Future<MakePriceCheck> Function(
      RobosatsNetwork network,
      RobosatsCurrency currency,
      double coordinatorPrice,
    );

/// Where the comparison of the read with the Bull wallet's price stands (#249, slice 4; [TakenPriceCheck]).
@immutable
sealed class TakePrice {
  const TakePrice();

  /// The check the order page draws, `null` for none.
  MakePriceCheck? get shownCheck;
}

/// Nothing compared: no wallet's port lent.
final class TakePriceNone extends TakePrice {
  const TakePriceNone();

  @override
  MakePriceCheck? get shownCheck => null;
}

/// The Bull wallet's price is being read again by « Retry »; [shown] is the check still drawn meanwhile, « Price not checked ».
final class TakePriceReading extends TakePrice {
  final MakePriceCheck? shown;

  const TakePriceReading({this.shown});

  @override
  MakePriceCheck? get shownCheck => shown;
}

/// Nothing compared, and nothing to read again: the coordinator's price gives no figure ([TakenPriceCheck.coordinatorPrice] is `null`: a premium of −100 % or below, or a price outside `TradePriceBounds`), so the dialog says it in a sentence of its own, without « Retry » (#270, Q9, decided on 2026-12-10); « Continue » stays offered.
final class TakePriceUnusable extends TakePrice {
  const TakePriceUnusable();

  @override
  MakePriceCheck? get shownCheck => null;
}

/// The comparison of the read.
final class TakePriceChecked extends TakePrice {
  final MakePriceCheck check;

  const TakePriceChecked(this.check);

  @override
  MakePriceCheck? get shownCheck => check;
}

/// The use case's calls that the cubit makes: the take in two steps (#119).
@immutable
final class TakeCalls {
  final PrepareTake prepare;

  /// The preparation of an order no book received, reached by its URL (#245), given by the locator; `null` where none is taken.
  final PrepareUnlistedTake? prepareUnlisted;
  final ConfirmTake confirm;
  final AbandonTake abandon;

  /// « Go back » from a read: the read can no longer be confirmed and its robot is kept for the next read of the same order, while the page is open (#324).
  final GoBackFromTake goBack;
  final AbandonOrderTake abandonOrder;

  /// The robot the Garage would show, read before each preparation, so that a robot reserved by it says whether it is another one (#251, design note `docs/design/phase-3-fresh-robot.md` § 4.2); `null` where none is read, and no line said.
  final GarageRobotOf? garageRobot;

  const TakeCalls({
    required this.prepare,
    this.prepareUnlisted,
    required this.confirm,
    required this.abandon,
    required this.goBack,
    required this.abandonOrder,
    this.garageRobot,
  });
}

/// Where the take of one order of the book stands, on its order details (#88, #119, #319).
@immutable
sealed class TakeOrderState {
  const TakeOrderState();
}

/// Nothing runs: « Take Order » can be pressed, unless the order is gone ([orderGone]); [problem] says why the last take did not happen, when one was tried.
final class TakeIdle extends TakeOrderState {
  final TakeProblem? problem;

  const TakeIdle({this.problem});

  /// Whether the last try found the order no longer available: the page offers no take of it any more (review of #133).
  bool get orderGone => switch (problem) {
    TakeWasRefused(refusal: TakeOrderGone()) => true,
    TakeWasNotMade(
      refusal: OrderNotAvailable() || OrderNotPublic() || OrderCancelled(),
    ) =>
      true,
    _ => false,
  };
}

/// The order is read by the robot that will take it (the order read again, a robot put on the coordinator, its read of the order), then its price compared with the Bull wallet's (#249): it can take a minute over Tor; [step] is what it does now, `null` until the first one starts, and [slow] says it has run for a while.
///
/// [changed] says that the confirmation found the order changed and reads it again, which the screen says at once.
final class TakePreparing extends TakeOrderState {
  final TakeStep? step;
  final bool slow;
  final bool changed;

  const TakePreparing({this.step, this.slow = false, this.changed = false});
}

/// The robot read the order and the Bull wallet's price was compared with it (#319): what the user is shown before the take, if anything ([somethingToRead]), and what « Continue » then sends.
///
/// [changes] are the terms the read gives otherwise than what the user saw ([TakeChanges]); [orderChanged] says this is the read made again after the confirmation found the order changed. [price] is the comparison of [prepared] with the Bull wallet's price, its verdict always known when this state comes: [TakePriceReading] only while « Retry » reads it again.
final class TakeReady extends TakeOrderState {
  final PreparedTake prepared;
  final List<TakeChange> changes;
  final bool orderChanged;
  final TakePrice price;

  const TakeReady(
    this.prepared, {
    this.changes = const [],
    this.orderChanged = false,
    this.price = const TakePriceNone(),
  });

  /// Whether the order changed since what the user saw: « The order changed. ».
  bool get changed => orderChanged || changes.isNotEmpty;

  /// What the comparison with the Bull wallet's price says to the taker ([TakenPriceShown]): nothing within the threshold or on the taker's side.
  TakenPriceShown get priceShown => switch (price) {
    TakePriceUnusable() => TakenPriceShown.unusable,
    _ => TakenPriceCheck.shownOf(price.shownCheck, prepared.terms.role),
  };

  /// The maker's description, `null` when the read has none or one that draws nothing once shown: only spaces, or characters drawn as nothing such as U+200B, U+2060 or U+3164 ([ShownText.showsNothing], #323).
  String? get description => switch (prepared.description) {
    final text? when !ShownText.showsNothing(text) => text,
    _ => null,
  };

  /// Whether the user is shown something before the take (#319, decided on 2026-11-28, on mock-ups): a line of the comparison (the red alert, « Price not checked », « not quoted »), a change, or the maker's description. Nothing else: a price within the threshold or in the taker's favour, the bond, the figures read within the tolerances, the time of the read, the maker, a range's amount, a fresh robot.
  bool get somethingToRead =>
      priceShown != TakenPriceShown.nothing || changed || description != null;

  TakeReady _withPrice(TakePrice price) => TakeReady(
    prepared,
    changes: changes,
    orderChanged: orderChanged,
    price: price,
  );
}

/// The take of [prepared] is confirmed and runs (the order read again by the same robot, then the take sent); [step] is what it does now, and [slow] says it has run for a while.
final class TakeConfirming extends TakeOrderState {
  final PreparedTake prepared;
  final TakeStep? step;
  final bool slow;

  const TakeConfirming(this.prepared, {this.step, this.slow = false});
}

/// The take was sent and started a trade, resumed one, or its outcome is unknown, or the order already had an open trade here: the trade of [record] is the screen to show (the watch of the trade resolves an unknown outcome).
///
/// [prepared] is the read the take was sent on, `null` for an open trade found here: its [PreparedTake.freshRobot] is said on the bond's page (#319).
final class TakeSent extends TakeOrderState {
  final TradeRecord record;
  final PreparedTake? prepared;

  const TakeSent(this.record, {this.prepared});
}

/// Why a take did not happen, as a type: the screen words it, never with a coordinator's text.
@immutable
sealed class TakeProblem {
  const TakeProblem();
}

/// The take was not sent ([TakeRefusal]).
final class TakeWasRefused extends TakeProblem {
  final TakeRefusal refusal;

  const TakeWasRefused(this.refusal);
}

/// The take was sent and the coordinator did not make it ([TakeNotMade]): [refusal] is why, `null` when it answered with the order as it is.
final class TakeWasNotMade extends TakeProblem {
  final Failure? refusal;

  const TakeWasNotMade(this.refusal);
}

/// Takes one order of the book for a fresh robot of this device, in two steps (#88, #119): the only caller of [TakeOrderUsecase], which the locator gives it as [TakeCalls].
///
/// [take] prepares (« Take Order »): the order read by the robot that will take it, then its price compared with the Bull wallet's, before [TakeReady] says whether there is something to read (#319); [confirm] sends the take of that read (at once when there is nothing to read, after the reminder of the external Garage Key when the trade uses it, else « Continue » of the dialog); [back] gives it up (« Go back »), its robot kept for the next read of the order while the page is open (#324).
/// One step runs at a time: a second [take] or [confirm] while one runs, or after the take was sent, does nothing, so a double tap sends one request; an order found gone is not prepared again.
/// Nothing changed is confirmed by itself: when the confirmation finds the order changed ([TakeOrderChanged]) the order is prepared again and its new read waits for the user, said changed; when it finds its preparation gone ([TakePreparationGone]) it is prepared again, said changed when the new read shows the order otherwise ([TakeChanges.afterRead]), once per « Take Order »: gone a second time, the take stops, said not made.
/// Closing the cubit (the page left, a system back) abandons what is prepared, or the order when the last preparation failed, was given up ([back]) or one runs, so that no robot stays kept for it; a confirmation that runs then is left to finish, the user having confirmed it.
///
/// The owner's payment rule before the take (#249, slice 4; design note `docs/design/phase-3-taken-order-price-check.md` § 8, point 4): once the order is read, before [TakeReady] comes, the coordinator's price without the premium from its terms ([TakenPriceCheck.coordinatorPrice]) is compared with the Bull wallet's through `CheckMakePriceUsecase` as it is, the Bull wallet's price read at most once per [staleAfter] per currency for the whole feature ([MakePriceMemory], #270: the order pages and the create form share it), and again at each « Retry » ([retryPrice]); never when the page opens, never while the book is browsed. « Take Order » stays busy until its verdict, bounded by the read itself (`ReadWalletRateUsecase.readBound`, a price that cannot be read being « Price not checked »). The verdict is not checked again at the read that [confirm] makes: the take is sent on the very terms compared.
class TakeOrderCubit extends Cubit<TakeOrderState> {
  /// After how long a step that runs is said to be still waiting, as the robot panel of the Garage does (`RobotCoordinatorCubit.stillWaitingAfter`).
  static const stillWaitingAfter = Duration(seconds: 30);

  /// The locator's name of the cubit that takes an order public again from the trade screen, given the trade shown ([shownTrade]).
  static const fromTrade = 'fromTrade';

  /// The locator's name of the cubit that takes an order no book received, which its robot read ([TakeOrderCubit.unlisted], #245).
  static const unlistedOrder = 'unlistedOrder';

  /// How old the last read of the Bull wallet's price of a currency may be to be compared again without a new read, as the create form keeps it ([MakePriceMemory.staleAfter]).
  static const Duration staleAfter = MakePriceMemory.staleAfter;

  final PublicOrder order;

  /// The order no book received that the page shows, as its robot read it (#245), `null` for an order of the book: its take is prepared with [TakeCalls.prepareUnlisted], and confirmed with the password's hash when it has a password ([UnlistedOrder.hasPassword]).
  final UnlistedOrder? unlisted;

  /// The trade the screen shows, when the take starts from it: a take refused because the order still has that very trade open here (its close could not be written) is said as a refusal, not opened again over itself.
  final TradeRecord? shownTrade;
  final RobosatsNetwork network;
  final TakeCalls _calls;
  final HasGarageKey _hasKey;
  final Duration _stillWaitingAfter;
  Timer? _stillWaiting;

  /// Whether the step that runs has run for [stillWaitingAfter]: kept across its steps.
  bool _slow = false;

  /// The amount of the range the take is for, kept for a preparation made again.
  TakeAmount? _amount;

  /// The taker fee the order page showed at « Take Order », `null` when it showed none, kept for a preparation made again (review of #319, C3).
  double? _shownTakerFee;

  /// How many times a confirmation found its preparation gone since « Take Order »: the order is read again once, never in a loop with no gesture of the user.
  int _foundGone = 0;

  /// The Bull wallet's price compared with the read's (#249), where the wallet's port was lent; `null` compares nothing.
  final CheckTakePrice? _checkPrice;
  final DateTime Function() _now;

  /// The last read of the Bull wallet's price of each currency, kept for the whole feature (#270): the locator gives every order page, and the create form, the same one; a read [staleAfter] old or more is forgotten at the next read.
  final MakePriceMemory _prices;

  /// Bumped at each « Retry » and when the read shown is left, so that an answer for a read no longer shown is dropped.
  int _priceRead = 0;

  TakeOrderCubit(
    this.order,
    this.network,
    this._calls,
    this._hasKey, {
    this._stillWaitingAfter = TakeOrderCubit.stillWaitingAfter,
    this.shownTrade,
    this.unlisted,
    this._checkPrice,
    DateTime Function()? now,
    MakePriceMemory? prices,
  }) : _now = now ?? DateTime.now,
       _prices = prices ?? MakePriceMemory(),
       super(const TakeIdle()) {
    if (unlisted != null && _calls.prepareUnlisted == null) {
      throw ArgumentError('An order by its URL without its preparation.');
    }
  }

  /// The take of [shown], an order no book received (#245): [order] is the order as its robot read it.
  TakeOrderCubit.unlisted(
    UnlistedOrder shown,
    TakeCalls calls,
    HasGarageKey hasKey, {
    Duration stillWaitingAfter = TakeOrderCubit.stillWaitingAfter,
    CheckTakePrice? checkPrice,
    DateTime Function()? now,
    MakePriceMemory? prices,
  }) : this(
         shown.order,
         shown.network,
         calls,
         hasKey,
         stillWaitingAfter: stillWaitingAfter,
         unlisted: shown,
         checkPrice: checkPrice,
         now: now,
         prices: prices,
       );

  /// The memory of the Bull wallet's price this cubit compares from, for a test of the composition: the locator gives every one the feature's own (#270).
  @visibleForTesting
  MakePriceMemory get prices => _prices;

  /// Whether a Garage Key is stored for the network, which decides between preparing the take and « You do not have a Garage Key » (`Dialogs/Confirmation.tsx`): `false` only when the vault says there is none; a key that cannot be read goes on, and the take says why it fails.
  Future<bool> hasGarageKey() async => switch (await _hasKey(network)) {
    Ok(:final value) => value,
    Err() => true,
  };

  /// Prepares the take of the order (« Take Order »), for [amount] when it has a range: the robot that will take it reads the order, the Bull wallet's price is compared with it, then [TakeReady] says what there is to read. [shownTakerFee] is the taker fee the page showed, `null` for none: a fee read otherwise is a change to read.
  Future<void> take({TakeAmount? amount, double? shownTakerFee}) async {
    final current = state;
    if (isClosed || current is! TakeIdle || current.orderGone) return;
    _amount = amount;
    _shownTakerFee = shownTakerFee;
    _foundGone = 0;
    await _read(previous: null, changed: false);
  }

  /// Sends the take of the order as it was read ([TakeReady]): at once when there is nothing to read, else « Continue » of the dialog, after « Done » of « Store your garage key » for the external Garage Key; never while « Retry » reads the Bull wallet's price again.
  ///
  /// [password], for a protected order (#245), is the password the user typed, held as its hash only and passed on, never kept here; without it nothing is sent for such an order, the screen having said why. For an order without a password it is never sent.
  Future<void> confirm({OrderPassword? password}) async {
    final current = state;
    if (isClosed || current is! TakeReady) return;
    if (current.price is TakePriceReading) return;
    final prepared = current.prepared;
    if (prepared.order.hasPassword && password == null) return;
    _priceRead++;
    emit(TakeConfirming(prepared));
    _startWaiting();
    final result = await _calls.confirm(
      prepared,
      password: prepared.order.hasPassword ? password : null,
      onStep: (step) {
        if (!isClosed && state is TakeConfirming) {
          emit(TakeConfirming(prepared, step: step, slow: _slow));
        }
      },
    );
    _stillWaiting?.cancel();
    if (isClosed) {
      // The page was left while the confirmation ran, and it was refused: the order's robot, kept for a new preparation, is forgotten (security review of #133).
      if (result is Err) _calls.abandonOrder(order, network: network);
      return;
    }
    switch (result) {
      // Read again by the robot, the order is no longer the one shown: prepared again, said changed, and its new read waits for the user; never confirmed by itself.
      // The new read is compared anew, from the Bull wallet's price already read when it is less than [staleAfter] old.
      case Err(failure: TakeOrderChanged()):
        await _read(previous: prepared, changed: true);
      // The preparation is gone (its key changed, or another one replaced it): prepared again, once per « Take Order », said changed when the new read shows the order otherwise.
      case Err(failure: TakePreparationGone()) when _foundGone == 0:
        _foundGone++;
        await _read(previous: prepared, changed: false);
      case Err(failure: final refusal):
        emit(_refused(refusal));
      case Ok(value: TakeNotMade(:final refusal)):
        emit(TakeIdle(problem: TakeWasNotMade(refusal)));
      case Ok(value: final TakeStarted sent):
        emit(TakeSent(sent.record, prepared: prepared));
      case Ok(value: final TakeResumed sent):
        emit(TakeSent(sent.record, prepared: prepared));
      case Ok(value: final TakeOutcomeUnknown sent):
        emit(TakeSent(sent.record, prepared: prepared));
    }
  }

  /// Goes back from the order as it was read (« Go back » of the dialog, a tap outside it, a system back, or « Go back » of « Store your garage key »): nothing is sent, the read can no longer be confirmed, and its robot is kept for the next « Take Order » of this order (#324): a read given up and asked again costs no fresh robot. Leaving the page ([close], from [TakeIdle]) forgets that robot.
  void back() {
    final current = state;
    if (isClosed || current is! TakeReady) return;
    _priceRead++;
    _calls.goBack(current.prepared);
    emit(const TakeIdle());
  }

  /// « Retry » of « Price not checked »: the Bull wallet's price read once more, « Price not checked » still drawn meanwhile with « Retry » not offered and « Continue » waiting; never while a read runs, never once « Continue » moved on.
  Future<void> retryPrice() async {
    final current = state;
    if (isClosed ||
        current is! TakeReady ||
        current.price is! TakePriceChecked ||
        current.price.shownCheck is! MakePriceUnverified) {
      return;
    }
    final read = ++_priceRead;
    emit(current._withPrice(TakePriceReading(shown: current.price.shownCheck)));
    final price = await _priceOf(current.prepared, again: true);
    final shown = state;
    if (isClosed ||
        read != _priceRead ||
        shown is! TakeReady ||
        !identical(shown.prepared, current.prepared)) {
      return;
    }
    emit(shown._withPrice(price));
  }

  /// The comparison of [prepared] with the Bull wallet's price, where the wallet's port was lent ([TakePriceNone] otherwise): from the last read for its currency when it is less than [staleAfter] old, by this page or another one, or by the create form (nothing is sent then), else read; [again] (« Retry ») always reads. A coordinator's price that gives no figure (a premium of −100 % or below, a price out of bounds) is [TakePriceUnusable], nothing read, its sentence without « Retry » (#270, Q9).
  Future<TakePrice> _priceOf(
    PreparedTake prepared, {
    bool again = false,
  }) async {
    final check = _checkPrice;
    if (check == null) return const TakePriceNone();
    final terms = prepared.terms;
    final currency = terms.currency;
    final coordinatorPrice = TakenPriceCheck.coordinatorPrice(terms);
    if (coordinatorPrice == null) return const TakePriceUnusable();
    final last = _prices.lastOf(network, currency, _now());
    if (!again && last != null) {
      final kept = MakePriceSeen.of(
        currency: currency,
        coordinatorPrice: coordinatorPrice,
        check: last,
      ).checkAt(coordinatorPrice);
      if (kept != null) return TakePriceChecked(kept);
    }
    final read = _prices.nextRead();
    final result = await _checked(check, currency, coordinatorPrice);
    // Kept for the next comparison of the currency even when the read it was for is no longer shown, or its page was left: a read made is never made again within [staleAfter], on any page (#270). A read that started before the one kept, and answers after it, is not kept.
    _prices.keep(network, currency, result, read: read, at: _now());
    return TakePriceChecked(result);
  }

  /// [check] of [coordinatorPrice] for [currency], a read that throws (an `Error`, a bug of the price's service, or anything else it never answers with) taken as a price that could not be read: « Price not checked », with « Retry », and « Take Order » never waiting on it again (#270).
  ///
  /// A declared exception to the rule that an `Error` is never caught (`AGENTS.md`, rule 11): « Take Order » must never stay waiting on a read that failed. What was thrown is caught here only and reported to the zone with its stack, as is, nothing added to it, as the trade's use cases report what a callback throws, so that the bug still surfaces.
  Future<MakePriceCheck> _checked(
    CheckTakePrice check,
    RobosatsCurrency currency,
    double coordinatorPrice,
  ) async {
    try {
      return await check(network, currency, coordinatorPrice);
    } on Object catch (error, stack) {
      Zone.current.handleUncaughtError(error, stack);
      return MakePriceCheck.of(
        currency: currency,
        coordinatorPrice: coordinatorPrice,
        wallet: const P2pWalletRateUnavailable(),
      );
    }
  }

  /// Reads the order with the robot that will take it, then its price compared with the Bull wallet's, [TakePreparing] meanwhile, said [changed] when the confirmation found the order changed; then [TakeReady], or why it stopped.
  ///
  /// [previous] is the read the user was shown, when the order is read again: the new read's changes are counted from it ([TakeChanges.listed]), and where the user saw the sats carries on from it ([PreparedTake.satsSeen], #323), [changed] given to the use case too, so that the sats it holds the confirmation to are read from the very list shown (#331); from the order page otherwise ([PreparedTake.changes]).
  Future<void> _read({
    required PreparedTake? previous,
    required bool changed,
  }) async {
    emit(TakePreparing(changed: changed));
    _startWaiting();
    void onStep(TakeStep step) {
      if (!isClosed && state is TakePreparing) {
        emit(TakePreparing(step: step, slow: _slow, changed: changed));
      }
    }

    final unlisted = this.unlisted;
    // Read before the preparation, so before any robot it reserves (#251, § 4.2): the use case keeps it with a robot reserved now, never takes its robot from it.
    RobotSlot? garageRobot;
    if (_calls.garageRobot case final read?) {
      garageRobot = await read(network);
      // The page was left during that read: nothing is prepared, no robot reserved.
      if (isClosed) {
        _stillWaiting?.cancel();
        return;
      }
    }
    final prepareUnlisted = _calls.prepareUnlisted;
    final result = unlisted != null && prepareUnlisted != null
        ? await prepareUnlisted(
            unlisted,
            amount: _amount,
            onStep: onStep,
            garageRobot: garageRobot,
            shownTakerFee: _shownTakerFee,
            previous: previous,
            orderChanged: changed,
          )
        : await _calls.prepare(
            order,
            network: network,
            amount: _amount,
            onStep: onStep,
            garageRobot: garageRobot,
            shownTakerFee: _shownTakerFee,
            previous: previous,
            orderChanged: changed,
          );
    if (isClosed) {
      _stillWaiting?.cancel();
      // The page was left while the order was read: what was prepared is abandoned at once, and so is the order's robot when the read failed, which a preparation may have reserved after the page's own abandon of the order (security review of PR 329, R2): no robot outlives its page.
      switch (result) {
        case Ok(value: final prepared):
          _calls.abandon(prepared);
        case Err():
          _calls.abandonOrder(order, network: network);
      }
      return;
    }
    final PreparedTake prepared;
    switch (result) {
      case Ok(:final value):
        prepared = value;
      // Abandoned while it ran, or another order prepared meanwhile: nothing to say.
      case Err(failure: TakePreparationGone()):
        _stillWaiting?.cancel();
        emit(const TakeIdle());
        return;
      case Err(failure: final refusal):
        _stillWaiting?.cancel();
        emit(_refused(refusal));
        return;
    }
    // The verdict of the Bull wallet's price before anything is shown or sent, « Take Order » busy meanwhile (#319).
    final price = await _priceOf(prepared);
    _stillWaiting?.cancel();
    if (isClosed) {
      // The page was left while the price was read: what was prepared is abandoned at once.
      _calls.abandon(prepared);
      return;
    }
    emit(
      TakeReady(
        prepared,
        // The list the use case read where the user saw the sats from, from the same [changed] (#331): said changed, never « The order changed. » alone when the sats moved from what was seen (functional review of PR 329, R1).
        changes: TakeChanges.listed(
          prepared,
          previous: previous,
          orderChanged: changed,
        ),
        orderChanged: changed,
        price: price,
      ),
    );
  }

  /// The state after a [refusal] of either step.
  TakeOrderState _refused(TakeRefusal refusal) => switch (refusal) {
    // The order already has an open trade on this device: that trade is opened rather than taken again.
    // ... unless it is the trade on screen, whose close could not be written: said as a refusal, never opened over itself.
    TakeOrderAlreadyTraded(:final record) when record == shownTrade => TakeIdle(
      problem: TakeWasRefused(refusal),
    ),
    TakeOrderAlreadyTraded(:final record) => TakeSent(record),
    _ => TakeIdle(problem: TakeWasRefused(refusal)),
  };

  /// Says, after [stillWaitingAfter], that the preparation or the confirmation that runs still waits, whatever its step.
  void _startWaiting() {
    _stillWaiting?.cancel();
    _slow = false;
    _stillWaiting = Timer(_stillWaitingAfter, () {
      _slow = true;
      if (isClosed) return;
      switch (state) {
        case TakePreparing(:final step, :final changed):
          emit(TakePreparing(step: step, slow: true, changed: changed));
        case TakeConfirming(:final prepared, :final step):
          emit(TakeConfirming(prepared, step: step, slow: true));
        case _:
          break;
      }
    });
  }

  @override
  Future<void> close() {
    _stillWaiting?.cancel();
    switch (state) {
      case TakeReady(:final prepared):
        _calls.abandon(prepared);
      // The user confirmed: the take finishes, and its trade is in the active trades.
      case TakeConfirming() || TakeSent():
        break;
      // After a preparation that failed, or while one runs: the order's robot, if one is kept, is forgotten.
      case TakeIdle() || TakePreparing():
        _calls.abandonOrder(order, network: network);
    }
    return super.close();
  }
}
