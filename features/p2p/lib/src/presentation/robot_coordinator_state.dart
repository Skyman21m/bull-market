import 'package:robosats/robosats.dart'
    show
        Coordinator,
        CoordinatorFailure,
        CoordinatorNotJson,
        CoordinatorNotOnNetwork,
        CoordinatorResponseMalformed,
        CoordinatorOrderFailure,
        CoordinatorUnexpectedStatus,
        CoordinatorIdentityFailure,
        CoordinatorTransportFailure,
        RobosatsNetwork,
        RobotCredentialsRejected,
        RobotKeysRefusal,
        RobotKeysRefused,
        RobotMismatchFailure,
        RobotNicknameTaken,
        RobotUnknown;

import '../domain/p2p_failure.dart';
import '../domain/robot_on_coordinator_face.dart';
import '../domain/tor_wait.dart';

/// Where the robot shown in the Garage stands with a coordinator, for its panel under the robot navigator.
///
/// No state holds a token, a key, a fingerprint or a robot: the coordinator as the federation list of the app gives it, public data only, and the faces the robot use cases return.
/// The states are compared by identity and print their type only.
sealed class RobotCoordinatorState {
  const RobotCoordinatorState();

  @override
  String toString() => '$runtimeType';
}

/// The feature's database is being read for where the robot stands.
final class RobotStandingReading extends RobotCoordinatorState {
  const RobotStandingReading();
}

/// The feature's database could not be read, so nothing is known of the robot's coordinator, and nothing is sent: « Retry » reads it again.
final class RobotStandingUnreadable extends RobotCoordinatorState {
  final P2pFailure failure;

  /// The first contact that failed just before this read, when one did: its request may have left, so the panel says what it got and does not say that nothing was sent (security review of step 5).
  final RobotAttempt? lastAttempt;

  const RobotStandingUnreadable(this.failure, {this.lastAttempt});
}

/// The note of the words of the robot's network is being read, and nothing on the device places the robot yet (#345, decided on 2026-12-02): « Reading your robots' backup… », a bar, and no « Select Host », until the reading reached a majority or ended, or 40 s passed (`newTradeNoteWait`), after which the panel shows where the robot stands.
final class RobotReadingNote extends RobotCoordinatorState {
  const RobotReadingNote();
}

/// A coordinator the note of the words names for a robot in conflict (#345): its alias as the note's tag gives it, and the coordinator of that alias as the federation list of the app gives it, only when the list gives it the very identity of the tag (security review of PR 350, R2): otherwise the alias alone, without an image.
///
/// [activity] is what the panel does with that coordinator (#349): `null` for one the list does not give that very identity, which is never asked; otherwise the read of the robot there, without a binding, and what it answered, as for the coordinator of a binding.
///
/// The lines of a lookup of the robot at every coordinator (#360, [RobotLookingUp]) are made of it too: each coordinator of the list, [activity] `null` before it is asked.
final class RobotNamedCoordinator {
  final String alias;
  final Coordinator? listed;
  final RobotActivity? activity;

  const RobotNamedCoordinator(this.alias, this.listed, {this.activity});

  @override
  String toString() => 'RobotNamedCoordinator($alias, $activity)';
}

/// The links of the note of the words name the robot, which has no binding, at several coordinators (#345, decided on 2026-12-02): the panel lists them under « Coordinators that know your robot: », and under each one the list gives with the very identity of the note, what it says of the robot, read there without a binding (#349): « Looking for orders! », its active or last order, that it does not know the robot, or its failure with « Retry ». No alert, no other button.
final class RobotNamedAtSeveral extends RobotCoordinatorState {
  final List<RobotNamedCoordinator> coordinators;

  /// Whether a « Retry » pressed while a coordinator was still being read waits for that read to end (#352, second functional look at PR 353): the panel's existing bar under the title, until the coordinators it reads again are asked and say « Looking for orders! »; no text. A choice of this app, brought close to the reference, which shows a bar under its robot selector, above « Coordinators that know your robot: », while it loads the robot at every coordinator (`components/Dialogs/Profile.tsx`), and has no « Retry ».
  final bool retryKept;

  const RobotNamedAtSeveral(this.coordinators, {this.retryKept = false});
}

/// Every coordinator the note of the words names for the robot, which has no binding, was read and answered that it does not know it (#349): the panel of a robot no coordinator knows, without « Select Host », since a link places the robot and no first contact is ever made for it; the robot stays out of new trades. Said without the « yet » of a robot never sent (#352): this one will not serve again.
final class RobotKnownNowhere extends RobotCoordinatorState {
  const RobotKnownNowhere();
}

