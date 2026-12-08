import 'dart:async';

import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../garage_key_fingerprint.dart';
import '../network_garage_key.dart';
import '../next_trade_robot.dart';
import '../p2p_failure.dart';
import '../repositories/robot_binding_repository.dart';
import '../robot_binding.dart';
import '../robot_lookup_memory.dart';
import '../robot_on_coordinator_face.dart';
import '../robot_request_limiter.dart';
import '../trade_record.dart';
import 'fetch_robot_usecase.dart';
import 'read_robot_at_named_coordinators_usecase.dart';

/// The robot a lookup would ask every coordinator of its network about, and what this run already holds of their answers ([LookUpRobotUsecase.plan]).
final class RobotLookupPlan {
  /// Every coordinator of the robot's network in the embedded federation list, in its order.
  final List<Coordinator> coordinators;

  /// The settled answers this run already holds for the robot ([RobotLookupMemory]), by the coordinator's short alias: those coordinators are not asked again.
  final Map<String, RobotNamedAnswer> kept;

  /// The short aliases of the coordinators a request of another lookup of the robot is in flight to: a lookup waits for them, sending nothing of its own (#360, its second pull request: the robot the tab looked up, shown in the Garage meanwhile).
  final Set<String> asking;

  RobotLookupPlan(
    Iterable<Coordinator> coordinators,
    this.kept, {
    Set<String> asking = const {},
  }) : coordinators = List.unmodifiable(coordinators),
       asking = Set.unmodifiable(asking);

  @override
  String toString() =>
      'RobotLookupPlan(${coordinators.length} coordinators, ${kept.length} kept, ${asking.length} in flight)';
}

/// « Retry » of the lines of a lookup that is still running (functional review of PR 362, C3): the Garage's panel holds one for each run of [LookUpRobotUsecase.execute], which answers it while it runs.
final class RobotLookupRetries {
  bool Function(String alias)? _handler;

  /// Asks again, at once, the coordinator of short alias [alias] of the running lookup, when its request failed and none of its own is in flight; whether it did (`false` once the lookup ended, or for any other line).
  bool ask(String alias) => _handler?.call(alias) ?? false;
}

/// What a lookup of a robot on every coordinator gave, for the Garage's panel.
sealed class RobotLookupRead {
  const RobotLookupRead();

  @override
  String toString() => '$runtimeType';
}

/// Nothing more is looked up: the database could not be read ([failure]), or the robot is no longer one to look up ([failure] `null`: bound, reserved or named meanwhile, the robot the next trade of a key the device knows would take, or its calls released while requests were still to leave), so nothing is bound.
final class RobotLookupNotRead extends RobotLookupRead {
  final P2pFailure? failure;

  const RobotLookupNotRead(this.failure);
}

/// One coordinator alone knows the robot, every request of the lookup settled; or, since #383, several know it and [coordinator] alone announces an order in progress, every coordinator having answered in this run of the lookup (or, on the panel's « Retry » once the lookup ended, for an « unknown » only, kept from an earlier lookup of the app's run): the robot is bound there (`RobotBindingRepository.bindFound`, provenance `acknowledged`); [face] is what [coordinator] said of it.
final class RobotLookupBound extends RobotLookupRead {
  final Coordinator coordinator;
  final RobotOnCoordinatorFace face;

  const RobotLookupBound(this.coordinator, this.face);
}

/// The robot was to be bound at [coordinator] (as [RobotLookupBound] says), but its binding could not be written ([P2pStorageFailure]): nothing is bound, and the requests were sent; a later call decides again from the answers kept, with no request (which binds again where one coordinator alone knew the robot, never where several did: those answers are no longer of that call, #383).
final class RobotLookupUnrecorded extends RobotLookupRead {
  final Coordinator coordinator;

  const RobotLookupUnrecorded(this.coordinator);
}

/// Nothing is bound: what each coordinator answered, in the order of the federation list, and how many of them know the robot ([knowing]: none, or several, none of them alone with an order in progress or not every answer settled in this run of the lookup; one only when another line failed before its request could leave, a database that could not be read).
final class RobotLookupAnswered extends RobotLookupRead {
  final List<RobotNamedAnswer> answers;
  final int knowing;

