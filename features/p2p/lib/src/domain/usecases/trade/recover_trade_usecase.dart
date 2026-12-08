import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../../found_order.dart';
import '../../network_garage_key.dart';
import '../../p2p_failure.dart';
import '../../repositories/robot_binding_repository.dart';
import '../../repositories/trade_record_repository.dart';
import '../../repositories/words_note_repository.dart';
import '../../robot_binding.dart';
import '../../robot_request_limiter.dart';
import '../../trade/trade_terms.dart';
import '../../trade_record.dart';
import '../../trade_robots.dart';
import '../../words_note_links.dart';
import '../release_robot_usecase.dart';
import 'trade_reader.dart';

/// The order of a robot found again (#354, step 6 of `docs/design/garage-key-from-the-words.md`, § 5 « The order of a robot opens »), read once for its read-only sheet, and recorded recovered and closed when it ended with nothing left due.
///
/// - The robot is derived from the Garage Key the vault holds for its network, as a trade's robot is (`TradeRobots.robotOfSlot`); the coordinator is the one of its binding, read from the feature's database before anything leaves, never one a screen gives: nothing is sent without a binding, on the other network, to a coordinator the list no longer gives that identity, nor for a binding the note of the words bound again and set aside after a `RobotUnknown` (that answer said again, as `ReadRobotOnCoordinatorUsecase` says it).
/// - One `GET /api/order/` of the order the panel named, with the robot's short header (no key, never a first contact), through the robot's places ([RobotRequestLimiter]) under the caller's [RobotCallOwner], which [release] lets go when the sheet closes.
/// - The answer must be the order asked (the package refuses another number) and the robot one of its participants; an order at an end that leaves nothing due (14, 5, 17, 18) is recorded recovered and closed, in one write ([TradeRecordRepository.recordFoundOrder]); 13, 15, a cancelled order (1043, which does not say the robot's side) and any other status are shown and never recorded.
/// - Since #354's second step (PR A, decided on 2026-12-03, as the official client opens the active order of a robot on its trade screen), an order still in progress that the robot takes is taken over by that same read, while its sheet is shown: the record, of origin `recovered`, open, the terms of this read ([TradeTerms.found], nothing this device ever accepted, no ceiling) and the first trail, in one transaction ([TradeRecordRepository.recordTakeOver]); the sheet then gives way to the trade screen ([FoundOrderTakenOver]). Since #359's third pull request (its second part) an order the robot made is taken over the same way, its found terms a maker's ([FoundSide.isMaker]), and its trade screen is a maker's (the pause, the cancel before any take, no renewal). Since #378 (decided on 2026-12-08) a robot a link of the note places at another coordinator too ([RobotLinkBound.others]) is taken over the same way, at the coordinator of its binding: the other link stays written and is never read, the other coordinator gets nothing, and the robot stays out of new trades.
/// - It writes no payment, no payout: a trade taken over is paid by the wallet only from its trade screen, after the user's confirmation (`PayBondFromWalletUsecase`, #359's second pull request), and a found order at an end holds no terms, never letting the app believe it knows what the user accepted (design note § 7).
/// - Since #365 (the history after a restore, decided on 2026-12-06), [recordEnded] reads the last order of a robot the note of the words bound again, from the background pass of `WordsNoteBindings`, with no screen: the same read, the same refusals and the same record of an order at an end, but never a take-over, whatever the order, and no condition of a sheet still shown (a deliberate departure from R3 of the functional review of PR 356, for this pass only).
///
/// The only caller of [TradeRecordRepository.recordFoundOrder] and [TradeRecordRepository.recordTakeOver] (`robot_bindings_architecture_test.dart`).
final class RecoverTradeUsecase {
  final TradeRobots _robots;
  final RobotBindingRepository _bindings;
  final TradeRecordRepository _records;
  final TradeReader _reader;
  final RobotRequestLimiter _limiter;
  final ReleaseRobotUsecase _release;
  final Federation _federation;

  /// The links of the note of the words read, where the shell lent the relays; `null` otherwise, and no link is read.
  final WordsNoteRepository? _notes;

  const RecoverTradeUsecase(
    this._robots,
    this._bindings,
    this._records,
    this._reader,
    this._limiter,
    this._release,
    this._federation, {
    this._notes,
  });