/// The robot, which nothing on the device places, looked up at every coordinator of its network (#360, step 8 of the design note, decided on 2026-12-01 with no button): the panel lists them under « Coordinators that know your robot: », the reference's title, in the compact form of the mock-ups decided on 2026-12-03 (one line per coordinator, its image and its name, what it says under the name; one bar under the title while requests run or are about to).
///
/// Before the lookup starts (the robot shown for less than two seconds, or Tor not ready yet) the lines say nothing; then « Looking for orders! » under each coordinator asked, and its answer as it comes: its active or last order, that it does not know the robot, or its failure with « Retry ». Several coordinators that know the robot keep this state once every request settled, [running] false: nothing is bound. No alert, no other button.
final class RobotLookingUp extends RobotCoordinatorState {
  final List<RobotNamedCoordinator> coordinators;

  /// Whether the lookup runs or is about to: the bar under the title.
  final bool running;

  /// Where Tor stands: a lookup waits for it to be ready, and says so.
  final TorWait tor;

  RobotLookingUp(
    Iterable<RobotNamedCoordinator> coordinators, {
    required this.running,
    required this.tor,
  }) : coordinators = List.unmodifiable(coordinators);
}

/// No coordinator received the robot from this device: « Select Host » may put it on one, on the user's request.
final class RobotWithoutCoordinator extends RobotCoordinatorState {
  /// Whether the history of the robot's key must be acknowledged before the robot can go anywhere: « Select Host » asks it first, « Robots from elsewhere », once per key and network.
  final bool needsAcknowledgement;

  /// Where Tor stands: « Select Host » waits for it to be ready.
  final TorWait tor;

  /// The coordinator a first contact that failed before binding the robot was for, and why it failed, when one did.
  final RobotAttempt? lastAttempt;

  /// Why the acknowledgement the user just gave could not be recorded, when it could not: nothing was recorded or sent, and « Select Host » asks it again.
  final P2pFailure? acknowledgementFailure;

  /// Whether a link of the note of the words read names the robot without binding it (#81, design note § 4: a handle without a valid identity, or a binding still to be written; a conflict is [RobotNamedAtSeveral]): the robot lives on a coordinator already, so the panel says so with the text of a robot bound elsewhere, offers no « Select Host », and it is sent nowhere from here.
  final bool namedByNote;

  /// The coordinators of a lookup that found the robot nowhere while one of them did not answer (#360): their lines, the one that failed with « Retry », above the text of a robot no coordinator knows and « Select Host », since a silent coordinator counts as one that does not know the robot, as for the official client; empty when every coordinator answered that it does not know the robot, or when no lookup ran, and the panel is the one of today.
  final List<RobotNamedCoordinator> lookedUp;

  const RobotWithoutCoordinator({
    required this.needsAcknowledgement,
    required this.tor,
    this.lastAttempt,
    this.acknowledgementFailure,
    this.namedByNote = false,
    this.lookedUp = const [],
  });

  /// Whether « Select Host » may be pressed now: Tor is ready, and no link of the note of the words names the robot; for a key whose history needs the acknowledgement, it asks that first.
  bool get maySelectHost => tor == TorWait.ready && !namedByNote;

  /// Whether the robot may be given a coordinator now, from the sheet of « Select Host »: Tor is ready, and the key's history needs no acknowledgement.
  bool get mayChooseHost => maySelectHost && !needsAcknowledgement;

  /// This state with Tor at [tor].
  RobotWithoutCoordinator withTor(TorWait tor) => RobotWithoutCoordinator(
    needsAcknowledgement: needsAcknowledgement,
    tor: tor,
    lastAttempt: lastAttempt,
    acknowledgementFailure: acknowledgementFailure,
    namedByNote: namedByNote,
    lookedUp: lookedUp,
  );

  /// This state with the acknowledgement refused by [failure]: still needed, nothing recorded.
  RobotWithoutCoordinator withAcknowledgementFailure(P2pFailure failure) =>
      RobotWithoutCoordinator(
        needsAcknowledgement: needsAcknowledgement,
        tor: tor,
        lastAttempt: lastAttempt,
        acknowledgementFailure: failure,
        namedByNote: namedByNote,
        lookedUp: lookedUp,
      );
}

/// The robot is bound to [coordinator], on the robot's network, as the binding recorded it: the coordinator a screen never chooses again.
final class RobotOnCoordinator extends RobotCoordinatorState {
  /// The coordinator of the binding, as the federation list of the app gives it: the one this robot's requests go to.
  final Coordinator coordinator;

