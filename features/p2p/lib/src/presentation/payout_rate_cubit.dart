import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork;

import '../../public/p2p_wallet_port.dart';
import '../domain/p2p_failure.dart';
import '../domain/robot_binding.dart';
import '../domain/trade/trade_payout.dart';
import '../domain/trade/trade_status.dart';
import '../domain/trade/trade_watch.dart';
import '../domain/trade/wallet_rate_check.dart';
import '../domain/trade_record.dart';
import '../domain/usecases/trade/check_payout_rate_usecase.dart';

/// [CheckPayoutRateUsecase.termsOf], which the locator gives the cubit.
typedef PayoutRateTermsOf =
    Future<PayoutRateTermsRead?> Function(TradeRecord record);

/// [CheckPayoutRateUsecase.firstAskedOf], which the locator gives the cubit (#285).
typedef PayoutRateFirstOf =
    Future<Result<Sats?, P2pFailure>> Function(TradeRecord record, int take);

/// [CheckPayoutRateUsecase.keepFirstAsked], which the locator gives the cubit (#285): `true` once the device keeps the sum or more.
typedef PayoutRateKeepFirst =
    Future<bool> Function(TradeRecord record, int take, Sats sats);

/// [CheckPayoutRateUsecase.priceOf], which the locator gives the cubit.
typedef PayoutRatePriceOf =
    Future<P2pWalletBitcoinRate> Function(
      TradeRecord record,
      PayoutRateTerms terms,
    );

/// Which buyer's step a check is for: the payout (6 and 8, and since #237 15 once a new invoice is asked) or « fiat sent » (9), of a contract ([take]).
@immutable
final class PayoutRateStep {
  final int take;
  final bool fiatSent;

  const PayoutRateStep(this.take, {required this.fiatSent});

  /// The step of [status], `null` where the rule says nothing: at 15 only once the failed invoice expired and a new one is asked, of the same sats as at 6 and 8 (design note `docs/design/phase-3-making-an-order.md` § 3.3 bis); before that the coordinator retries and asks nothing.
  static PayoutRateStep? of(TradeStatus status) => switch (status) {
    WaitingForBoth(role: TradeRole.buyer) ||
    WaitingForPayout(role: TradeRole.buyer) ||
    RoutingFailed(
      role: TradeRole.buyer,
      invoiceExpired: true,
    ) => PayoutRateStep(status.trail.take, fiatSent: false),
    Chatting(role: TradeRole.buyer, fiatSent: false) => PayoutRateStep(
      status.trail.take,
      fiatSent: true,
    ),
    _ => null,
  };

  @override
  bool operator ==(Object other) =>
      other is PayoutRateStep &&
      other.take == take &&
      other.fiatSent == fiatSent;

  @override
  int get hashCode => Object.hash(take, fiatSent);
}

/// What the rule keeps beyond one page of a trade, until the app stops (in memory: schema 9 keeps where a payout came from, #204, not its sats): per contract the smallest invoice's sats asked at 6 or 8 (for 9) and the largest the payout panel asked at 6 or 8 (for 15, #281), and per network and currency the last price read and when. Since schema 16 (#285) the largest asked at 6 or 8 is also kept on the device by the cubit ([PayoutRateCubit]), which brings it back here after a restart, and the largest the device is known to keep ([firstOnDeviceOf]), so that a write that failed is tried again.
final class PayoutRateMemory {
  final Map<(RobotSlot, String, int, int), Sats> _asked = {};
  final Map<(RobotSlot, String, int, int), Sats> _first = {};
  final Map<(RobotSlot, String, int, int), Sats> _firstOnDevice = {};
  final Map<
    (RobosatsNetwork, String),
    ({P2pWalletBitcoinRate price, DateTime at})
  >
  _prices = {};

  /// The smallest invoice's sats asked at 6 or 8 for contract [take] of [record], when this run of the app saw one.
  Sats? askedOf(TradeRecord record, int take) =>
      _asked[(record.robot, record.coordinatorAlias, record.orderId, take)];