  RobotLookupAnswered(
    Iterable<RobotNamedAnswer> answers, {
    required this.knowing,
  }) : answers = List.unmodifiable(answers);
}

/// Looks up on every coordinator of its network a robot of this device that nothing on the device places (#360, step 8 of the design note, decided on 2026-12-01 with no button; « as the reference client does, without the guards it does not have », decided on 2026-12-03).
///
/// - **Which robot**: the one the Garage's panel shows, when it has no binding, on either network, and no link of the note of the words names it (`RobotBindingRepository.unboundAndUnnamed`), and is not the robot the next trade of its key would take while the device knows something of that key (a robot bound, recorded or named by a link, or the floor of the key's recovery note): that robot is never shown to every coordinator, as this app shows a fresh robot only to the coordinator of its trade (decided on 2026-12-03). Any key, the external one included.
/// - **How**: one read each, at every coordinator of the robot's network in the embedded list, all at once, each through the places of its coordinator in [RobotRequestLimiter], with the short header (`FetchRobotUsecase.lookUp`: no key sent, nothing created, never a first contact), whose guard reads the binding and the links again, in one statement, before each request; each answer is handed to `onAnswer` as it comes, and kept for the run ([RobotLookupMemory]) when it is settled, so that a coordinator that answered is not asked again in this run.
/// - **What « knows » means**: as for the read of a robot in conflict, the robot whose hash id and nickname its token gives, with a key pair its token proves ([RobotNamedAnswer.classify]).
/// - **« Retry » once it ended** (#383, functional review of PR 384, C1, decided on 2026-12-08): when the call asked a coordinator and several then know the robot, the coordinators that know it whose answer was kept are asked again, once, after the others, so that the choice can be made on answers of this very call; only when that is all it lacks (every coordinator answered that it knows the robot or that it does not); never a request to a coordinator that does not know the robot, whose kept « unknown » counts then as an answer of this call (the answer that changes least: a coordinator learns a robot only when the robot is created there, which this device never does for a robot nothing places; another device holding the same key could, and the robot is then bound at the other coordinator that announces an order, a known limit). Without « Retry » too (the robot shown again), the same read again leaves when every « unknown » is of this very call, a kept one never counting then (security review of PR 384, re-verification, R2).
/// - **What follows**, once every request of the lookup has settled (an answer, or a failure of the coordinator or of its transport, its timeout included; never before, so that two coordinators that know the robot never give a binding to the first that answers; a silent coordinator never waited for beyond its timeout): exactly one coordinator knows the robot and every other one was asked: the robot is bound there, provenance `acknowledged`, by `RobotBindingRepository.bindFound` in one statement that refuses a robot bound or named meanwhile ([RobotLookupBound]); since #383 (decided on 2026-12-08), several know it, every coordinator answered that it knows the robot or that it does not, each answer settled in this very run of the lookup (never one kept from an earlier lookup of the app's run, but a kept « unknown » on « Retry »), and one of them alone announces an order in progress: bound there, by the same statement; anything else binds nothing ([RobotLookupAnswered]): several know it with an order in progress at none or at two or more, or with a coordinator silent, failing or answering with another robot, or with an answer kept from an earlier lookup; none knows it.
/// - It writes nothing else: nothing is recorded of a robot no coordinator knows, nor of one several know that it does not bind.
///
/// Only the Garage's robot panel calls it, for the robot it shows, two seconds after it showed it, and on « Retry »: `robot_bindings_architecture_test.dart` pins its one caller.
final class LookUpRobotUsecase {
  final FetchRobotUsecase _fetch;
  final RobotBindingRepository _bindings;
  final RobotRequestLimiter _limiter;
  final Federation _federation;
  final RobotLookupMemory _memory;

  /// `TradeRecordRepository.newTradeStandingOf`: what a new trade may use of a key, which says the robot its next trade would take and whether the device knows anything of that key.
  final Future<Result<NewTradeStanding, P2pFailure>> Function(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  )
  _standing;
  final DateTime Function() _clock;

