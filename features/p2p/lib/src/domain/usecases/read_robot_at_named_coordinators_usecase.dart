import 'dart:async';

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

/// What one coordinator the note of the words names for a robot in conflict answered to the read without a binding (#349), as [ReadRobotAtNamedCoordinatorsUsecase] gives it.
///
/// Only that use case and the lookup of a robot on every coordinator (`LookUpRobotUsecase`, #360) make one, through [classify]: what the Garage's panel keeps between « Retry » and hands back to it, and what the lookup keeps for the run, never a token, a key or a fingerprint.
final class RobotNamedAnswer {
  /// The alias of the coordinator, as the note's tag and the embedded list give it.
  final String alias;

  /// The coordinator as the embedded list gives it, with the very identity of the note's tag.
  final Coordinator coordinator;

  /// What the read gave: a refusal of the feature or a failure of the key work ([P2pFailure]), what the coordinator answered ([CoordinatorFailure]), or the robot it describes, shown.
  final Result<Result<RobotOnCoordinatorFace, CoordinatorFailure>, P2pFailure>
  shown;

  final _Reply _reply;

  const RobotNamedAnswer._(
    this.alias,
    this.coordinator,
    this.shown,
    this._reply,
  );

  /// What [read], a read of a robot at [coordinator] with the short header and without a binding, says, as this use case and the lookup of a robot on every coordinator (#360) take it alike: a refusal or a failure of the feature, the robot known only with a key pair its token proves ([RobotPgpKeyNotProven] otherwise, which never counts as knowing it), [RobotUnknown], another robot ([RobotMismatchFailure]), or any other failure of the coordinator; [inProgress] when the note says the robot's trade is in progress there.
  ///
  /// Its callers are those two use cases only, each with a read it made itself (`robot_bindings_architecture_test.dart`).
  static RobotNamedAnswer classify(
    String alias,
    Coordinator coordinator,
    Result<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure> read, {
    bool inProgress = false,
  }) => switch (read) {
    Err(:final failure) => RobotNamedAnswer._(
      alias,
      coordinator,
      Err(failure),
      _Reply.unsettled,
    ),
    // Known only with a pair its token proves: a read back always proves it, and a pair taken without a proof never counts.
    Ok(value: Ok(value: final robot)) when robot.pgpKeyProven =>
      RobotNamedAnswer._(
        alias,
        coordinator,
        Ok(Ok(RobotOnCoordinatorFace.of(robot, alreadyExisted: false))),
        _Reply.known,
      ),
    Ok(value: Ok()) => RobotNamedAnswer._(
      alias,
      coordinator,
      const Ok(Err(RobotPgpKeyNotProven())),
      _Reply.mismatch,
    ),
    Ok(value: Err(failure: final RobotUnknown failure)) => RobotNamedAnswer._(
      alias,
      coordinator,
      Ok(Err(failure)),
      inProgress ? _Reply.unknownInProgress : _Reply.unknown,
    ),
    Ok(value: Err(failure: final RobotMismatchFailure failure)) =>
      RobotNamedAnswer._(alias, coordinator, Ok(Err(failure)), _Reply.mismatch),
    Ok(value: Err(:final failure)) => RobotNamedAnswer._(
      alias,
      coordinator,
      Ok(Err(failure)),
      _Reply.unsettled,
    ),
  };

  /// The coordinator described the robot with the hash id and nickname its token gives and a key pair its token proves.
  bool get knows => _reply == _Reply.known;

  /// The coordinator answered that it does not know the robot ([RobotUnknown]).
  bool get doesNotKnow =>
      _reply == _Reply.unknown || _reply == _Reply.unknownInProgress;

  /// The coordinator answered that it does not know the robot while the note says the robot's trade is in progress there (a link of its tag `open`, the robot never seen without an active order on this device; security review of PR 353, C1): an answer that may pass, as for a binding the note restored (#345), so nothing is bound and « Retry » reads it again.
  bool get inProgressThere => _reply == _Reply.unknownInProgress;

  /// Whether another read would tell nothing more: the coordinator knows the robot, does not know it (but where the note says a trade is in progress), or answered with another robot or with keys the token does not prove ([RobotMismatchFailure]). « Retry » reads again only the coordinators whose answer is not settled; but for a robot the note places at several coordinators, several of which know it, it reads those again too (#383), as an order in progress is a fact that changes.
  bool get settled =>
      _reply != _Reply.unsettled && _reply != _Reply.unknownInProgress;

  @override
  String toString() => 'RobotNamedAnswer($alias, ${_reply.name})';
}

enum _Reply { known, unknown, unknownInProgress, mismatch, unsettled }

/// What the read of a robot at the coordinators the note names gave, for the Garage's panel.
sealed class RobotConflictRead {
  const RobotConflictRead();