  /// [sats] asked at 6 or 8 for contract [take] of [record]: kept when smaller than what is kept (an honest coordinator never changes a contract's sats, `api/logics.py:1331-1335`).
  void keepAsked(TradeRecord record, int take, Sats sats) {
    final key = (record.robot, record.coordinatorAlias, record.orderId, take);
    final kept = _asked[key];
    if (kept == null || sats.value < kept.value) _asked[key] = sats;
  }

  /// The largest invoice's sats the payout panel asked at 6 or 8 for contract [take] of [record], when this run of the app saw one: what 15 is compared with (#281).
  Sats? firstOf(TradeRecord record, int take) =>
      _first[(record.robot, record.coordinatorAlias, record.orderId, take)];

  /// [sats] asked by the payout panel at 6 or 8 for contract [take] of [record]: kept when larger than what is kept, so that no earlier read of a smaller sum can make a smaller sum at 15 look unchanged (design note § 3.3 bis, point 4). `true` when it was kept, larger.
  bool keepFirst(TradeRecord record, int take, Sats sats) {
    final key = (record.robot, record.coordinatorAlias, record.orderId, take);
    final kept = _first[key];
    if (kept != null && sats.value <= kept.value) return false;
    _first[key] = sats;
    return true;
  }

  /// The largest of [firstOf] for contract [take] of [record] that the device is known to keep (#285): written by this run, or read from the device. A larger [firstOf] is still to be written.
  Sats? firstOnDeviceOf(TradeRecord record, int take) =>
      _firstOnDevice[(
        record.robot,
        record.coordinatorAlias,
        record.orderId,
        take,
      )];

  /// [sats] of contract [take] of [record] known kept on the device: raises [firstOnDeviceOf] only.
  void keptFirstOnDevice(TradeRecord record, int take, Sats sats) {
    final key = (record.robot, record.coordinatorAlias, record.orderId, take);
    final kept = _firstOnDevice[key];
    if (kept == null || sats.value > kept.value) _firstOnDevice[key] = sats;
  }

  /// The last price read for [currency] on [network], and when.
  ({P2pWalletBitcoinRate price, DateTime at})? priceOf(
    RobosatsNetwork network,
    String currency,
  ) => _prices[(network, currency)];

  void keepPrice(
    RobosatsNetwork network,
    String currency,
    P2pWalletBitcoinRate price,
    DateTime at,
  ) => _prices[(network, currency)] = (price: price, at: at);
}

/// Where the check of the step shown stands.
@immutable
sealed class PayoutRateState {
  const PayoutRateState();
}

/// Nothing to show: no step of the rule, or nothing to compare.
final class PayoutRateNone extends PayoutRateState {
  const PayoutRateNone();
}

/// The Bull wallet's price is being read for [step]; [last] the check shown when the read started, kept drawn meanwhile (its alert, its gap), only for the same step and the very sats it compared (#267): a read again at « Submit » no longer takes the alert away for up to [PayoutRateCubit.readBound]; `null` when nothing was shown or the figures changed since. At 15, [againstFirst] the alert against the first invoice of the sats compared, which needs no price and is drawn at once (#285); `null` otherwise.
final class PayoutRateReading extends PayoutRateState {
  final PayoutRateStep step;
  final PayoutRateChecked? last;
  final PayoutRateFirstCheck? againstFirst;

  const PayoutRateReading(this.step, {this.last, this.againstFirst});
}

/// The check of [step], of sats coming from [basis]; for a currency the Bull wallet does not price, of an order made here, [against] the gap in hundredths of a percent of the contract's sats against the buyer since the order was made, only beyond the owner's threshold (#237, `CheckPayoutRateUsecase.againstOf`), `null` otherwise.
final class PayoutRateChecked extends PayoutRateState {
  final PayoutRateStep step;
  final WalletRateCheck check;
  final PayoutRateBasis basis;
  final BigInt? against;

  const PayoutRateChecked(
    this.step,
    this.check, {
    this.basis = const PayoutRateAskedNow(),
    this.against,
  });
}

/// This device's records of the trade could not be opened now, so nothing of [step] was compared (#237): « Amount not checked », with « Retry », which reads them again; [given] the sats the payout panel asks at 6, 8 and 15 (`PayoutAsk.buyerSats`), for the breakdown to draw it, `null` where none is asked.
final class PayoutRateTermsUnread extends PayoutRateState {
  final PayoutRateStep step;
  final Sats? given;