  /// The record this device holds of [robot]'s order [orderId], made or taken here or found again, `null` when it holds none: the Garage opens the trade screen of a record made or taken here, the sheet otherwise. It reads only.
  Future<Result<TradeRecord?, P2pFailure>> heldRecordOf(
    RobotSlot robot,
    int orderId,
  ) async {
    final Result<List<TradeRecord>, P2pFailure> records;
    try {
      records = await _records.watchTrades(robot.network).first;
    } on StateError {
      return const Err(P2pStorageFailure());
    }
    return switch (records) {
      Ok(:final value) => Ok(
        value
            .where(
              (record) => record.robot == robot && record.orderId == orderId,
            )
            .firstOrNull,
      ),
      Err(:final failure) => Err(failure),
    };
  }

  /// One read of order [orderId] by [robot] at the coordinator of its binding, and its record when it ended with nothing left due.
  ///
  /// The device's records are read first: records that cannot be read send nothing and are said as such ([P2pStorageFailure]), so that the Garage, which could not tell whether it holds the order, opens the sheet and lets it say why (functional review of PR 356, R5).
  /// The record is written only while [stillShown] holds when the answer comes, its sheet still on the screen: an order whose sheet was left during its read is not recorded unseen (functional review of PR 356, R3).
  Future<FoundOrderRead> read(
    RobotSlot robot,
    int orderId, {
    required RobotCallOwner owner,
    required bool Function() stillShown,
  }) => _read(robot, orderId, owner: owner, stillShown: stillShown);

  /// One read of order [orderId], the last order a read of [robot] at the coordinator of its binding named, from the background pass of the history after a restore (#365, `WordsNoteBindings`): as [read], with its refusals and its record of an order at an end that leaves nothing due, recorded at [at], the moment the pass began, but with no screen, so never a take-over (an order still in progress is shown to nobody and left to the take-over of a tap, #359) and no condition of a sheet still shown.
  Future<FoundOrderRead> recordEnded(
    RobotSlot robot,
    int orderId, {
    required RobotCallOwner owner,
    required DateTime at,
  }) => _read(robot, orderId, owner: owner, at: at);

  /// [read] with a sheet ([stillShown] given), [recordEnded] without one ([stillShown] `null`, never a take-over).
  Future<FoundOrderRead> _read(
    RobotSlot robot,
    int orderId, {
    required RobotCallOwner owner,
    bool Function()? stillShown,
    DateTime? at,
  }) async {
    if (await heldRecordOf(robot, orderId) case Err(:final failure)) {
      return FoundOrderRefused(failure);
    }
    final NetworkRobot derived;
    switch (await _robots.robotOfSlot(robot)) {
      case Ok(:final value):
        derived = value;
      case Err(:final failure):
        return FoundOrderRefused(failure);
    }
    // Opened before the binding is read, so that a release by [owner] during that read stops the request before it leaves.
    final requests = _limiter.open(derived.identity.sessionKey, owner: owner);
    try {
      final RobotStanding standing;
      switch (await _bindings.standingOf(robot)) {
        case Ok(:final value):
          standing = value;
        case Err(:final failure):
          return FoundOrderRefused(failure);
      }
      final binding = standing.binding;
      if (binding == null) {
        return const FoundOrderRefused(RobotNotBoundFailure());
      }
      if (standing.isBoundOnOtherNetwork) {
        return const FoundOrderRefused(RobotBoundToAnotherCoordinatorFailure());
      }
      final coordinator = _federation.byAlias(binding.coordinator.alias);
      final identity = coordinator == null
          ? null
          : CoordinatorIdentity.of(coordinator, robot.network);
      if (coordinator == null || identity == null) {
        return const FoundOrderRefused(RobotCoordinatorChangedFailure());
      }
      if (binding.admits(identity) case Err(:final failure)) {
        return FoundOrderRefused(failure);
      }
      // A binding the note set aside is never read again. A link that places the robot elsewhere too (#349, [RobotLinkBound.others]) no longer keeps its trade read-only since #378 (decided on 2026-12-08, as the official client takes up the active order where a coordinator announces one): the order is read at the coordinator of the binding alone, and the other coordinator gets nothing.
      if (_notes case final notes?) {
        switch (await notes.linksNaming(robot)) {
          case Ok(:final value):
            if (WordsNoteLinks.linksOf(
                  value,
                  bound: binding.coordinator,
                  network: robot.network,
                  federation: _federation,
                )
                case RobotLinkBound(setAside: true)) {
              // Bound again from a note and set aside by a `RobotUnknown` of its coordinator: never read again of the app's own accord, the answer recorded said again, nothing sent.
              return const FoundOrderNotRead(RobotUnknown());
            }
          case Err(:final failure):
            return FoundOrderRefused(failure);
        }
      }
      final Result<CoordinatorOrder, CoordinatorFailure> answer;
      switch (await _reader.readOrderOf(
        requests,
        robot.network,
        orderId,
        derived,
        coordinator,
      )) {
        case Ok(:final value):
          answer = value;
        case Err(:final failure):
          return FoundOrderRefused(failure);
      }
      final CoordinatorOrder order;
      switch (answer) {
        case Ok(:final value):
          order = value;
        case Err(failure: OrderCancelled()):
          return const FoundOrderShown(FoundOrderCancelled());
        case Err(:final failure):
          return FoundOrderNotRead(failure);
      }
      // The package refuses an answer about another number; checked again here, with the robot's part in it.
      if (order.id != orderId || !order.isParticipant) {
        return const FoundOrderNotParticipant();
      }
      final view = FoundOrderView.of(order);
      if (view case FoundOrderAtEnd(:final end)) {
        final role = switch (order.isBuyer) {
          true => TradeRole.buyer,
          false => TradeRole.seller,
          null => null,
        };
        // A sheet left during the read records nothing: the user never saw this end. The background pass has no sheet (#365).
        if (role == null || !(stillShown?.call() ?? true)) {
          return FoundOrderShown(view);
        }
        return switch (await _records.recordFoundOrder(
          robot,
          identity,
          orderId: orderId,
          role: role,
          end: end,
          at: at,
        )) {
          Ok(:final value) => FoundOrderShown(view, recorded: value),
          // Recorded at an earlier opening, or held as a trade of this device: nothing more to write.
          Err(failure: TradeAlreadyRecordedFailure()) => FoundOrderShown(view),
          Err(:final failure) => FoundOrderShown(view, recordProblem: failure),
        };
      }
      // Only from a sheet still shown: the background pass never takes a trade over (#365). Its taker or, since #359's third pull request, its maker: one side, never both.
      if (view case FoundOrderInProgress()
          when order.isTaker != order.isMaker &&
              stillShown != null &&
              stillShown()) {
        return _takeOver(robot, identity, order, view);
      }
      return FoundOrderShown(view);
    } finally {
      requests.close();
    }
  }

