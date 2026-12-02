import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show RobosatsNetwork, WordsNoteCoordinator, WordsNoteLink;

import '../p2p_failure.dart';
import '../robot_binding.dart';

/// What `p2p.sqlite` keeps of the note of the words on each network (schema 12, #81, design note `docs/design/garage-key-from-the-words.md` § 4): the links read, never deleted, and, per network, the times of the last readings that reached a majority, the highest key number read and the last write a majority accepted.
///
/// Never a key, N, W, V or a note: links, numbers, times and one digest. The database's triggers (`words_notes.drift`) keep a link and a reading from being deleted, written twice or moved, and the key number read from going down, whatever statement writes.
///
/// A link names a robot of a key of this device when its key is the number of an internal Garage Key activated on the link's network whose fingerprint is that key's, or `x` and the first 16 characters of that key's fingerprint, whatever the key (an imported key may have become internal): [linksNaming], [restoreBinding], [recordRobotUnknown] and [recordSeenClosed] find a robot's links by that one rule, in SQL, as `WordsNoteBindings` does in memory.
abstract interface class WordsNoteRepository {
  /// What this device read and wrote of the note on [network]; every field `null` before the first.
  @useResult
  Future<Result<WordsNoteStanding, P2pFailure>> standingOf(
    RobosatsNetwork network,
  );

  /// Records the links of one valid note read on [network], each with the identity that note gave its handle (`null` when it gave none it could read): a link already recorded with that identity is kept, its mark `open` set when this note says the trade is in progress, never cleared here.
  @useResult
  Future<Result<void, P2pFailure>> recordLinks(
    RobosatsNetwork network,
    Iterable<WordsNoteLinkRead> links,
  );

  /// Records that a valid note on [network] gave the key number [index]: kept when above the one recorded, never lowered.
  @useResult
  Future<Result<void, P2pFailure>> recordKeyIndex(
    RobosatsNetwork network,
    int index,
  );

  /// Records a reading of [network] that reached a strict majority of the relays, started at [at]: T, and, when [full], the time of the last full reading.
  @useResult
  Future<Result<void, P2pFailure>> recordReading(
    RobosatsNetwork network, {
    required DateTime at,
    required bool full,
  });

  /// Records a note written on [network] that a strict majority of the relays accepted at [at], with the [digest] of what it held.
  @useResult
  Future<Result<void, P2pFailure>> recordDeposit(
    RobosatsNetwork network, {
    required DateTime at,
    required String digest,
  });

  /// Every link read on [network], one per row: a link that two notes gave two identities comes twice.
  @useResult
  Future<Result<List<WordsNoteLinkRead>, P2pFailure>> linksOf(
    RobosatsNetwork network,
  );

  /// Every link read, on both networks, one per row, with what this device recorded of it: for the step that binds robots again from the links (`WordsNoteBindings`).
  @useResult
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> allLinks();

  /// The links read, on both networks, that name [robot]: by the number of an internal Garage Key activated with the robot's key fingerprint on the link's network, or by `x` and the first 16 characters of that fingerprint; empty when none does.
  @useResult
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> linksNaming(
    RobotSlot robot,
  );

  /// Binds [robot] again to [coordinator], the identity of the link's tag [tag], when its index has no binding on either network: the third writer of `robot_bindings`, beside the bind of `FetchRobotUsecase` and the reservation of a new trade's robot, called by `WordsNoteBindings` (design note § 4, « What a link does on a device ») and, with [setAside], by `ReadRobotAtNamedCoordinatorsUsecase` (#349).
  ///
  /// The binding's provenance is `acknowledged`: the robot's credential went to that coordinator before, from another installation, so it may live elsewhere too, and a binding of that provenance never takes a pending take or make (`TradeRecordRepository.recordPendingTake`). It needs no history of the key, which a reinstall loses.
  /// [setAside] are the tags of the other links of a robot the note placed at several coordinators, whose coordinators answered `RobotUnknown` while [coordinator] knew the robot (#349): their links, which produced no binding, get the time of that `RobotUnknown` (`robot_unknown_at`), once; none for a link of one robot.
  /// The links of [setAside] are set aside first, then the links that name the robot with [tag] are marked as producing the binding (`produced_binding`), by a statement that marks them only while the robot has no binding; then the binding is written: all in one transaction, so that a crash leaves either everything or nothing, and a binding written meanwhile by another writer leaves nothing either.
  /// `true` when this call wrote the binding; `false` when the index was bound already, to whatever coordinator, and nothing was written. [coordinator] must be on the robot's network, [tag] its hash, and no tag of [setAside] that hash, or nothing is written and it is a [P2pStorageFailure].
  /// It returns only once the transaction is committed, the binding on disk.
  @useResult
  Future<Result<bool, P2pFailure>> restoreBinding(
    RobotSlot robot,
    CoordinatorIdentity coordinator,
    WordsNoteCoordinator tag, {
    required DateTime at,
    Iterable<WordsNoteCoordinator> setAside = const [],
  });