  const PayoutRateTermsUnread(this.step, {this.given});
}

/// The read of [step] gives no sats the buyer receives: nothing compared, « rate not checked » said rather than nothing; [notSeen] for a contract seen late at 9 whose invoice this app never saw, whose alert is said too (#207); at 15, a contract whose amount is missing, [againstFirst] fewer sats than the first invoice, said beside it (#285).
final class PayoutRateSatsMissing extends PayoutRateState {
  final PayoutRateStep step;
  final bool notSeen;
  final PayoutRateFirstCheck? againstFirst;

  const PayoutRateSatsMissing(
    this.step, {
    this.notSeen = false,
    this.againstFirst,
  });
}

/// The state machine says the amounts of [step]'s contract do not agree: nothing compared with the Bull wallet's price, its warning said alone (security review of #182, C1 bis), but for a contract seen late at 9 whose invoice this app never saw ([notSeen]), whose alert is said beside it (third security pass of #182, R13, #207), and at 15 the alert against the first invoice ([againstFirst], #285: the two sums kept beside the state machine's alert).
final class PayoutRateAmountsDisagree extends PayoutRateState {
  final PayoutRateStep step;
  final bool notSeen;
  final PayoutRateFirstCheck? againstFirst;

  const PayoutRateAmountsDisagree(
    this.step, {
    this.notSeen = false,
    this.againstFirst,
  });
}

/// The comparison of [step] is within the owner's threshold while the screen shows an alert (`ShownAlerts.any`: a warning of the state machine, the trace of terms shown otherwise, the trace of a payout not given from this wallet; `CheckPayoutRateUsecase.reassuresBesideAlert`): nothing drawn, the alert said alone, never a reassuring line beside it (C1 of the functional review, C1 and C2 of the security review of #249, for any buyer).
final class PayoutRateAlertAlone extends PayoutRateState {
  final PayoutRateStep step;

  const PayoutRateAlertAlone(this.step);
}

/// What a line of the rule says, to tell whether a read changed it.
enum PayoutRateVerdict {
  none,
  reading,
  within,
  warns,
  notPriced,
  unverified,
  satsMissing,
  disagree,

  /// A currency the Bull wallet does not price, with the alert of a gap against the buyer since the order was made (#237).
  notPricedAgainst,

  /// The trade's records could not be opened: nothing compared (#237).
  termsUnread,

  /// Nothing drawn beside an alert of the state machine ([PayoutRateAlertAlone]).
  alertAlone,

  /// At 15, not compared with the first invoice, nothing kept in this run (#285): an orange alert of its own, beside a gap within the threshold (never drawn beside it). The press goes on to it as to [within], which it was before #285 (functional review of #285, C5).
  firstUnknown,

  /// At 15, not compared with the first invoice, never given from this device (#285): as [firstUnknown], its explanation saying so.
  firstNotSeen,

  /// At 15, fewer sats than the invoice of 6 or 8 (#281), the Bull wallet's price within the threshold or not: told apart from a warning of the price, so that a press stops when one becomes the other (security review of #285, R1).
  fewer,

  /// At 15, the state machine's alert beside fewer sats than the invoice of 6 or 8 (#285): told apart from [disagree] and [fewer] (security review of #285, R1).
  disagreeFewer,

  /// At 15, the state machine's alert beside « Not compared with the first invoice » (#285): told apart from [firstUnknown] and [disagree] (security review of #285, R1).
  disagreeFirstUnknown,

  /// As [disagreeFirstUnknown], the first invoice never given from this device.
  disagreeFirstNotSeen,

  /// At 15, « rate not checked » for a contract whose amount is missing, beside fewer sats than the invoice of 6 or 8 (#285): told apart from [satsMissing] and [fewer].
  satsMissingFewer,
}

