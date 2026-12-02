import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:p2p/src/domain/garage_note_compute_port.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

/// The JSON of the one event of [note], as a relay stores and answers it.
String eventOf(NostrRelayPublication note) =>
    jsonEncode((jsonDecode(note.relayMessages.single) as List<Object?>)[1]);

/// A note of [identity] saying [index], written at [at], as another device or the official client writes it: public test keys only.
String noteOf(NostrKeyPair identity, int index, DateTime at, {int seed = 1}) =>
    switch (GarageRecoveryNote.composeFor(
      identity,
      accountIndex: index,
      now: at,
      random: Random(seed),
    )) {
      Ok(:final value) => eventOf(value),
      Err(:final failure) => throw StateError('$failure'),
    };

/// The `p` tag values of the wrap [event].
Set<String> addresseesOf(String event) => {
  for (final tag
      in ((jsonDecode(event) as Map<String, Object?>)['tags'] as List<Object?>))
    if (tag is List<Object?> && tag.length >= 2 && tag[0] == 'p')
      tag[1] as String,
};

/// What one relay of [FakeNoteRelays] does with a read.
typedef RelayAnswer =
    Future<NostrRelayRead> Function(
      List<String> stored,
      List<NostrRelayFilter> filters,
    );

/// The relays of the coordinators, played in memory: each stores the events published to it and answers a read with those addressed to the filters' identities, its whole answer, unless the test gave it another behaviour.
final class FakeNoteRelays implements OwnSessionNostrRelayTransport {
  /// The events each relay holds, in the order received.
  final Map<Uri, List<String>> stored = {};

  /// What a relay does with a read, where the test set it; the others answer whole.
  final Map<Uri, RelayAnswer> answers = {};

  /// The relays that cannot be reached: a read gives nothing, a publication is unreachable.
  final Set<Uri> down = {};

  /// Every read, in order: the relay and the filters' JSON.
  final List<(Uri, List<String>)> reads = [];

  /// Every publication, in order: the relay and its event.
  final List<(Uri, String)> published = [];

  /// Every publication asked, in order, before [holdPublications] lets it through: the relay and its event.
  final List<(Uri, String)> asked = [];

  /// While set, each publication waits for it before it is stored and answered.
  Future<void>? holdPublications;

  /// What a relay answers to a publication, where the test set it (a refusal, say): nothing is stored; the others accept and store.
  final Map<Uri, NostrRelayOutcome> publicationAnswers = {};

  /// The bound of events each read asked, in order (`null` for the transport's own).
  final List<int?> maxEventsAsked = [];

  /// The subscription label of each filter read, in order: what the relay sees of the client's name for its subscriptions.
  final List<String> labels = [];

  /// The events of [relay].
  List<String> on(Uri relay) => stored.putIfAbsent(relay, () => []);

  @override
  Future<NostrRelayRead> readOnOwnSession(
    Uri relay,
    List<NostrRelayFilter> filters, {
    int? maxEvents,
  }) async {
    reads.add((relay, [for (final filter in filters) filter.toJson()]));
    maxEventsAsked.add(maxEvents);
    labels.addAll([for (final filter in filters) filter.subscriptionLabel]);
    if (down.contains(relay)) return const NostrRelayRead.none('unreachable');
    final answer = answers[relay];
    if (answer != null) return answer(on(relay), filters);
    final events = matching(on(relay), filters);
    // As the transport does: past the bound asked, the read is cut at it, incomplete.
    if (maxEvents != null && events.length > maxEvents) {
      return cutAt(events, maxEvents);
    }
    return NostrRelayRead(events: events, complete: true, label: 'answered');
  }

  @override
  Future<NostrRelayOutcome> publishOnOwnSession(
    Uri relay,
    NostrRelayPublication message,
  ) async {
    if (down.contains(relay)) return const NostrRelayUnreachable();
    final event = eventOf(message);
    asked.add((relay, event));
    if (holdPublications case final hold?) await hold;
    if (publicationAnswers[relay] case final answer?) return answer;
    published.add((relay, event));
    on(relay).add(event);
    return const NostrRelayAccepted();
  }

