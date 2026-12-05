import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../network_garage_key.dart';
import '../p2p_failure.dart';
import '../repositories/robot_binding_repository.dart';
import '../repositories/words_note_repository.dart';
import '../robot_binding.dart';
import '../robot_on_coordinator_face.dart';
import '../robot_request_limiter.dart';
import '../words_note_links.dart';
import 'fetch_robot_usecase.dart';

/// Reads a robot of this device back from the coordinator it is bound to, as the Garage does each time it shows a bound robot: no key is sent, nothing is created, and nothing is stored.
///
/// The coordinator is the one the robot's binding names, read from the feature's database: a screen never chooses it.
/// Both networks are accepted: the robot's network is that of its key's slot, which follows the wallet's (owner's decision of 2026-11-12); nothing here moves money.
///
/// Where the note of the words is kept ([_notes], #81, design note § 4), the links that name the robot are read with its binding: a binding bound again from a note whose coordinator answered `RobotUnknown` is set aside, and is read no more (the call answers that `RobotUnknown` again, nothing sent); a `RobotUnknown` of such a binding sets it aside, and a robot shown without an active order is recorded as seen closed (`WordsNoteLinks.recordRead`).
final class ReadRobotOnCoordinatorUsecase {
  final FetchRobotUsecase _fetch;
  final RobotBindingRepository _bindings;
  final RobotRequestLimiter _limiter;
  final Federation _federation;

  /// The links of the note of the words read, where the shell lent the relays; `null` otherwise, and no link is read.
  final WordsNoteRepository? _notes;
  final DateTime Function() _clock;

  ReadRobotOnCoordinatorUsecase(
    this._fetch,
    this._bindings,
    this._limiter,
    this._federation, {
    this._notes,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// [robot] read back from its coordinator with the short header, its key pair proven by its token, through the places of the coordinator in [RobotRequestLimiter].
  ///
  /// The binding is read first, and nothing is sent when it does not name a coordinator of the robot's network: [RobotNotBoundFailure] for a robot sent to no coordinator, [RobotBoundToAnotherCoordinatorFailure] for one bound on the other network, [RobotCoordinatorChangedFailure] for a coordinator that the federation list of this version of the app no longer has on that network, [P2pStorageFailure] for a database that cannot be read.
  /// [FetchRobotUsecase] checks the binding again against the coordinator as the list gives it now.
  /// A busy answer of the transport is sent again after a growing wait, as [RobotRequestLimiter] says; [RobotCoordinatorBusyFailure] when that does not get through, and [RobotReleasedFailure] once the robot was released, from the start of the call, the read of the binding included: nothing is then bound or sent.
  /// The inner result is what the coordinator answered, checked: [RobotUnknown] for a robot bound there whose first contact never created it, or its robot shown as a [RobotOnCoordinatorFace].
  /// With [seenClosedByCaller], a robot shown without an active order is not recorded as seen closed here: the background pass of the history after a restore (`WordsNoteBindings`, #365) records it once it has dealt with the robot's last order, so that a read of that order which fails, or an app closed in between, never loses the robot; a `RobotUnknown` still sets the binding aside at once.
  Future<Result<Result<RobotOnCoordinatorFace, CoordinatorFailure>, P2pFailure>>
  execute(
    NetworkRobot robot, {
    RobotCallOwner? owner,
    bool seenClosedByCaller = false,
  }) async => switch (await _read(
    robot,
    owner: owner,
    seenClosed: !seenClosedByCaller,
  )) {
        Err(:final failure) => Err(failure),
        Ok(value: Err(:final failure)) => Ok(Err(failure)),
        Ok(value: Ok(value: final known)) => Ok(
          Ok(RobotOnCoordinatorFace.of(known, alreadyExisted: false)),
        ),
      };

  /// The key pair of [robot] as its coordinator holds it, read back exactly as [execute] reads it and proven by the robot's token, still locked: for the keyring of a trade only (`TradeKeyring`, #90, design note § 3.4), which unlocks it away from the UI isolate to sign the trade's payout.
  ///
  /// The refusals and the failures are [execute]'s; a read back sends no key, so the pair is always proven (`FetchRobotUsecase`), and nothing of it is stored.
  /// A screen never calls it: `robot_bindings_architecture_test.dart` pins its one caller.
  Future<Result<Result<RobotPgpKey, CoordinatorFailure>, P2pFailure>>
  provenPairOf(NetworkRobot robot) async => switch (await _read(robot)) {
    Err(:final failure) => Err(failure),
    Ok(value: Err(:final failure)) => Ok(Err(failure)),
    Ok(value: Ok(value: CoordinatorRobot(pgpKeyProven: true, :final pgpKey))) =>
      Ok(Ok(pgpKey)),
    // A read back is always proven; a pair taken without a proof is never handed out.
    Ok(value: Ok()) => const Ok(Err(RobotPgpKeyNotProven())),
  };

  /// [robot] read back from the coordinator of its binding, as [execute] says.
  Future<Result<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>>
  _read(
    NetworkRobot robot, {
    RobotCallOwner? owner,
    bool seenClosed = true,
  }) async {
    // Opened before the binding is read, so that a release of the robot by [owner] during that read stops the request before it binds or leaves (security review of step 5); without an owner, as for a trade's keyring, no release stops it.
    final requests = _limiter.open(robot.identity.sessionKey, owner: owner);
    try {
      final RobotStanding standing;
      switch (await _bindings.standingOf(robot.slot)) {
        case Ok(:final value):
          standing = value;
        case Err(:final failure):
          return Err(failure);
      }
      final binding = standing.binding;
      if (binding == null) return const Err(RobotNotBoundFailure());
      if (standing.isBoundOnOtherNetwork) {
        return const Err(RobotBoundToAnotherCoordinatorFailure());
      }
      final coordinator = _federation.byAlias(binding.coordinator.alias);
      if (coordinator == null ||
          CoordinatorIdentity.of(coordinator, robot.network) == null) {
        return const Err(RobotCoordinatorChangedFailure());
      }
      // The links that name the robot (#81): a database that cannot be read sends nothing.
      RobotLinkBound? links;
      if (_notes case final notes?) {
        switch (await notes.linksNaming(robot.slot)) {
          case Ok(:final value):
            if (WordsNoteLinks.linksOf(
                  value,
                  bound: binding.coordinator,
                  network: robot.network,
                  federation: _federation,
                )
                case final RobotLinkBound bound) {
              links = bound;
            }
          case Err(:final failure):
            return Err(failure);
        }
      }
      // Bound again from a note and set aside by a `RobotUnknown` of its coordinator: never read again of the app's own accord, the answer recorded said again, nothing sent.
      if (links != null && links.setAside) return const Ok(Err(RobotUnknown()));
      final Result<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>
      read = switch (await requests.send(
        robot.network,
        coordinator,
        () => _fetch.execute(coordinator, RobotContact.readBack(robot)),
        isBusy: FetchRobotUsecase.answeredBusy,
      )) {
        Err(:final failure) || Ok(value: Err(:final failure)) => Err(failure),
        Ok(value: Ok(value: final answer)) => Ok(answer),
      };
      if ((_notes, links, read) case (
        final notes?,
        final links?,
        Ok(value: final answer),
      )) {
        await WordsNoteLinks.recordRead(
          notes,
          robot.slot,
          binding.coordinator,
          links,
          answer,
          at: _clock(),
          seenClosed: seenClosed,
        );
      }
      return read;
    } finally {
      requests.close();
    }
  }
}