/// The owner's payment rule on a buyer's side (#182, design note § 3.3), on the trade screen: the only caller of [CheckPayoutRateUsecase], for an order made here whose user buys and, since #249, for an order taken here whose user buys ([CheckPayoutRateUsecase.termsOf]; a seller's trade never sees it, not even « reading »).
///
/// What is compared follows each read of the order shown, at once, with the price already read: another figure at the same step is compared again (security review of #182, C1). The Bull wallet's price is read (one request outside Tor, [CheckPayoutRateUsecase.priceOf]) only while the screen is shown (the screen does not call [show] when hidden), and only when a step has something to compare and: no price of the currency was read in this run of the app; or the step is shown for the first time, appears anew (the screen built or shown again, the app back) or moves to another status (8 after 6) while the last read is [freshFor] old (or could not be read, for a step this page shows for the first time at that kind of status, as the first 15 after 6 or 8; since #283 a step already shown at the same status that comes back after a read that failed waits [freshFor] like any other, where before it read again at once: the coordinator's rhythm at 15 ↔ 13; 8 after 6, the same step at another status that is no step shown anew, waits too); or « Submit » or « Confirm … sent » is pressed while it is [freshFor] old ([beforeAct]); or « Retry » after a price that could not be read. A new read of the same status, which the trade's watch brings at its own cadence, never reads it: never in a loop.
class PayoutRateCubit extends Cubit<PayoutRateState> {
  final TradeRecord record;
  final PayoutRateTermsOf _termsOf;
  final PayoutRatePriceOf _priceOf;
  final PayoutRateMemory memory;

  /// Where the largest invoice asked at 6 or 8 per contract is read from (schema 16, #285); `null` keeps it in [memory] only, as before schema 16.
  final PayoutRateFirstOf? _firstOf;

  /// Where it is kept on the device (#285); `null` as [_firstOf].
  final PayoutRateKeepFirst? _keepFirst;

  /// The contracts whose first invoice kept on the device this page read into [memory]: read once per contract and page; a read that failed is tried again at the next status shown.
  final Set<int> _firstsRead = {};

  /// The clock of the reads' age.
  final DateTime Function() now;

  /// How old a price may be when its step is shown again or acted on: older, it is read again (the create form's own bound, `MakeOrderCubit.staleAfter`).
  static const Duration freshFor = Duration(minutes: 3);

  /// How long a read is awaited, past which the price is taken as not read (the shell's own bound, `ReadWalletRateUsecase.readBound`).
  static const Duration readBound = Duration(seconds: 15);

  PayoutRateTerms? _terms;
  bool _termsRead = false;
  Future<PayoutRateTermsRead?>? _termsReading;

  /// Whether the last reading of the terms found this device's records unreadable (#237): tried again at « Retry » and when the step is shown anew, never at the watch's cadence, and never kept as the answer for the page's life.
  bool _unreadable = false;

  /// The steps this page has shown, each with the kind of status it was shown at, for the bound of the reads after a failure (#283): a step shown for the first time at a status reads once after a read that failed, a step that comes back at a status already shown does not before [freshFor]; with the status, so that the first 15 after 6 or 8, of the same step, reads once while 13 → 15 stays bounded (verification of the review of #283, V-R1).
  final Set<(PayoutRateStep, Type)> _shownSteps = {};

  /// The status shown last, its step and its kind (8 after 6 is the same step at another status).
  TradeSeen? _seen;
  PayoutRateStep? _step;
  Type? _status;

  /// The price read under way, which every caller awaits rather than reading again.
  Future<void>? _reading;

  PayoutRateCubit(
    this.record, {
    required PayoutRateTermsOf terms,
    required PayoutRatePriceOf price,
    required this.memory,
    required this.now,
    this._firstOf,
    this._keepFirst,
  }) : _termsOf = terms,
       _priceOf = price,
       super(const PayoutRateNone());

  /// A buyer's trade, made or taken here: which of them the rule compares, [CheckPayoutRateUsecase.termsOf] says.
  bool get _applies => record.role == TradeRole.buyer;