  @override
  String toString() => '$runtimeType';
}

/// Nothing was sent: the database could not be read ([failure]), or the robot is no longer one the note places at several coordinators without a binding ([failure] `null`: bound meanwhile, or its links changed).
final class RobotConflictNotRead extends RobotConflictRead {
  final P2pFailure? failure;

  const RobotConflictNotRead(this.failure);
}

/// The robot is bound at [coordinator], as a binding written again from the note, in one transaction, [face] being what it said of it: it alone knew the robot and every other one the note names answered that it does not, their links set aside; or, since #378, several knew it and it alone announced an order in progress, the links of those that answered that they do not know it set aside, never the link of one that knows it.
final class RobotConflictBound extends RobotConflictRead {
  final Coordinator coordinator;
  final RobotOnCoordinatorFace face;

  const RobotConflictBound(this.coordinator, this.face);
}

/// The robot was to be bound at [coordinator] (as [RobotConflictBound] says: it alone knew the robot, or, since #378, it alone announced an order in progress among several that knew it), but the binding could not be written ([P2pStorageFailure]): nothing is bound, and the requests were sent; « Retry » then decides again from the answers kept, with no request, which binds again where one coordinator alone knew the robot, never where several did (those answers are no longer of that call, review of PR 382, R1).
final class RobotConflictUnrecorded extends RobotConflictRead {
  final Coordinator coordinator;

  const RobotConflictUnrecorded(this.coordinator);
}

/// Nothing is bound: what each coordinator read answered, in the order of the note's handles; [knownNowhere] when every coordinator the note names, each with an identity the embedded list gives, answered that it does not know the robot.
final class RobotConflictAnswered extends RobotConflictRead {
  final List<RobotNamedAnswer> answers;
  final bool knownNowhere;

  const RobotConflictAnswered(this.answers, {required this.knownNowhere});
}

/// Reads a robot of this device that the note of the words places at several coordinators while it has no binding, at each of them, as the Garage reads a robot at its one coordinator (#349, decided on 2026-12-02): the exception to « One robot, one coordinator » that the conflict of #345 needs, as narrow as it can be.
///
/// - **Which coordinators**: those the links' identity tags name, each only when the embedded federation list gives its alias, on the robot's network, the very identity of the tag, compared by its full SHA-256 (`RobotNamedIdentity.verified`); an alias the list no longer has, an identity changed or written wrong, gets no request. [FetchRobotUsecase.readWithoutBinding] checks it again, with the binding and the links read in one statement, before each request.
/// - **How**: one read each, with the short header (no key sent, nothing created, never a first contact), all at once, each through the places of its coordinator in [RobotRequestLimiter] (a busy answer sent again as for every robot read), so that a silent coordinator never holds the other back; each answer is handed to [execute]'s `onAnswer` as it comes.
/// - **What « knows » means**: the coordinator answered with the robot whose hash id and nickname its token gives, and with a key pair its token proves (the private key unlocks with the token, whose S2K is iterated and salted over the token itself): a coordinator that received only the token hash cannot make that pair. A pair not proven is a [RobotPgpKeyNotProven], an answer that never counts as knowing the robot.
/// - **What follows**: one coordinator knows it and every other one the links name, each verified, answered [RobotUnknown], none of them one where the note says the robot's trade is in progress: the robot is bound at the one that knows it, with the provenance `acknowledged`, by the writer of the bindings written again from the note (`WordsNoteRepository.restoreBinding`), the other links set aside, in one transaction ([RobotConflictBound]).
/// - **Since #378** (decided on 2026-12-08, as the official client takes up the active order of the coordinator that announces one): under the same conditions but for several coordinators that know the robot, the robot is bound at the one of them that alone announces an order in progress (its `active_order_id`, read in this very answer, whose key pair the token proves), by the same writer, once every coordinator the note names has answered, every answer read in that same call (an answer kept from an earlier call of the display never binds in that case: review of PR 382, R1; since #383, « Retry » reads again the coordinators that know the robot when that is all the choice lacks); only the links of those that answered [RobotUnknown] are set aside, never the link of a coordinator that knows the robot, which stays written and is never read again. Its order is then taken over from the Garage as for any bound robot (`RecoverTradeUsecase`).
/// - Anything else binds nothing ([RobotConflictAnswered]): two that know it with no order in progress, or with an order in progress at two of them or more, none that knows it, a coordinator that did not answer (a failure, a refusal, a pair not proven), a coordinator the note names that cannot be asked, or a handle without a valid tag.
/// - It writes nothing else, and reads no binding it would then use: a robot bound meanwhile is read at its own coordinator, as every binding.
///
/// Only the Garage's robot panel calls it, for the robot it shows, once per display and on « Retry »: `robot_bindings_architecture_test.dart` pins its one caller.
final class ReadRobotAtNamedCoordinatorsUsecase {
  final FetchRobotUsecase _fetch;
  final RobotBindingRepository _bindings;
  final WordsNoteRepository _notes;
  final RobotRequestLimiter _limiter;
  final Federation _federation;
  final DateTime Function() _clock;