  /// What the transport gives for a relay that sent more than [bound] events: the first [bound], the read incomplete, `tooManyEvents`.
  static NostrRelayRead cutAt(List<String> events, int bound) => NostrRelayRead(
    events: events.take(bound),
    complete: false,
    label: 'tooManyEvents',
  );

  /// The events of [events] a relay gives for [filters], as NIP-01 reads a filter: for a filter with `#p`, those whose `p` tag names one of its identities; for a filter with `authors`, those of one of its authors, of its kinds, dated at or after its `since`, the newest first up to its `limit`.
  static List<String> matching(
    List<String> events,
    List<NostrRelayFilter> filters,
  ) {
    final given = <String>[];
    for (final filter in filters) {
      final json = jsonDecode(filter.toJson()) as Map<String, Object?>;
      if (json['#p'] case final List<Object?> identities) {
        given.addAll([
          for (final event in events)
            if (addresseesOf(event).any(identities.contains)) event,
        ]);
        continue;
      }
      final authors = (json['authors'] as List<Object?>).cast<String>();
      final kinds = (json['kinds'] as List<Object?>).cast<int>();
      final since = json['since'] as int?;
      final limit = json['limit'] as int?;
      final chosen = [
        for (final event in events)
          if (_fields(event)
              case (final String author, final int kind, final int createdAt)
              when authors.contains(author) &&
                  kinds.contains(kind) &&
                  (since == null || createdAt >= since))
            (event, createdAt),
      ]..sort((a, b) => b.$2.compareTo(a.$2));
      given.addAll([
        for (final (event, _) in chosen.take(limit ?? chosen.length)) event,
      ]);
    }
    return given;
  }

  static (Object?, Object?, Object?) _fields(String event) {
    final json = jsonDecode(event) as Map<String, Object?>;
    return (json['pubkey'], json['kind'], json['created_at']);
  }
}

/// The work on the notes run on the test's isolate, as the app's isolate runs it, each reading recorded.
final class InlineNoteCompute implements GarageNoteComputePort {
  /// The number of events of each reading, in order: one per relay that answered events.
  final List<int> readings = [];

  /// The number of notes composed, or asked to be.
  int composed = 0;

  /// Thrown in place of the next composition, then cleared: a bug of the work.
  Error? composeError;

  /// An event whose reading throws a `StateError`, as a bug of the work would.
  static const failing = 'an event the work fails on';

  @override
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
  }) async {
    composed++;
    if (composeError case final error?) {
      composeError = null;
      throw error;
    }
    return Ok(
      GarageRecoveryNote.composeFor(
        identity,
        accountIndex: accountIndex,
        now: now,
        random: Random(3),
      ),
    );
  }

  /// The number of events of each reading of the note of the words, in order.
  final List<int> wordsReadings = [];

  /// The number of notes of the words composed.
  int wordsComposed = 0;

  /// While set, each reading of the note of the words waits for it: a relay's events that take long to read.
  Future<void>? holdWordsReadings;

  /// While set, each composition of a note of the words waits for it: a slow isolate.
  Future<void>? holdWordsCompose;

  @override
  Future<Result<WordsNoteRelayReading, RobotKeyComputeFailure>> readWordsNotes(
    WordsNoteKeys keys,
    List<String> events, {
    required Duration limit,
  }) async {
    wordsReadings.add(events.length);
    if (holdWordsReadings case final hold?) {
      var slow = false;
      await hold.timeout(limit, onTimeout: () => slow = true);
      if (slow) return const Err(RobotKeyComputeFailure());
    }
    return Ok(WordsNoteRelayReading.of(keys, events));
  }

  @override
  Future<Result<OutgoingWordsNote, RobotKeyComputeFailure>> composeWordsNote(
    WordsNoteKeys keys,
    WordsNoteContent content, {
    required DateTime now,
  }) async {
    wordsComposed++;
    if (holdWordsCompose case final hold?) await hold;
    return Ok(WordsNote.compose(keys, content, now: now, random: Random(5)));
  }

  @override
  Future<Result<GarageRecoveryReading?, RobotKeyComputeFailure>> readNotes(
    List<NostrKeyPair> identities,
    List<String> events, {
    required Duration limit,
  }) async {
    readings.add(events.length);
    if (events.contains(failing)) throw StateError('a bug of the work');
    return Ok(GarageRecoveryNote.latestNoteFor(identities, events));
  }
}