  /// The screen shows [seen]: what it compares is compared at once with the price read, and the price read as the class says, [appeared] when the step appears anew (the screen built, shown again, the app back).
  Future<void> show(TradeSeen seen, {bool appeared = false}) async {
    if (!_applies || isClosed) return;
    final step = PayoutRateStep.of(seen.status);
    if (step == null || !seen.stored) {
      // Compared with the step shown before this one, before it is forgotten: a step gone (a read refused while waiting, the order at 10) leaves nothing of its check, so that no line of it stays where the screen shows none (security review of #219, C1; before, `_step` was cleared first and the check stayed).
      final changed = step != _step;
      if (step == null) {
        _seen = null;
        _step = null;
        _status = null;
      }
      if (state is! PayoutRateNone && changed) {
        emit(const PayoutRateNone());
      }
      return;
    }
    final newStep = step != _step;
    final moved =
        !newStep && _status != null && _status != seen.status.runtimeType;
    _seen = seen;
    _step = step;
    _status = seen.status.runtimeType;
    final PayoutRateTermsRead? found;
    if (_termsRead) {
      found = _terms;
    } else if (_unreadable && !(newStep || appeared || moved)) {
      // Records that could not be read are read again only when the step is shown anew or at « Retry », never at the watch's cadence (#237).
      found = const PayoutRateTermsUnreadable();
    } else {
      // « Reading » before the terms are known only for an order made here, as since #182: a taker buyer whose terms give nothing to compare never sees it (R6 of the functional review of #249); one whose terms are compared sees it once the price is asked.
      if (record.origin == TradeOrigin.madeHere) {
        emit(PayoutRateReading(step));
      }
      found = await _readTerms();
    }
    // A later show took over meanwhile: it does the rest.
    if (isClosed || !identical(_seen, seen)) return;
    final PayoutRateTerms terms;
    switch (found) {
      case null:
        // The rule does not compare this trade: nothing said, none emitted again over none.
        if (state is! PayoutRateNone) emit(const PayoutRateNone());
        return;
      case PayoutRateTermsUnreadable():
        // Never silent: the silence of the rule says « checked, nothing wrong » (#237).
        emit(PayoutRateTermsUnread(step, given: _givenOf(seen)));
        return;
      case final PayoutRateTerms readable:
        terms = readable;
    }
    // What this device kept of the contract's first invoice (#285), read before anything is compared: after a restart 15 is compared with it as before the restart. Never another contract's: the key is the contract.
    if (!_firstsRead.contains(step.take) && _firstOf != null) {
      await _readFirst(step.take);
      if (isClosed || !identical(_seen, seen)) return;
    }
    final subject = _subjectOf(terms, seen);
    final kept = memory.priceOf(record.network, terms.currency.code);
    final stale = kept == null || !now().isBefore(kept.at.add(freshFor));
    final unread = kept?.price is P2pWalletRateUnavailable;
    // After a read that failed, a step shown for the first time at its kind of status by this page reads once, as before (the first 15 after 6 or 8 too); a step already shown at the same status that comes back (15 ↔ 13, 9 ↔ 10, 6 or 8 ↔ 7, at the coordinator's rhythm) reads again only once the last read, answered or not, is [freshFor] old (security review of #237, R3; #283 and its review, C1); « Retry » always reads.
    final shown = (step, seen.status.runtimeType);
    final firstShown = newStep && !_shownSteps.contains(shown);
    _shownSteps.add(shown);
    final read =
        subject is PayoutRateCompared &&
        _reading == null &&
        (kept == null ||
            ((newStep || appeared || moved) &&
                (stale || (firstShown && unread))));
    if (read) {
      await _read(terms, subject);
    } else {
      _emitFor(
        step,
        terms,
        seen,
        subject,
        _reading == null ? kept?.price : null,
      );
    }
  }

  /// « Retry »: the price read again, only after a price that could not be read; after records that could not be read (#237), the records opened again (nothing sent), then, when they give the terms, the step checked as when it is shown anew, which may read the price.
  Future<void> retry() async {
    if (isClosed) return;
    if (state is PayoutRateTermsUnread) {
      final seen = _seen;
      if (seen != null) await show(seen, appeared: true);
      return;
    }
    final terms = _terms;
    if (terms == null) return;
    if (state case PayoutRateChecked(check: WalletRateUnverified())) {
      final seen = _seen;
      await _read(terms, seen == null ? null : _subjectOf(terms, seen));
    }
  }

