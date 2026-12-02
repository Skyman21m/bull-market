import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        AccountIndexOutOfRange,
        GarageRecoveryReading,
        NostrKeyPair,
        OutgoingGarageRecoveryNote,
        OutgoingWordsNote,
        WordsNote,
        WordsNoteContent,
        WordsNoteKeys,
        WordsNoteNotAWrapOfW,
        WordsNoteReading,
        WordsNoteRefusal,
        WordsNoteRumorNotANote,
        WordsNoteRumorUndecryptable,
        WordsNoteSealNotOfN,
        WordsNoteSealSignature,
        WordsNoteTooLong,
        WordsNoteWrapRecipient,
        WordsNoteWrapSignature,
        WordsNoteWrapUndecryptable;

import 'p2p_failure.dart';

/// Runs the work on the RoboSats recovery note of a Garage Key away from the UI isolate (#81): tests replace it.
///
/// Composing a note takes three BIP-340 signatures checked, two key agreements and a throwaway key in pure Dart, and reading one relay's answer can cost about 25 seconds of computing on a desktop for a thousand events a hostile relay made up (`packages/robosats/README.md`, « The recovery note of a Garage Key »): on the UI isolate, either would freeze the screens.
/// What crosses to the other isolate is the key's recovery identities, never the Garage Key: they are secrets too, enough to write notes that count, so they are kept no longer than the work.
abstract interface class GarageNoteComputePort {
  /// The note of [identity] that says [accountIndex], as `GarageRecoveryNote.composeFor` builds it with a secure source of randomness, at [now].
  ///
  /// The inner result is the package's: [AccountIndexOutOfRange] for an index outside 0 to 2,147,483,647. The outer [RobotKeyComputeFailure] when the work could not be started: nothing was built.
  Future<
    Result<
      Result<OutgoingGarageRecoveryNote, AccountIndexOutOfRange>,
      RobotKeyComputeFailure
    >
  >
  composeNote(
    NostrKeyPair identity, {
    required int accountIndex,
    required DateTime now,
  });

  /// The latest note of [identities] among [events], the events one relay answered, as `GarageRecoveryNote.latestNoteFor` reads them (at most its bound of events), or `null` when none counts; one call per relay, never a list that mixes relays.
  ///
  /// The work is stopped when it takes longer than [limit], which gives a [RobotKeyComputeFailure], as does work that could not be started: nothing was read.
  Future<Result<GarageRecoveryReading?, RobotKeyComputeFailure>> readNotes(
    List<NostrKeyPair> identities,
    List<String> events, {
    required Duration limit,
  });

  /// The notes of the words among [events], the events one relay answered, read with [keys] as `WordsNote.readAll` reads them, each refusal counted by the check that made it ([WordsNoteRelayReading.of]); one call per relay.
  ///
  /// The work is stopped when it takes longer than [limit], which gives a [RobotKeyComputeFailure], as does work that could not be started: nothing was read (#81, security review of #335, R1: a relay that answers events of W with a false signature costs their verification, about 15 ms each).
  /// What crosses to the other isolate is the three keys of the note, for the time of the work.
  Future<Result<WordsNoteRelayReading, RobotKeyComputeFailure>> readWordsNotes(
    WordsNoteKeys keys,
    List<String> events, {
    required Duration limit,
  });

  /// The note of the words of [content] by [keys], written at [now], as `WordsNote.compose` builds it with a secure source of randomness; a [RobotKeyComputeFailure] when the work could not be started.
  Future<Result<OutgoingWordsNote, RobotKeyComputeFailure>> composeWordsNote(
    WordsNoteKeys keys,
    WordsNoteContent content, {
    required DateTime now,
  });
}

/// What the events of one relay held of the note of the words: the valid notes, and how many events each check of the reader refused, by a fixed word per check (for the P2P log: counts only, never an event).
final class WordsNoteRelayReading {
  final List<WordsNoteReading> notes;

  /// The refusals by the word of their check ([refusalWord]), only the checks that refused something.
  final Map<String, int> refusals;

  WordsNoteRelayReading(
    Iterable<WordsNoteReading> notes,
    Map<String, int> refusals,
  ) : notes = List.unmodifiable(notes),
      refusals = Map.unmodifiable(refusals);

  /// The events of one relay read with [keys]: `WordsNote.readAll`, each refusal counted.
  factory WordsNoteRelayReading.of(WordsNoteKeys keys, List<String> events) {
    final refusals = <String, int>{};
    final notes = WordsNote.readAll(
      keys,
      events,
      onRefusal: (refusal) => refusals.update(
        refusalWord(refusal),
        (n) => n + 1,
        ifAbsent: () => 1,
      ),
    );
    return WordsNoteRelayReading(notes, refusals);
  }

  /// The fixed word of the check that made [refusal], for a log line.
  static String refusalWord(WordsNoteRefusal refusal) => switch (refusal) {
    WordsNoteTooLong() => 'tooLong',
    WordsNoteNotAWrapOfW() => 'notAWrapOfW',
    WordsNoteWrapSignature() => 'wrapSignature',
    WordsNoteWrapRecipient() => 'wrapRecipient',
    WordsNoteWrapUndecryptable() => 'wrapUndecryptable',
    WordsNoteSealNotOfN() => 'sealNotOfN',
    WordsNoteSealSignature() => 'sealSignature',
    WordsNoteRumorUndecryptable() => 'rumorUndecryptable',
    WordsNoteRumorNotANote() => 'rumorNotANote',
  };
}