  ReadRobotAtNamedCoordinatorsUsecase(
    this._fetch,
    this._bindings,
    this._notes,
    this._limiter,
    this._federation, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// [robot] read at each coordinator the note names for it, with the short header, as the type says; [kept] are the answers an earlier call gave in the same display of the panel, of which the settled ones are not read again (« Retry » reads only the others), but for an « unknown » of a coordinator where the note says, now, that the robot's trade is in progress: that one is read again; and, since #383, once the others are read, the coordinators that know the robot, when several do and their kept answers are all the choice of the coordinator with an order in progress lacks, each told to [onAskAgain] as its read starts (functional review of PR 384, C2).
  ///
  /// Where the robot stands is read first: a robot with a binding, or one its links no longer place at two coordinators or more, is read nowhere ([RobotConflictNotRead]).
  /// A release of the robot by [owner] drops the requests still waiting; one in flight runs to its end.
  Future<RobotConflictRead> execute(
    NetworkRobot robot, {
    RobotCallOwner? owner,
    Iterable<RobotNamedAnswer> kept = const [],
    void Function(RobotNamedAnswer answer)? onAnswer,
    void Function(String alias)? onAskAgain,
  }) async {
    final requests = _limiter.open(robot.identity.sessionKey, owner: owner);
    try {
      switch (await _bindings.standingOf(robot.slot)) {
        case Ok(value: RobotStanding(binding: null)):
          break;
        case Ok():
          return const RobotConflictNotRead(null);
        case Err(:final failure):
          return RobotConflictNotRead(failure);
      }
      final List<StoredWordsNoteLink> links;
      switch (await _notes.linksNaming(robot.slot)) {
        case Ok(:final value):
          links = value;
        case Err(:final failure):
          return RobotConflictNotRead(failure);
      }
      final named = switch (WordsNoteLinks.linksOf(
        links,
        bound: null,
        network: robot.network,
        federation: _federation,
      )) {
        RobotLinksInConflict(:final coordinators)
            when coordinators.length > 1 =>
          coordinators,
        _ => null,
      };
      if (named == null) return const RobotConflictNotRead(null);
      // The coordinators that may be asked: the identity the list gives the alias on the robot's network is the very identity of a tag.
      final asked = <String, (Coordinator, WordsNoteCoordinator)>{};
      for (final each in named) {
        final listed = each.verified;
        final identity = listed == null
            ? null
            : CoordinatorIdentity.of(listed, robot.network);
        final tag = identity == null ? null : WordsNoteLinks.tagOf(identity);
        if (listed != null && tag != null) asked[each.alias] = (listed, tag);
      }
      // The coordinators where the note says the robot's trade is in progress: a link of their tag `open`, and the robot never seen without an active order here (as `RobotLinkBound` reads it for a binding the note restored).
      final seenClosed = links.any((link) => link.seenClosed);
      final inProgressAt = {
        for (final MapEntry(key: alias, value: (_, tag)) in asked.entries)
          if (!seenClosed &&
              links.any(
                (link) => link.coordinator?.hash == tag.hash && link.link.open,
              ))
            alias,
      };
      // The settled answers kept are not read again, but for a coordinator's « unknown » where the note now says the robot's trade is in progress: kept from a read made before a pass of the note marked its link `open`, it is read again, under the rule (security review of PR 353, R7).
      final answers = <String, RobotNamedAnswer>{
        for (final answer in kept)
          if (answer.settled &&
              !(answer.doesNotKnow && inProgressAt.contains(answer.alias)) &&
              asked[answer.alias]?.$1.shortAlias ==
                  answer.coordinator.shortAlias)
            answer.alias: answer,
      };
      // The coordinators read in this very call: kept answers are not among them.
      final fresh = <String>{};
      Future<void> readAt(Iterable<String> aliases) => Future.wait([
        for (final alias in aliases)
          if (asked[alias] case (final coordinator, _)?)
            _read(
              requests,
              robot,
              alias,
              coordinator,
              inProgress: inProgressAt.contains(alias),
            ).then((answer) {
              answers[alias] = answer;
              fresh.add(alias);
              onAnswer?.call(answer);
            }),
      ]);
      await readAt([
        for (final alias in asked.keys)
          if (!answers.containsKey(alias)) alias,
      ]);
      // Bound only when every handle names an identity that was asked, every one of them answered, and one alone knows the robot.
      final askedHashes = {for (final (_, tag) in asked.values) tag.hash};
      final whole =
          asked.length == named.length &&
          links.every((link) => askedHashes.contains(link.coordinator?.hash));
      // « Retry » (#383, decided on 2026-12-08): when it read a coordinator and several now know the robot, the coordinators that know it whose answer was kept from an earlier call are read again, once, after the others, so that the choice below can be made on answers of this very call; only when that is all it lacks (every handle asked, every coordinator answered that it knows the robot or that it does not, none « unknown » where the note says a trade is in progress, and every answer of a coordinator that does not know it of this call), so that no request leaves that could not bind; never one to a coordinator that does not know the robot.
      final before = [for (final each in named) ?answers[each.alias]];
      final stale = [
        for (final answer in before)
          if (answer.knows && !fresh.contains(answer.alias)) answer.alias,
      ];
      if (fresh.isNotEmpty &&
          stale.isNotEmpty &&
          before.where((answer) => answer.knows).length > 1 &&
          whole &&
          before.length == asked.length &&
          before.every(
            (answer) =>
                (answer.knows || answer.doesNotKnow) &&
                !answer.inProgressThere &&
                (answer.knows || fresh.contains(answer.alias)),
          )) {
        for (final alias in stale) {
          onAskAgain?.call(alias);
        }
        await readAt(stale);
      }
      final ordered = [for (final each in named) ?answers[each.alias]];
      // Each coordinator that knows the robot, with its identity on the robot's network, its tag and what it said.
      final knowing = [
        for (final answer in ordered)
          if ((answer.knows, asked[answer.alias], answer.shown) case (
            true,
            (final coordinator, final tag)?,
            Ok(value: Ok(value: final face)),
          ))
            if (CoordinatorIdentity.of(coordinator, robot.network)
                case final identity?)
              (coordinator, identity, tag, face),
      ];
      final allAnswered =
          ordered.length == asked.length &&
          ordered.every((answer) => answer.knows || answer.doesNotKnow);
      // The coordinator to bind the robot at: the one that alone knows it; or, since #378, among several that know it, the one that alone announces an order in progress (two or more announcing one, or none, bind nothing: a binding is for good, and the official client's race is not copied), and only from answers of this very call (review of PR 382, R1: an order in progress is a fact that changes, and an answer kept from an earlier call of the same display, never read again, may say an order that has ended since; the next display reads every coordinator again).
      final inProgress = [
        for (final each in knowing)
          if (each.$4.activeOrderId != null) each,
      ];
      final chosen =
          knowing.length != ordered.where((answer) => answer.knows).length
          ? null
          : knowing.length == 1
          ? knowing.single
          : inProgress.length == 1 &&
                ordered.every((answer) => fresh.contains(answer.alias))
          ? inProgress.single
          : null;
      // Bound only when no coordinator that does not know the robot is one where the note says its trade is in progress (security review of PR 353, C1): such a link is never set aside by one answer.
      if (whole &&
          allAnswered &&
          !ordered.any((answer) => answer.inProgressThere) &&
          chosen != null) {
        final (coordinator, identity, tag, face) = chosen;
        switch (await _notes.restoreBinding(
          robot.slot,
          identity,
          tag,
          at: _clock(),
          setAside: [
            for (final answer in ordered)
              if (answer.doesNotKnow)
                if (asked[answer.alias] case (_, final other)?) other,
          ],
        )) {
          case Ok(value: true):
            return RobotConflictBound(coordinator, face);
          case Ok(value: false):
            // Bound meanwhile, by whatever writer: the binding that won stays, read at its own coordinator.
            return const RobotConflictNotRead(null);
          case Err():
            return RobotConflictUnrecorded(coordinator);
        }
      }
      return RobotConflictAnswered(
        ordered,
        knownNowhere:
            whole &&
            allAnswered &&
            ordered.every(
              (answer) => answer.doesNotKnow && !answer.inProgressThere,
            ),
      );
    } finally {
      requests.close();
    }
  }

  /// [robot] read at [coordinator] without a binding, through its places, as [RobotNamedAnswer] keeps it; [inProgress] when the note says the robot's trade is in progress there.
  Future<RobotNamedAnswer> _read(
    RobotRequests requests,
    NetworkRobot robot,
    String alias,
    Coordinator coordinator, {
    required bool inProgress,
  }) async {
    final sent = await requests.send(
      robot.network,
      coordinator,
      () => _fetch.readWithoutBinding(coordinator, robot),
      isBusy: FetchRobotUsecase.answeredBusy,
    );
    return RobotNamedAnswer.classify(alias, coordinator, switch (sent) {
      Err(:final failure) || Ok(value: Err(:final failure)) =>
        Err<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>(failure),
      Ok(value: Ok(value: final answer)) =>
        Ok<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>(answer),
    }, inProgress: inProgress);
  }
}