  /// Before « Submit » gives the payout, or before the dialog of « Confirm … sent » opens (decided by the coordinator of the work after the reviews of #182): a price read under way is awaited, and a price [freshFor] old read again (within [readBound]); `true` when the line shown did not change, or now says the sats are within the margin with no warning (the press goes on: a line that became « within the margin », from a read under way as from « rate not checked » or a warning, never stops it, third functional pass of #182, #207), `false` when it changed to any other line, which the screen then shows, and a second press goes on. Nothing is ever blocked.
  Future<bool> beforeAct() async {
    final terms = _terms;
    final seen = _seen;
    if (!_applies || isClosed || terms == null || seen == null) return true;
    final before = verdictOf(state);
    final reading = _reading;
    if (reading != null) {
      await reading;
    } else if (_subjectOf(terms, seen) case final PayoutRateCompared subject) {
      final kept = memory.priceOf(record.network, terms.currency.code);
      if (kept == null || !now().isBefore(kept.at.add(freshFor))) {
        await _read(terms, subject);
      }
    }
    if (isClosed) return false;
    final after = verdictOf(state);
    return after == before || _goesOn(after);
  }

  /// The lines a press goes on to whatever was shown before: « within the margin », and at 15 « Not compared with the first invoice » beside it, which was « within the margin » before #285 and is drawn the same while the price is read (functional review of #285, C5: « Submit » as before).
  static bool _goesOn(PayoutRateVerdict verdict) =>
      verdict == PayoutRateVerdict.within ||
      verdict == PayoutRateVerdict.firstUnknown ||
      verdict == PayoutRateVerdict.firstNotSeen;

  /// What the line of [state] says.
  static PayoutRateVerdict verdictOf(PayoutRateState state) => switch (state) {
    PayoutRateNone() => PayoutRateVerdict.none,
    PayoutRateReading() => PayoutRateVerdict.reading,
    // A contract seen late whose invoice this app never saw is an alert of its own (#207).
    PayoutRateSatsMissing(notSeen: true) ||
    PayoutRateAmountsDisagree(notSeen: true) => PayoutRateVerdict.warns,
    PayoutRateSatsMissing(
      againstFirst: PayoutRateFirstCheck(basis: PayoutRateBelowFirst()),
    ) =>
      PayoutRateVerdict.satsMissingFewer,
    PayoutRateSatsMissing() => PayoutRateVerdict.satsMissing,
    // At 15, beside the state machine's alert, the alert against the first invoice (#285), a verdict of its own (security review of #285, R1).
    PayoutRateAmountsDisagree(:final againstFirst?) =>
      switch (againstFirst.basis) {
        PayoutRateBelowFirst() => PayoutRateVerdict.disagreeFewer,
        PayoutRateFirstUnknown() => PayoutRateVerdict.disagreeFirstUnknown,
        PayoutRateFirstNotSeen() => PayoutRateVerdict.disagreeFirstNotSeen,
        _ => PayoutRateVerdict.disagree,
      },
    PayoutRateAmountsDisagree() => PayoutRateVerdict.disagree,
    PayoutRateAlertAlone() => PayoutRateVerdict.alertAlone,
    PayoutRateTermsUnread() => PayoutRateVerdict.termsUnread,
    PayoutRateChecked(:final check, :final basis, :final against) =>
      switch (check) {
        // A coordinator's figure that moved since the invoice is an alert of its own, whatever the price says; at 15, fewer sats than at 6 or 8 too (#281), told apart (security review of #285, R1).
        _ when basis is PayoutRateBelowFirst => PayoutRateVerdict.fewer,
        _ when basis is PayoutRateTold || basis is PayoutRateNotSeen =>
          PayoutRateVerdict.warns,
        // Within the threshold, not compared with the first invoice: an orange alert of its own (#285).
        WalletRateCompared(warns: false) => _againstFirstVerdict(
          basis,
          PayoutRateVerdict.within,
        ),
        WalletRateCompared() => PayoutRateVerdict.warns,
        WalletRateNotPriced() when against != null =>
          PayoutRateVerdict.notPricedAgainst,
        WalletRateNotPriced() => PayoutRateVerdict.notPriced,
        WalletRateUnverified() => PayoutRateVerdict.unverified,
      },
  };