  /// The take-over of [order], an order still in progress for its coordinator that [robot] takes or, since #359's third pull request, made (#354, PR A, decided on 2026-12-03: as the official client opens the active order of a robot on its trade screen): its terms are this very read's ([TradeTerms.found], nothing this device ever accepted), its first trail this read over a trail whose history is unknown ([TradeReader.firstFoundTrail]), written with the record in one transaction ([TradeRecordRepository.recordTakeOver]). Terms the read cannot give, a record already there or a write refused leave the sheet as it is, read-only, [view] shown.
  Future<FoundOrderRead> _takeOver(
    RobotSlot robot,
    CoordinatorIdentity identity,
    CoordinatorOrder order,
    FoundOrderView view,
  ) async {
    final at = _reader.now();
    final TradeTerms<FoundSide> terms;
    switch (TradeTerms.found(order, readAt: at)) {
      case Ok(:final value):
        terms = value;
      case Err():
        return FoundOrderShown(view);
    }
    // A maker's trade too since #359's third pull request (its second part): found terms of the side the read gives, `maker` or `taker`, and a first trail of that side (a maker's holds the contract its read shows, as contract 0).
    final trail = _reader.firstFoundTrail(terms, order, at: at);
    return switch (await _records.recordTakeOver(
      robot,
      identity,
      orderId: terms.orderId,
      role: terms.role,
      terms: terms.record,
      trail: trail.record,
    )) {
      Ok(:final value) => FoundOrderTakenOver(value),
      // A robot serves once: a record of it already on this device (a found order recorded at an end, or written meanwhile) is never taken over again.
      Err(failure: TradeAlreadyRecordedFailure()) => FoundOrderShown(view),
      Err(:final failure) => FoundOrderShown(view, recordProblem: failure),
    };
  }

  /// Lets go of [robot] when its sheet is gone: the requests of [owner] still waiting are dropped, and the robot's sessions closed once nothing else uses it ([ReleaseRobotUsecase]).
  Future<void> release(RobotSlot robot, {required RobotCallOwner owner}) async {
    if (await _robots.robotOfSlot(robot) case Ok(:final value)) {
      await _release.execute(value, owner: owner);
    }
  }
}