  /// What the panel is doing with it.
  final RobotActivity activity;

  const RobotOnCoordinator(this.coordinator, this.activity);
}

/// The robot is bound to a coordinator of the other network: no coordinator of this network may receive it, and nothing is sent.
///
/// It happens only when the same Garage Key is in both slots, since a robot's token does not depend on the network.
final class RobotOnOtherNetwork extends RobotCoordinatorState {
  /// The network of the coordinator the robot is bound to.
  final RobosatsNetwork network;

  const RobotOnOtherNetwork(this.network);
}

/// The coordinator the robot is bound to changed its address or keys in the federation list of the app since the robot was sent to it, or left the list: nothing is sent, and the robot is not to be used until a reviewed update of the app.
final class RobotCoordinatorChanged extends RobotCoordinatorState {
  /// The short alias the binding recorded.
  final String alias;

  /// The coordinator of that alias as the list gives it now, when it still has it.
  final Coordinator? listed;

  /// Whether the note of the words says the robot's trade is in progress there (#345): the red alert, with « Details of {coordinator} » when the list still has it; the orange one otherwise.
  final bool inProgress;

  const RobotCoordinatorChanged(
    this.alias,
    this.listed, {
    this.inProgress = false,
  });
}

/// What the panel of a robot bound to a coordinator is doing.
sealed class RobotActivity {
  const RobotActivity();

  @override
  String toString() => '$runtimeType';
}

/// The robot is read back once Tor is ready, which it is not yet: [tor] says whether it connects or failed.
final class RobotWaitingForTor extends RobotActivity {
  final TorWait tor;

  const RobotWaitingForTor(this.tor);
}

/// Which request the panel is making.
enum RobotContactKind {
  /// A first contact, which creates the robot on a coordinator that does not know it: « Building your robot! ».
  create,

  /// A read back, which creates nothing: « Looking for orders! ».
  read,
}

/// The coordinator of a binding bound again from the note of the words answered that it does not know the robot (`RobotUnknown`, #345): the robot is no longer read there of the app's own accord. [inProgress] when the note says its trade is in progress: the red alert with « Retry », which reads it back there only, never a first contact; otherwise the orange alert, with no button.
///
/// The ordinary « does not know this robot yet » of a robot this device bound itself stays a [RobotFailed], or a [RobotUnknownWithTradeRecord] when the device holds a trade record of it (#352).
final class RobotUnknownToNoteCoordinator extends RobotActivity {
  final bool inProgress;

  const RobotUnknownToNoteCoordinator({required this.inProgress});
}

/// The coordinator of a binding made on this device answered that it does not know the robot (`RobotUnknown`), while this device holds a trade record of that robot (#352, seen in a real trial of 2026-12-03): the coordinator deletes at its nightly cleaning a robot with no active trade, no contract and no reward, a take whose bond was never locked included, and putting it there again would serve nothing. « Does not know this robot » in grey, with no button: never a first contact.
///
/// A robot without a trade record keeps the [RobotFailed] of a `RobotUnknown`, with « Retry »; a binding bound again from the note of the words keeps its [RobotUnknownToNoteCoordinator].
final class RobotUnknownWithTradeRecord extends RobotActivity {
  const RobotUnknownWithTradeRecord();
}

/// A coordinator the note of the words names for a robot in conflict answered that it does not know the robot (`RobotUnknown`, #349): an answer, not a failure; no button, but « Retry » ([retry]) where the note says the robot's trade is in progress there, which reads it there again, never a first contact (security review of PR 353, C1).
final class RobotUnknownAtNamed extends RobotActivity {
  final bool retry;

  const RobotUnknownAtNamed({this.retry = false});
}

/// A request is running: [kind] says which, and [slow] that it has run for a while, which the panel says.
final class RobotContacting extends RobotActivity {
  final RobotContactKind kind;
  final bool slow;

  const RobotContacting(this.kind, {this.slow = false});
}

/// The coordinator answered with the robot: what the use case shows of it.
final class RobotKnown extends RobotActivity {
  final RobotOnCoordinatorFace face;

  const RobotKnown(this.face);
}

/// The last request failed: why, and the way out the panel offers.
final class RobotFailed extends RobotActivity {
  final RobotRequestProblem problem;

  /// Which call failed: a put of the robot on its coordinator ([RobotContactKind.create]), whose read back or first contact may have left before a later step was refused, or a read back ([RobotContactKind.read]), which sends nothing when the feature refuses it.
  ///
  /// So a refusal of the database after a put never says that nothing was sent (second security pass on step 5).
  final RobotContactKind kind;