  /// The verdict of « Not compared with the first invoice » beside a gap within the threshold ([basis], #285), [otherwise] for any other basis.
  static PayoutRateVerdict _againstFirstVerdict(
    PayoutRateBasis basis,
    PayoutRateVerdict otherwise,
  ) => switch (basis) {
    PayoutRateFirstUnknown() => PayoutRateVerdict.firstUnknown,
    PayoutRateFirstNotSeen() => PayoutRateVerdict.firstNotSeen,
    _ => otherwise,
  };

  /// The terms read from this device's records, kept for the page's life once read; records that could not be read are not kept, and read again at the next call (#237).
  Future<PayoutRateTermsRead?> _readTerms() async {
    if (_termsRead) return _terms;
    final read = await (_termsReading ??= _termsOf(record));
    _termsReading = null;
    switch (read) {
      case PayoutRateTermsUnreadable():
        _unreadable = true;
      case final PayoutRateTerms? terms:
        _unreadable = false;
        _terms = terms;
        _termsRead = true;
    }
    return read;
  }

  /// The first invoice of contract [take] kept on the device, into [memory] (larger only), known kept there; nothing kept, or records that cannot be read now, leave [memory] as it is: compared as before schema 16.
  Future<void> _readFirst(int take) async {
    final read = _firstOf;
    if (read == null) return;
    switch (await read(record, take)) {
      case Ok(:final value):
        _firstsRead.add(take);
        if (value != null) {
          memory.keepFirst(record, take, value);
          memory.keptFirstOnDevice(record, take, value);
        }
      case Err():
        break;
    }
  }

  /// The sats the payout panel asks at [seen] (6, 8 and 15), for the breakdown to draw « Amount not checked » beside them; `null` where none is asked.
  Sats? _givenOf(TradeSeen seen) => switch (PayoutAsk.of(record, seen)) {
    Ok(:final value) => value.buyerSats,
    Err() => null,
  };

  /// What [seen] compares, the figures of 6 and 8 it shows kept for 9 and for 15 (never those of 15, which is compared with them, #281).
  PayoutRateSubject? _subjectOf(PayoutRateTerms terms, TradeSeen seen) {
    final take = seen.status.trail.take;
    final subject = CheckPayoutRateUsecase.subjectFor(
      record,
      terms,
      seen,
      asked: memory.askedOf(record, take),
      first: memory.firstOf(record, take),
    );
    final (keep, keepFirst) = switch (subject) {
      PayoutRateCompared(:final keep, :final keepFirst) ||
      PayoutRateMismatch(:final keep, :final keepFirst) => (keep, keepFirst),
      // The contract's amount missing: its invoice kept for 15 only, 9 comparing nothing then (#285).
      PayoutRateNoSats(:final keepFirst) => (null, keepFirst),
      _ => (null, null),
    };
    if (keep != null) memory.keepAsked(record, take, keep);
    if (keepFirst != null) memory.keepFirst(record, take, keepFirst);
    // The largest first invoice of the memory is kept on the device too (#285), the database raising it only: never lowered, never by the invoice of 15 (`keepFirst` is `null` there, and the memory holds only sums of 6 and 8). Written without waiting while the device is not known to keep it, so that a write that failed is tried again at the next status shown of the contract (security review of PR 420, finding 2).
    final store = _keepFirst;
    final first = memory.firstOf(record, take);
    final onDevice = memory.firstOnDeviceOf(record, take);
    if (store != null &&
        first != null &&
        (onDevice == null || onDevice.value < first.value)) {
      unawaited(_store(store, take, first));
    }
    return subject;
  }

  /// Writes [sats], the first invoice of contract [take] the memory keeps, on the device; known kept only once the write says so.
  Future<void> _store(PayoutRateKeepFirst store, int take, Sats sats) async {
    if (await store(record, take, sats)) {
      memory.keptFirstOnDevice(record, take, sats);
    }
  }