  LookUpRobotUsecase(
    this._fetch,
    this._bindings,
    this._limiter,
    this._federation,
    this._memory, {
    required this._standing,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Whether [robot], of [key], is to be looked up now, read on the device only, nothing sent: `null` when it is not (bound, named by a link, the robot the next trade of a key the device knows would take, or no coordinator on its network); otherwise the coordinators to ask and the answers this run already holds.
  ///
  /// A database that cannot be read is a [P2pStorageFailure].
  Future<Result<RobotLookupPlan?, P2pFailure>> plan(
    NetworkGarageKey key,
    NetworkRobot robot,
  ) async {
    final GarageKeyFingerprint fingerprint;
    switch (key.fingerprint) {
      case Ok(:final value):
        fingerprint = value;
      case Err(:final failure):
        return Err(failure);
    }
    if (robot.network != key.network || robot.keyFingerprint != fingerprint) {
      return const Ok(null);
    }
    switch (await _bindings.unboundAndUnnamed(robot.slot)) {
      case Err(:final failure):
        return Err(failure);
      case Ok(value: false):
        return const Ok(null);
      case Ok(value: true):
        break;
    }
    switch (await _standing(robot.network, fingerprint)) {
      case Err(:final failure):
        return Err(failure);
      case Ok(value: final standing):
        // The device knows something of the key: its fresh robot is shown to no coordinator but the one of its trade.
        final knowsKey =
            standing.indexesInUse.isNotEmpty || standing.noteFloor != null;
        if (knowsKey) {
          if (NextTradeRobot.of(key, standing) case Ok(
            value: final fresh,
          ) when fresh.accountIndex == robot.accountIndex) {
            return const Ok(null);
          }
        }
    }
    final coordinators = [
      for (final coordinator in _federation.on(robot.network))
        if (CoordinatorIdentity.of(coordinator, robot.network) != null)
          coordinator,
    ];
    if (coordinators.isEmpty) return const Ok(null);
    final aliases = {for (final each in coordinators) each.shortAlias};
    final kept = {
      for (final MapEntry(key: alias, value: answer)
          in _memory.answersOf(robot.slot).entries)
        if (aliases.contains(alias)) alias: answer,
    };
    return Ok(
      RobotLookupPlan(
        coordinators,
        kept,
        asking: {
          for (final alias in aliases)
            if (!kept.containsKey(alias) &&
                _memory.askingOf(robot.slot, alias) != null)
              alias,
        },
      ),
    );
  }

  /// [robot], of [key], looked up at every coordinator of its network that this run holds no settled answer of, as the type says; where it stands is read first ([plan]), and nothing is sent when it is not to be looked up ([RobotLookupNotRead]).
  ///
  /// A release of the robot by [owner] drops the requests still waiting for a place, and nothing is bound then; requests already in flight run to their end and their answers are kept for the run, so that when every request had left, the robot one coordinator alone knows is bound once they settled, the panel closed or not (security review of PR 362, R2).
  /// A request of another lookup of the same robot still in flight is waited for rather than sent again.
  /// While it runs, [retries] may ask again a coordinator whose request failed (« Retry » of its line), at once; the outcome is decided once that request settled too.
  /// [retry] when the call is the panel's « Retry » of a lookup that ended (#383, functional review of PR 384, C1); [onAskAgain] is told of each coordinator that knows the robot asked again after the others, as its request leaves.
  Future<RobotLookupRead> execute(
    NetworkGarageKey key,
    NetworkRobot robot, {
    RobotCallOwner? owner,
    void Function(RobotNamedAnswer answer)? onAnswer,
    RobotLookupRetries? retries,
    bool retry = false,
    void Function(String alias)? onAskAgain,
  }) async {
    final RobotLookupPlan plan;
    switch (await this.plan(key, robot)) {
      case Err(:final failure):
        return RobotLookupNotRead(failure);
      case Ok(value: null):
        return const RobotLookupNotRead(null);
      case Ok(value: final found?):
        plan = found;
    }
    final requests = _limiter.open(robot.identity.sessionKey, owner: owner);
    try {
      final answers = <String, RobotNamedAnswer>{...plan.kept};
      // The coordinators whose answer settled during this run of the lookup (a request of its own, asked again on « Retry » while it runs, or one of another lookup of the robot still in flight when it started): the answers kept from an earlier lookup of the run are not among them (#383).
      final fresh = <String>{};
      // On « Retry » once the lookup ended, the coordinators whose answer this call starts from: an « unknown » among them counts as one of this run (#383, functional review of PR 384, C1).
      final shownBefore = retry ? plan.kept.keys.toSet() : const <String>{};
      final inFlight = <String>{};
      final pending = <Future<void>>{};
      void ask(Coordinator coordinator) {
        final alias = coordinator.shortAlias;
        inFlight.add(alias);
        // A request of another lookup of this robot still in flight is waited for, never sent twice (reviews of PR 362, R1).
        final awaited = _memory.askingOf(robot.slot, alias);
        final answering = awaited ?? _read(requests, robot, coordinator);
        if (awaited == null) _memory.asking(robot.slot, alias, answering);
        late final Future<void> read;
        read = answering
            .then((answer) {
              _memory.keep(robot.slot, answer);
              answers[alias] = answer;
              fresh.add(alias);
              onAnswer?.call(answer);
            })
            .whenComplete(() {
              inFlight.remove(alias);
              pending.remove(read);
            });
        pending.add(read);
      }

      for (final coordinator in plan.coordinators) {
        if (!answers.containsKey(coordinator.shortAlias)) ask(coordinator);
      }
      // « Retry » while the lookup runs (functional review of PR 362, C3): a coordinator whose request failed, none of its own in flight, is asked again at once; the outcome waits for that request too.
      retries?._handler = (alias) {
        if (inFlight.contains(alias)) return false;
        final answer = answers[alias];
        if (answer == null || answer.settled || _interrupted(answer)) {
          return false;
        }
        for (final coordinator in plan.coordinators) {
          if (coordinator.shortAlias == alias) {
            ask(coordinator);
            return true;
          }
        }
        return false;
      };
      Future<void> settle() async {
        while (pending.isNotEmpty) {
          await Future.wait([...pending]);
        }
      }

      try {
        await settle();
        // « Retry » once the lookup ended (#383, functional review of PR 384, C1), or the robot shown again with every « unknown » of this call: the coordinators that know the robot, their answers kept, asked again once, when that is all the choice below lacks.
        final again = _staleKnowers(plan, answers, fresh, shownBefore);
        for (final coordinator in again) {
          onAskAgain?.call(coordinator.shortAlias);
          ask(coordinator);
        }
        await settle();
      } finally {
        retries?._handler = null;
      }
      final ordered = [
        for (final coordinator in plan.coordinators)
          ?answers[coordinator.shortAlias],
      ];
      // A request refused by its guard (bound or named meanwhile) or dropped by a release: nothing is decided.
      if (ordered.length != plan.coordinators.length ||
          ordered.any(_interrupted)) {
        return const RobotLookupNotRead(null);
      }
      final knowing = [
        for (final answer in ordered)
          if ((answer.knows, answer.shown) case (
            true,
            Ok(value: Ok(value: final face)),
          ))
            if (CoordinatorIdentity.of(answer.coordinator, robot.network)
                case final identity?)
              (answer.coordinator, identity, face),
      ];
      final knows = ordered.where((answer) => answer.knows).length;
      // The coordinator that alone announces an order in progress, among several that know the robot (#383).
      final inProgress = [
        for (final each in knowing)
          if (each.$3.activeOrderId != null) each,
      ];
      // Bound when one coordinator alone knows the robot and every other one was asked: an answer, or a failure of the coordinator or of its transport, its timeout included (#360).
      // Since #383 (decided on 2026-12-08, as #378 for the note's conflict, as the official client takes up the active order of the coordinator that announces one): when several know it, at the one of them that alone announces an order in progress (its `active_order_id`, in that very answer, whose key pair the token proves), only once every coordinator answered that it knows the robot or that it does not (a silent one, a failure, another robot or a pair not proven bind nothing), and only on answers of this run of the lookup: an order in progress is a fact that changes, and this run's memory keeps answers for hours; on « Retry » once the lookup ended, a kept « unknown » counts too (functional review of PR 384, C1: that « Retry » asks again the coordinators that know the robot, never those that do not); two announcing one, or none, bind nothing.
      final chosen = knowing.length != knows
          ? null
          : knowing.length == 1
          ? (ordered.every(_asked) ? knowing.single : null)
          : inProgress.length == 1 &&
                ordered.every((answer) => answer.knows || answer.doesNotKnow) &&
                ordered.every(
                  (answer) => _ofThisRun(answer, fresh, shownBefore),
                )
          ? inProgress.single
          : null;
      if (chosen != null) {
        final (coordinator, identity, face) = chosen;
        switch (await _bindings.bindFound(robot.slot, identity, at: _clock())) {
          case Ok(value: true):
            return RobotLookupBound(coordinator, face);
          case Ok(value: false):
            // Bound or named meanwhile, by whatever writer: that one stays.
            return const RobotLookupNotRead(null);
          case Err():
            return RobotLookupUnrecorded(coordinator);
        }
      }
      return RobotLookupAnswered(ordered, knowing: knows);
    } finally {
      requests.close();
    }
  }

  /// Whether [answer] is one of this run of the lookup, for the choice among several coordinators that know the robot (#383): settled in this call ([fresh]), or, for an « unknown », kept when this call is a « Retry » ([shownBefore]).
  static bool _ofThisRun(
    RobotNamedAnswer answer,
    Set<String> fresh,
    Set<String> shownBefore,
  ) =>
      fresh.contains(answer.alias) ||
      (answer.doesNotKnow && shownBefore.contains(answer.alias));

  /// The coordinators of [plan] that know the robot and whose answer was kept, to ask again once the others settled (#383, functional review of PR 384, C1): only when this call asked a coordinator ([fresh]), several know the robot, every coordinator answered that it knows the robot or that it does not, and each « unknown » is of this run ([_ofThisRun]: of this call, or kept on « Retry »; so the read again leaves without « Retry » too, when every « unknown » is of this call): so that no request leaves that could not bind, and none to a coordinator that does not know the robot. Otherwise none.
  static List<Coordinator> _staleKnowers(
    RobotLookupPlan plan,
    Map<String, RobotNamedAnswer> answers,
    Set<String> fresh,
    Set<String> shownBefore,
  ) {
    final ordered = [
      for (final coordinator in plan.coordinators)
        ?answers[coordinator.shortAlias],
    ];
    if (fresh.isEmpty ||
        ordered.length != plan.coordinators.length ||
        ordered.where((answer) => answer.knows).length < 2 ||
        !ordered.every(
          (answer) =>
              answer.knows ||
              (answer.doesNotKnow && _ofThisRun(answer, fresh, shownBefore)),
        )) {
      return const [];
    }
    return [
      for (final coordinator in plan.coordinators)
        if (answers[coordinator.shortAlias] case final answer?
            when answer.knows && !fresh.contains(answer.alias))
          coordinator,
    ];
  }

  /// Whether [answer] tells that the coordinator was asked: it answered, or the request failed at the coordinator or on the way (busy at every attempt, or an answer whose pair could not be checked); never a refusal before the request left.
  static bool _asked(RobotNamedAnswer answer) => switch (answer.shown) {
    Ok() => true,
    Err(failure: RobotCoordinatorBusyFailure() || RobotKeyComputeFailure()) =>
      true,
    Err() => false,
  };

  /// Whether [answer] is a request its guard refused, the robot bound, reserved or named meanwhile, or one a release dropped.
  static bool _interrupted(RobotNamedAnswer answer) => switch (answer.shown) {
    Err(
      failure: RobotBoundToAnotherCoordinatorFailure() ||
          RobotCoordinatorChangedFailure() ||
          RobotReleasedFailure(),
    ) =>
      true,
    _ => false,
  };

  /// [robot] read at [coordinator] without a binding, through its places, as [RobotNamedAnswer] keeps it.
  Future<RobotNamedAnswer> _read(
    RobotRequests requests,
    NetworkRobot robot,
    Coordinator coordinator,
  ) async {
    final sent = await requests.send(
      robot.network,
      coordinator,
      () => _fetch.lookUp(coordinator, robot),
      isBusy: FetchRobotUsecase.answeredBusy,
    );
    return RobotNamedAnswer.classify(
      coordinator.shortAlias,
      coordinator,
      switch (sent) {
        Err(:final failure) || Ok(value: Err(:final failure)) =>
          Err<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>(
            failure,
          ),
        Ok(value: Ok(value: final answer)) =>
          Ok<Result<CoordinatorRobot, CoordinatorFailure>, P2pFailure>(answer),
      },
    );
  }
}
