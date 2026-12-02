import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show RobosatsNetwork, WordsNoteCoordinator, WordsNoteLink;

import '../p2p_failure.dart';

/// What `p2p.sqlite` keeps of the note of the words on each network (schema 12, #81, design note `docs/design/garage-key-from-the-words.md` § 4): the links read, never deleted, and, per network, the times of the last readings that reached a majority, the highest key number read and the last write a majority accepted.
///
/// Never a key, N, W, V or a note: links, numbers, times and one digest. The database's triggers (`words_notes.drift`) keep a link and a reading from being deleted, written twice or moved, and the key number read from going down, whatever statement writes.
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
}

/// One link of a note of the words as this device read it: the link, the identity tag its note gave its handle, or `null` when that note gave none it could read (no tag, or two contents for one handle), and whether this device recorded the robot seen without an active order (`words_note_links.closed_seen_at`, which the step that reads robots again sets; never in this step).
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