  /// The state of [step] for [subject], of [seen], at [price]: a comparison within the threshold beside an alert the screen shows is [PayoutRateAlertAlone] ([CheckPayoutRateUsecase.reassuresBesideAlert]).
  void _emitFor(
    PayoutRateStep step,
    PayoutRateTerms terms,
    TradeSeen seen,
    PayoutRateSubject? subject,
    P2pWalletBitcoinRate? price,
  ) {
    if (isClosed) return;
    emit(switch (subject) {
      null => const PayoutRateNone(),
      PayoutRateNoSats(:final notSeen, :final againstFirst) =>
        PayoutRateSatsMissing(
          step,
          notSeen: notSeen,
          againstFirst: againstFirst,
        ),
      PayoutRateMismatch(:final notSeen, :final againstFirst) =>
        PayoutRateAmountsDisagree(
          step,
          notSeen: notSeen,
          againstFirst: againstFirst,
        ),
      final PayoutRateCompared compared => switch (price) {
        // A read under way: the check shown kept drawn while it reads, for the same sats only (#267); at 15 the alert against the first invoice drawn at once (#285).
        null => PayoutRateReading(
          step,
          last: _lastFor(step, terms, compared, seen),
          againstFirst: CheckPayoutRateUsecase.firstCheckOf(compared),
        ),
        final price => switch (CheckPayoutRateUsecase.compareFor(
          terms,
          compared,
          price,
        )) {
          final check
              when CheckPayoutRateUsecase.reassuresBesideAlert(
                seen,
                check,
                compared.basis,
              ) =>
            PayoutRateAlertAlone(step),
          final check => PayoutRateChecked(
            step,
            check,
            basis: compared.basis,
            // A currency the Bull wallet does not price, an order made here: the gap against the buyer since the order was made, beyond the owner's threshold only (#237).
            against: CheckPayoutRateUsecase.againstOf(terms, check, seen),
          ),
        },
      },
    });
  }

  /// The check of [step] the screen shows now (or kept while a read runs), when it compared the very sats of [subject] from the same basis and [seen] would still draw it as it is: what [PayoutRateReading.last] keeps drawn while the price is read again (#267); `null` otherwise, so that a check of other figures is never drawn beside these, a comparison within the threshold never beside an alert the screen shows meanwhile ([CheckPayoutRateUsecase.reassuresBesideAlert], C1 of both reviews of #267), and the gap since the order was made never kept for other sats of the order ([CheckPayoutRateUsecase.againstOf], R4 of the functional review of #267).
  PayoutRateChecked? _lastFor(
    PayoutRateStep step,
    PayoutRateTerms terms,
    PayoutRateSubject? subject,
    TradeSeen? seen,
  ) {
    final shown = switch (state) {
      PayoutRateReading(:final last) => last,
      final PayoutRateChecked checked => checked,
      _ => null,
    };
    if (shown == null ||
        seen == null ||
        subject is! PayoutRateCompared ||
        shown.step != step ||
        shown.check.asked != subject.received ||
        shown.basis != subject.basis ||
        CheckPayoutRateUsecase.reassuresBesideAlert(
          seen,
          shown.check,
          shown.basis,
        ) ||
        CheckPayoutRateUsecase.againstOf(terms, shown.check, seen) !=
            shown.against) {
      return null;
    }
    return shown;
  }

  /// One read of the price at a time, [subject] what the step shown compares when it starts; its answer compared with what the step shown compares when it lands, never with what it compared when asked.
  Future<void> _read(PayoutRateTerms terms, PayoutRateSubject? subject) {
    final step = _step;
    if (step != null && !isClosed) {
      emit(
        PayoutRateReading(
          step,
          last: _lastFor(step, terms, subject, _seen),
          // At 15 the alert against the first invoice needs no price: drawn while it is read (#285).
          againstFirst: CheckPayoutRateUsecase.firstCheckOf(subject),
        ),
      );
    }
    return _reading ??= () async {
      P2pWalletBitcoinRate price;
      try {
        price = await _priceOf(record, terms).timeout(readBound);
      } on TimeoutException {
        price = const P2pWalletRateUnavailable();
      }
      memory.keepPrice(record.network, terms.currency.code, price, now());
      _reading = null;
      final seen = _seen;
      final step = _step;
      if (isClosed || seen == null || step == null) return;
      _emitFor(step, terms, seen, _subjectOf(terms, seen), price);
    }();
  }
}