  const RobotFailed(this.problem, {required this.kind});
}

/// A first contact to [coordinator] that failed, and why.
final class RobotAttempt {
  final Coordinator coordinator;
  final RobotRequestProblem problem;

  const RobotAttempt(this.coordinator, this.problem);

  @override
  String toString() => 'RobotAttempt(${coordinator.shortAlias}, $problem)';
}

/// The way out of a failed robot request, as the design note of #29 (§ 2.3) gives it.
enum RobotWayOut {
  /// « Retry » reads the robot back from its coordinator: a request that may have reached it is never sent again as a first contact.
  readBack,

  /// « Retry » puts the robot on the coordinator of its binding again, which the use case does by reading it back first and making a new first contact only when the coordinator does not know it: the coordinator said it does not know the robot, or refused its key as too recent.
  firstContact,

  /// No button: the text says to use another robot, or there is nothing to retry.
  none,
}

/// Why a robot request failed: refused by the feature ([RobotRequestRefused]), or answered with a failure by the coordinator or its transport ([RobotRequestAnswered]).
sealed class RobotRequestProblem {
  const RobotRequestProblem();

  /// What « Retry » does after it, if anything.
  RobotWayOut get wayOut;
}

/// The feature refused the request, before it left or after its answer: a [P2pFailure].
final class RobotRequestRefused extends RobotRequestProblem {
  final P2pFailure failure;

  const RobotRequestRefused(this.failure);

  @override
  RobotWayOut get wayOut => switch (failure) {
    P2pStorageFailure() ||
    RobotCoordinatorBusyFailure() ||
    RobotKeyComputeFailure() => RobotWayOut.readBack,
    GarageKeyMissingFailure() ||
    GarageKeyAlreadyStoredFailure() ||
    GarageKeyLockedFailure() ||
    GarageKeyUnreadableFailure() ||
    GarageKeyUnusableFailure() ||
    GarageKeyNotSavedFailure() ||
    GarageKeyNotDeletedFailure() ||
    GarageKeyInvalidFailure() ||
    GarageKeyIsInternalFailure() ||
    GarageRobotUnavailableFailure() ||
    RobotBoundToAnotherCoordinatorFailure() ||
    RobotCoordinatorChangedFailure() ||
    RobotHistoryUnknownFailure() ||
    RobotNotBoundFailure() ||
    RobotCoordinatorTooManyRefusalsFailure() ||
    RobotReleasedFailure() ||
    // The failures of the keys of the words (#81): no robot request of the panel gives them.
    GarageKeyNoWalletFailure() ||
    GarageKeyPassphraseFailure() ||
    GarageKeyNoWordsFailure() ||
    GarageKeyMismatchFailure() ||
    GarageKeyLastIndexFailure() ||
    // The failures of the trade records and of the robot of a new trade (#85): no robot request of the panel gives them.
    TradeCoordinatorNotOnNetworkFailure() ||
    TradeKeyMissingFailure() ||
    TradeAlreadyRecordedFailure() ||
    RobotNotForNewTradeFailure() ||
    TradeClosedFailure() => RobotWayOut.none,
  };

  @override
  String toString() => 'RobotRequestRefused(${failure.runtimeType})';
}

/// The coordinator, or the transport to it, answered with a [CoordinatorFailure].
final class RobotRequestAnswered extends RobotRequestProblem {
  final CoordinatorFailure failure;

  const RobotRequestAnswered(this.failure);

  @override
  RobotWayOut get wayOut => switch (failure) {
    RobotUnknown() => RobotWayOut.firstContact,
    RobotKeysRefused(reason: RobotKeysRefusal.keyTooRecent) =>
      RobotWayOut.firstContact,
    RobotKeysRefused() ||
    RobotCredentialsRejected() ||
    RobotNicknameTaken() ||
    RobotMismatchFailure() ||
    // Only the calls on an order give it, which no robot request of the panel makes.
    CoordinatorOrderFailure() => RobotWayOut.none,
    CoordinatorTransportFailure() ||
    CoordinatorNotOnNetwork() ||
    CoordinatorUnexpectedStatus() ||
    CoordinatorNotJson() ||
    CoordinatorResponseMalformed() ||
    CoordinatorIdentityFailure() => RobotWayOut.readBack,
  };

  @override
  String toString() => 'RobotRequestAnswered(${failure.runtimeType})';
}