  /// Records, once, that the coordinator of [tag] answered `RobotUnknown` for [robot], on the links that name the robot with that tag and produced its binding: the binding is set aside (no more automatic reads, never a first contact, never a new trade). A binding not produced by a link is not touched.
  @useResult
  Future<Result<void, P2pFailure>> recordRobotUnknown(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  });

  /// Records, once, that the coordinator of [tag] showed [robot] without an active order, on the links that name the robot with that tag: a note this device writes no longer says its trade is in progress.
  @useResult
  Future<Result<void, P2pFailure>> recordSeenClosed(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  });
}

/// One row of the links read, with what this device recorded of it: the network whose note gave it, the link, the identity tag its note gave the handle (`null` when none it could read), and whether it produced a binding, saw a `RobotUnknown` from that binding's coordinator, and saw the robot without an active order.
@immutable
final class StoredWordsNoteLink {
  final RobosatsNetwork network;
  final WordsNoteLink link;
  final WordsNoteCoordinator? coordinator;

  /// `produced_binding`: the link bound its robot again on this device.
  final bool restored;

  /// `robot_unknown_at` is set: the coordinator of the binding it produced answered `RobotUnknown`; or, for a link that produced no binding, its coordinator answered `RobotUnknown` while the other coordinator the note named knew the robot, which was bound there (#349).
  final bool setAside;

  /// `closed_seen_at` is set: this device saw the robot without an active order.
  final bool seenClosed;

  const StoredWordsNoteLink(
    this.network,
    this.link,
    this.coordinator, {
    this.restored = false,
    this.setAside = false,
    this.seenClosed = false,
  });

  @override
  bool operator ==(Object other) =>
      other is StoredWordsNoteLink &&
      other.network == network &&
      other.link == link &&
      other.coordinator == coordinator &&
      other.restored == restored &&
      other.setAside == setAside &&
      other.seenClosed == seenClosed;

  @override
  int get hashCode =>
      Object.hash(network, link, coordinator, restored, setAside, seenClosed);

  @override
  String toString() => 'StoredWordsNoteLink(•••)';
}

/// One link of a note of the words as this device read it: the link, the identity tag its note gave its handle, or `null` when that note gave none it could read (no tag, or two contents for one handle), and whether this device recorded the robot seen without an active order (`words_note_links.closed_seen_at`, set by the robot use cases' read, [WordsNoteRepository.recordSeenClosed]).
@immutable
final class WordsNoteLinkRead {
  final WordsNoteLink link;
  final WordsNoteCoordinator? coordinator;
  final bool seenClosed;

  const WordsNoteLinkRead(
    this.link,
    this.coordinator, {
    this.seenClosed = false,
  });

  @override
  bool operator ==(Object other) =>
      other is WordsNoteLinkRead &&
      other.link == link &&
      other.coordinator == coordinator &&
      other.seenClosed == seenClosed;

  @override
  int get hashCode => Object.hash(link, coordinator, seenClosed);

  @override
  String toString() => 'WordsNoteLinkRead(•••)';
}

/// What this device read and wrote of the note of the words on one network.
@immutable
final class WordsNoteStanding {
  /// T: when the last reading that reached a majority started.
  final DateTime? readAt;

  /// When the last full reading (without `since`) that reached a majority started.
  final DateTime? fullReadAt;

  /// The highest key number a valid note gave.
  final int? keyIndex;

  /// When the last note written was accepted by a majority, and the digest of what it held.
  final DateTime? depositedAt;
  final String? depositDigest;

  const WordsNoteStanding({
    this.readAt,
    this.fullReadAt,
    this.keyIndex,
    this.depositedAt,
    this.depositDigest,
  });

  @override
  bool operator ==(Object other) =>
      other is WordsNoteStanding &&
      other.readAt == readAt &&
      other.fullReadAt == fullReadAt &&
      other.keyIndex == keyIndex &&
      other.depositedAt == depositedAt &&
      other.depositDigest == depositDigest;

  @override
  int get hashCode =>
      Object.hash(readAt, fullReadAt, keyIndex, depositedAt, depositDigest);

  @override
  String toString() => 'WordsNoteStanding(•••)';
}
