import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/isolate_garage_note_compute.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/words_note_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/garage_note_compute_port.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/recovery_note_sync.dart' show newTradeNoteWait;
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/words_note_key_source.dart';
import 'package:p2p/src/domain/words_note_sync.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/garage_words.dart';
import 'support/key_output.dart';
import 'support/note_relays.dart';

/// The note of the words kept on the coordinators' relays (#81, design note `docs/design/garage-key-from-the-words.md` § 4, first half of its step 5): read in full or since T, its links and key number kept, written on four paths only after a reading of the run with a majority, against relays played in memory. Keys: N of the public test phrase « abandon ×11 about » on mainnet (the design note's vector), never a wallet's.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final relays = nostrRelaysOfNetwork(Federation.robosats, network);
  final at = DateTime.utc(2026, 12, 1, 12);

  // N of « abandon ×11 about » on mainnet, the design note's vector (§ 4, « Its keys »).
  const noteKeyHex =
      '727734121e7914c7ed554b37e15e4f6bb0887c9a7a61f0b01756b066a3e958cd';
  final noteKey = [
    for (var i = 0; i < 64; i += 2)
      int.parse(noteKeyHex.substring(i, i + 2), radix: 16),
  ];
  WordsNoteKeys keysOfWords() => WordsNoteKeys.fromNoteKey(noteKey);
  const wrapPublic =
      'c8bd598b436f90a9c629e43f6a872043f4fe63bf086477ead1cc49d23488b5f8';
  const recipientPublic =
      '74e8e212c27766e9daaf574c993f707a9104998702f6a00eaec3a15e858fd32d';

  CoordinatorIdentity identityOf(int coordinator) =>
      CoordinatorIdentity.of(
        Federation.robosats.coordinators[coordinator],
        network,
      ) ??
      (throw StateError('a coordinator without an onion address'));
  WordsNoteCoordinator tagOf(int coordinator) {
    final identity = identityOf(coordinator);
    return WordsNoteCoordinator.ofIdentity(
      network: network,
      alias: identity.alias,
      onion: identity.onion,
      nodeKeys: identity.nodeKeys,
      nostrKey: identity.nostrKey,
    );
  }

  /// The fingerprint standing for internal Garage Key [index] of the test words, as the book records it.
  GarageKeyFingerprint fingerprintOf(String hex) =>
      GarageKeyFingerprint.stored(hex) ??
      (throw StateError('not a fingerprint'));
  GarageKeyFingerprint internal(int index) =>
      fingerprintOf('${index.toRadixString(16).padLeft(8, '0')}${'ab' * 28}');
  final external = fingerprintOf('1df8c2da915a1a13${'cd' * 24}');

  late P2pDatabase database;
  late FakeNoteRelays relaysPlayed;
  late InlineNoteCompute compute;
  late _NoteKeys noteKeys;
  late DateTime now;
  late List<(RobosatsNetwork, int)> activations;

  setUp(() {
    database = P2pDatabase.forTesting(NativeDatabase.memory());
    relaysPlayed = FakeNoteRelays();
    compute = InlineNoteCompute();
    noteKeys = _NoteKeys(keysOfWords);
    now = at;
    activations = [];
  });

  tearDown(() => database.close());

  TradeRecordRepositoryImpl recordsOf(P2pDatabase on) =>
      TradeRecordRepositoryImpl(on, clock: () => now);
  GarageKeyBookRepositoryImpl bookOf(P2pDatabase on) =>
      GarageKeyBookRepositoryImpl(on, clock: () => now);

  /// The keys of the words activated up to [index], as `GarageKeyRepository.activateUpTo` does, each under the fingerprint standing for it, at most 32 at a time.
  Future<Result<int, P2pFailure>> Function(RobosatsNetwork, int) activateOn(
    P2pDatabase on,
  ) => (network, index) async {
    activations.add((network, index));
    final book = bookOf(on);
    var keys = switch (await book.activatedKeys(network)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    var highest = keys.isEmpty ? -1 : keys.last.index;
    final target = min(index, highest + 32);
    while (highest < target) {
      highest++;
      expect(
        await book.activate(network, highest, internal(highest)),
        isA<Ok>(),
      );
    }
    keys = switch (await book.activatedKeys(network)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    return Ok(keys.last.index);
  };

  WordsNoteSync syncOn(
    P2pDatabase on, {
    Duration relayReadLimit = const Duration(seconds: 2),
    Duration newTradeWait = const Duration(seconds: 5),
    GarageNoteComputePort? work,
  }) => WordsNoteSync(
    relays: relaysPlayed,
    compute: work ?? compute,
    keys: noteKeys,
    notes: WordsNoteRepositoryImpl(on),
    bindings: recordsOf(on).noteBindingsOf,
    activated: bookOf(on).activatedKeys,
    activateUpTo: activateOn(on),
    federation: Federation.robosats,
    clock: () => now,
    readDeadline: const Duration(seconds: 5),
    relayReadLimit: relayReadLimit,
    newTradeWait: newTradeWait,
  );
  WordsNoteSync sync({
    Duration relayReadLimit = const Duration(seconds: 2),
    Duration newTradeWait = const Duration(seconds: 5),
    GarageNoteComputePort? work,
  }) => syncOn(
    database,
    relayReadLimit: relayReadLimit,
    newTradeWait: newTradeWait,
    work: work,
  );

  /// Internal Garage Keys 0 to [highest] activated on [on].
  Future<void> activate(P2pDatabase on, int highest) async {
    for (var index = 0; index <= highest; index++) {
      expect(
        await bookOf(on).activate(network, index, internal(index)),
        isA<Ok>(),
      );
    }
  }

  /// Robot [robot] of the key of [key] bound to [identity], or to coordinator [coordinator] of the list, for a new trade, with a pending take when [open], which it gives.
  Future<TradeRecord?> bind(
    P2pDatabase on,
    GarageKeyFingerprint key,
    int robot,
    int coordinator, {
    bool open = false,
    CoordinatorIdentity? identity,
  }) async {
    expect(
      await RobotBindingRepositoryImpl(
        on,
        clock: () => now,
      ).recordGeneratedKey(network, key),
      isA<Ok>(),
    );
    final reserved = await recordsOf(on).reserveForNewTrade(
      RobotSlot(network, key, robot),
      identity ?? identityOf(coordinator),
    );
    final reservation = switch (reserved) {
      Ok(value: final value?) => value,
      _ => throw StateError('not reserved'),
    };
    if (!open) return null;
    return switch (await recordsOf(on).recordPendingTake(
      reservation,
      orderId: 1000 + robot,
      role: TradeRole.buyer,
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
  }

  /// A note of [content] written by another device at [written], held by every relay of [among].
  String holdNote(
    WordsNoteContent content,
    DateTime written,
    Iterable<Uri> among, {
    int seed = 9,
  }) {
    final event = eventOf(
      WordsNote.compose(
        keysOfWords(),
        content,
        now: written,
        random: Random(seed),
      ),
    );
    for (final relay in among) {
      relaysPlayed.on(relay).add(event);
    }
    return event;
  }

  /// What the notes published hold, one per publication, read by the package's reader.
  List<WordsNoteReading> published() => [
    for (final (_, event) in relaysPlayed.published)
      switch (WordsNote.read(keysOfWords(), event)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      },
  ];

  Future<WordsNoteStanding> standingOn(P2pDatabase on) async =>
      switch (await WordsNoteRepositoryImpl(on).standingOf(network)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
  Future<List<WordsNoteLinkRead>> linksOn(P2pDatabase on) async =>
      switch (await WordsNoteRepositoryImpl(on).linksOf(network)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
  Future<int> bindingsOn(P2pDatabase on) async =>
      (await on
              .customSelect('SELECT count(*) AS n FROM robot_bindings')
              .getSingle())
          .read<int>('n');

  /// The filter each read sent, as a map.
  List<Map<String, Object?>> filtersRead() => [
    for (final (_, filters) in relaysPlayed.reads)
      jsonDecode(filters.single) as Map<String, Object?>,
  ];

  /// The reading of [notes] on the network, started and waited for until it ended and recorded what it kept.
  Future<void> readOnce(WordsNoteSync notes) async {
    await notes.beforeNewTrade(network);
    await notes.readingEnded(network);
  }

  /// Lets every write started in the background end: the writes of a network run one after the other.
  Future<void> settle(WordsNoteSync notes) async {
    await readOnce(notes);
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  group('reading', () {
    test(
      'a first opening reads every coordinator relay apart, in full, by W, at most 100 events, and keeps the links with their identities and the key number',
      () async {
        await activate(database, 0);
        final written = holdNote(
          WordsNoteContent(
            index: 2,
            coordinators: [tagOf(0), tagOf(1)],
            links: [
              WordsNoteLink.internal(0, 0, tagOf(0)),
              WordsNoteLink.internal(2, 5, tagOf(1), open: true),
              WordsNoteLink.external(external.hex, 3, tagOf(0)),
            ],
          ),
          at.subtract(const Duration(days: 2)),
          relays.take(4),
        );
        expect(written.length, 8701);
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        expect(relaysPlayed.reads.map((read) => read.$1), relays);
        expect(relaysPlayed.maxEventsAsked, everyElement(wordsNoteReadLimit));
        expect(
          filtersRead(),
          everyElement({
            'kinds': [1059],
            'authors': [wrapPublic],
            'limit': 100,
          }),
        );
        expect(compute.wordsReadings, [1, 1, 1, 1]);
        final links = await linksOn(database);
        expect(links, hasLength(3));
        expect(
          links.map((link) => (link.link.key, link.link.robot, link.link.open)),
          containsAll([
            ('0', 0, false),
            ('2', 5, true),
            ('x1df8c2da915a1a13', 3, false),
          ]),
        );
        expect(links.every((link) => link.coordinator != null), isTrue);
        final standing = await standingOn(database);
        expect(standing.keyIndex, 2);
        expect(standing.readAt, at);
        expect(standing.fullReadAt, at);
        // The keys up to the number read are activated, the selection untouched (the fake records the call).
        expect(activations, [(network, 2)]);
        // The subscription label is the fixed word, the same for every wallet (security review, R7).
        expect(relaysPlayed.labels, everyElement('notes'));
        expect(WordsNoteFilter(wrapPublic).subscriptionLabel, 'notes');
        // No binding is written from a link.
        expect(await bindingsOn(database), 0);
      },
    );

    test(
      'a later run reads with since = min(T, now) − 3 days, a week later in full again, and in full when T lies in the future',
      () async {
        await readOnce(sync());
        expect(filtersRead(), hasLength(6));
        expect(
          filtersRead().every((filter) => !filter.containsKey('since')),
          isTrue,
        );
        // A day later, a new run: since T − 3 days, rounded down to the UTC day (T is at noon: the window starts at midnight).
        relaysPlayed.reads.clear();
        now = at.add(const Duration(days: 1));
        await readOnce(sync());
        final since = DateTime.utc(2026, 11, 28).millisecondsSinceEpoch ~/ 1000;
        expect(
          at.subtract(const Duration(days: 3)),
          DateTime.utc(2026, 11, 28, 12),
        );
        expect(filtersRead(), everyElement(containsPair('since', since)));
        expect(
          WordsNoteSync.sinceOf(
            DateTime.utc(2026, 12, 1, 0, 0, 1),
            DateTime.utc(2026, 12, 2),
          ),
          DateTime.utc(2026, 11, 28).millisecondsSinceEpoch ~/ 1000,
        );
        expect(filtersRead().first['limit'], 100);
        // Seven days after the full reading: in full again.
        relaysPlayed.reads.clear();
        now = at.add(const Duration(days: 7));
        await readOnce(sync());
        expect(filtersRead().first.containsKey('since'), isFalse);
        // The clock was ahead at that reading, now corrected: T lies in the future, read in full, and T comes back down.
        relaysPlayed.reads.clear();
        now = at.add(const Duration(days: 2));
        await readOnce(sync());
        expect(filtersRead().first.containsKey('since'), isFalse);
        expect((await standingOn(database)).readAt, now);
      },
    );

    test(
      'a reading without a majority records no T: the next one is full again',
      () async {
        relaysPlayed.down.addAll(relays.take(3));
        await readOnce(sync());
        expect((await standingOn(database)).readAt, isNull);
        relaysPlayed
          ..down.clear()
          ..reads.clear();
        now = at.add(const Duration(hours: 1));
        await readOnce(sync());
        expect(filtersRead().first.containsKey('since'), isFalse);
        expect((await standingOn(database)).readAt, now);
      },
    );

    test(
      'a relay that answers an old note, or holds back the new one, changes nothing: the union and the largest number win, and the number never goes down',
      () async {
        holdNote(
          WordsNoteContent(
            index: 1,
            coordinators: [tagOf(0)],
            links: [WordsNoteLink.internal(0, 0, tagOf(0))],
          ),
          at.subtract(const Duration(days: 20)),
          [relays[0]],
          seed: 1,
        );
        holdNote(
          WordsNoteContent(
            index: 3,
            coordinators: [tagOf(0), tagOf(2)],
            links: [
              WordsNoteLink.internal(0, 0, tagOf(0)),
              WordsNoteLink.internal(3, 1, tagOf(2)),
            ],
          ),
          at.subtract(const Duration(days: 1)),
          relays.skip(1).take(4),
          seed: 2,
        );
        await readOnce(sync());
        expect((await standingOn(database)).keyIndex, 3);
        expect(await linksOn(database), hasLength(2));
        // A later run in which every relay gives only the old note: the number stays 3, the links stay.
        relaysPlayed.stored.clear();
        holdNote(
          WordsNoteContent(
            index: 1,
            coordinators: [tagOf(0)],
            links: [WordsNoteLink.internal(0, 0, tagOf(0))],
          ),
          at,
          relays,
          seed: 3,
        );
        now = at.add(const Duration(hours: 1));
        await readOnce(sync());
        expect((await standingOn(database)).keyIndex, 3);
        expect(await linksOn(database), hasLength(2));
        expect(activations.map((call) => call.$2), [3, 1]);
      },
    );

    test(
      'two notes that give one handle two identities keep both: the handle names nobody',
      () async {
        final forged = WordsNoteCoordinator(
          alias: tagOf(0).alias,
          hash: '${tagOf(0).handle}${'0' * 48}',
        );
        holdNote(
          WordsNoteContent(
            index: 0,
            coordinators: [tagOf(0)],
            links: [WordsNoteLink.internal(0, 4, tagOf(0))],
          ),
          at,
          relays.take(3),
          seed: 4,
        );
        holdNote(
          WordsNoteContent(
            index: 0,
            coordinators: [forged],
            links: [WordsNoteLink.internal(0, 4, forged)],
          ),
          at,
          relays.skip(3),
          seed: 5,
        );
        await readOnce(sync());
        final links = await linksOn(database);
        expect(
          links.map((link) => link.coordinator),
          unorderedEquals([tagOf(0), forged]),
        );
      },
    );

    test(
      'a relay that sends more events than the filter asked is not read and did not answer',
      () async {
        final flood = [
          for (var i = 0; i < 1000; i++)
            jsonEncode({
              'kind': 1059,
              'pubkey': wrapPublic,
              'created_at': i,
              'tags': [
                ['p', recipientPublic],
              ],
              'content': 'x',
              'id': '0' * 64,
              'sig': '0' * 128,
            }),
        ];
        for (final relay in relays.take(3)) {
          // What the real transport gives (`readOnOwnSession(maxEvents: 100)`): the first hundred, cut, `tooManyEvents`.
          relaysPlayed.answers[relay] = (_, _) async =>
              FakeNoteRelays.cutAt(flood, wordsNoteReadLimit);
        }
        final output = await captureKeyOutput(() async {
          await readOnce(sync());
        });
        // Their events never reach the reader; the three others answered, no majority of six.
        expect(compute.wordsReadings, isEmpty);
        expect((await standingOn(database)).readAt, isNull);
        final copies = _copies(output);
        expect(
          'P2P words note read: a relay did not answer (tooManyEvents)'
              .allMatches(output),
          hasLength(3 * copies),
        );
      },
    );

    test(
      'a relay whose events take longer than the relay\'s limit to read did not answer, within that limit',
      () async {
        holdNote(WordsNoteContent(index: 1), at, relays);
        final never = Completer<void>();
        compute.holdWordsReadings = never.future;
        final waited = Stopwatch()..start();
        await readOnce(sync(relayReadLimit: const Duration(milliseconds: 300)));
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        expect((await standingOn(database)).readAt, isNull);
        expect((await standingOn(database)).keyIndex, isNull);
      },
    );

    test(
      'a relay that sends events of W with false signatures: a hundred are refused, counted by check, through the app\'s isolate, well inside the relay\'s limit',
      () async {
        final note =
            jsonDecode(
                  eventOf(
                    WordsNote.compose(
                      keysOfWords(),
                      WordsNoteContent(index: 1),
                      now: at,
                      random: Random(6),
                    ),
                  ),
                )
                as Map<String, Object?>;
        // Each event keeps its true id and has a false signature (its last byte changed), the costly case: the id passes, the signature is verified and fails.
        final signature = note['sig'] as String;
        final forged = [
          for (var i = 0; i < 256; i++)
            if (i.toRadixString(16).padLeft(2, '0') != signature.substring(126))
              jsonEncode({
                ...note,
                'sig':
                    '${signature.substring(0, 126)}${i.toRadixString(16).padLeft(2, '0')}',
              }),
        ].take(100).toList();
        final watch = Stopwatch()..start();
        final read = await const IsolateGarageNoteCompute().readWordsNotes(
          keysOfWords(),
          forged,
          limit: wordsNoteRelayReadLimit,
        );
        watch.stop();
        expect(read, isA<Ok<WordsNoteRelayReading, RobotKeyComputeFailure>>());
        final value =
            (read as Ok<WordsNoteRelayReading, RobotKeyComputeFailure>).value;
        expect(value.notes, isEmpty);
        expect(value.refusals, {'wrapSignature': 100});
        expect(watch.elapsed, lessThan(wordsNoteRelayReadLimit));
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'a relay that closes the read asking for an authentication, or restricted, did not answer, each with its own log line',
      () async {
        relaysPlayed.answers[relays[0]] = (_, _) async => NostrRelayRead(
          events: const [],
          complete: false,
          label: 'closedByRelay',
          closedBecause: NostrRelayRefusalReason.authRequired,
        );
        relaysPlayed.answers[relays[1]] = (_, _) async => NostrRelayRead(
          events: const [],
          complete: false,
          label: 'closedByRelay',
          closedBecause: NostrRelayRefusalReason.restricted,
        );
        relaysPlayed.answers[relays[2]] = (_, _) async => NostrRelayRead(
          events: const [],
          complete: false,
          label: 'closedByRelay',
          closedBecause: NostrRelayRefusalReason.authRequired,
        );
        final output = await captureKeyOutput(() async {
          await readOnce(sync());
        });
        final copies = _copies(output);
        expect(
          'P2P words note read: a relay did not answer (authRequired)'
              .allMatches(output),
          hasLength(2 * copies),
        );
        expect(
          'P2P words note read: a relay did not answer (restricted)'.allMatches(
            output,
          ),
          hasLength(copies),
        );
        expect(output, contains('3 of 6 relays answered'));
        expect((await standingOn(database)).readAt, isNull);
      },
    );

    test(
      'a wallet without the note key reads, writes and waits for nothing, and the rest goes on',
      () async {
        noteKeys.refused = true;
        await activate(database, 3);
        await bind(database, internal(0), 1, 0);
        final notes = sync(newTradeWait: const Duration(seconds: 3));
        final waited = Stopwatch()..start();
        notes.opened(network);
        await notes.beforeNewTrade(network);
        notes.tradeConfirmed(_recordOf(RobotSlot(network, internal(0), 1)));
        notes.keyActivated(network);
        await settle(notes);
        expect(waited.elapsed, lessThan(const Duration(seconds: 1)));
        expect(relaysPlayed.reads, isEmpty);
        expect(relaysPlayed.published, isEmpty);
        expect(compute.wordsComposed, 0);
      },
    );
  });

  group('writing', () {
    test(
      'the first opening of the version, after a full reading with a majority, writes every binding of the network, internal and external, open when its trade is, readable by the package, its wrap the size of its tier',
      () async {
        await activate(database, 1);
        await bind(database, internal(0), 0, 0);
        await bind(database, internal(1), 2, 1, open: true);
        await bind(database, external, 7, 2);
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        expect(relaysPlayed.published, hasLength(relays.length));
        for (final (_, event) in relaysPlayed.published) {
          expect(utf8.encode(event).length, 8701);
        }
        final note = published().first;
        expect(note.index, 1);
        expect(
          note.links.map(
            (link) => (link.key, link.robot, link.handle, link.open),
          ),
          unorderedEquals([
            ('0', 0, tagOf(0).handle, false),
            ('1', 2, tagOf(1).handle, true),
            ('x1df8c2da915a1a13', 7, tagOf(2).handle, false),
          ]),
        );
        expect(
          note.coordinators.values,
          unorderedEquals([tagOf(0), tagOf(1), tagOf(2)]),
        );
        final standing = await standingOn(database);
        expect(standing.depositedAt, at);
        expect(standing.depositDigest, hasLength(64));
      },
    );

    test('the opening writes only on change or past seven days', () async {
      await activate(database, 0);
      await bind(database, internal(0), 0, 0);
      var notes = sync();
      notes.opened(network);
      await settle(notes);
      expect(relaysPlayed.published, hasLength(6));
      // A new run the next day, nothing changed: nothing written.
      relaysPlayed.published.clear();
      now = at.add(const Duration(days: 1));
      notes = sync();
      notes.opened(network);
      await settle(notes);
      expect(relaysPlayed.published, isEmpty);
      // A new binding: written.
      await bind(database, internal(0), 1, 1);
      now = at.add(const Duration(days: 2));
      notes = sync();
      notes.opened(network);
      await settle(notes);
      expect(relaysPlayed.published, hasLength(6));
      // Seven days after that write, nothing changed: written again.
      relaysPlayed.published.clear();
      now = at.add(const Duration(days: 9));
      notes = sync();
      notes.opened(network);
      await settle(notes);
      expect(relaysPlayed.published, hasLength(6));
    });

    test(
      'nothing a restore would lose (no link, key 0): read, never written, on every path',
      () async {
        await activate(database, 0);
        final notes = sync();
        notes.opened(network);
        notes.keyActivated(network);
        await settle(notes);
        expect(relaysPlayed.reads, hasLength(6));
        expect(relaysPlayed.published, isEmpty);
        expect(compute.wordsComposed, 0);
      },
    );

    test(
      'a confirmed trade writes after the reading, whatever was written before, and a « New key » writes the higher key',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        expect(relaysPlayed.published, hasLength(6));
        relaysPlayed.published.clear();
        await bind(database, internal(0), 1, 1, open: true);
        notes.tradeConfirmed(_recordOf(RobotSlot(network, internal(0), 1)));
        await settle(notes);
        expect(relaysPlayed.published, hasLength(6));
        expect(
          published().first.links
              .where((link) => link.open)
              .map((link) => link.robot),
          [1],
        );
        // The same content again: a trade writes all the same.
        relaysPlayed.published.clear();
        notes.tradeConfirmed(_recordOf(RobotSlot(network, internal(0), 1)));
        await settle(notes);
        expect(relaysPlayed.published, hasLength(6));
        relaysPlayed.published.clear();
        await activate(database, 1);
        notes.keyActivated(network);
        await settle(notes);
        expect(published().map((note) => note.index), List.filled(6, 1));
      },
    );

    test(
      'nothing is written without a reading of the run with a majority',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        relaysPlayed.down.addAll(relays.take(3));
        final notes = sync();
        notes.opened(network);
        notes.tradeConfirmed(_recordOf(RobotSlot(network, internal(0), 0)));
        notes.keyActivated(network);
        await settle(notes);
        expect(relaysPlayed.published, isEmpty);
        expect(compute.wordsComposed, 0);
      },
    );

    test(
      'a write more than ten minutes after the reading reads again first',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        expect(relaysPlayed.reads, hasLength(6));
        now = at.add(const Duration(minutes: 11));
        notes.tradeConfirmed(_recordOf(RobotSlot(network, internal(0), 0)));
        await settle(notes);
        expect(relaysPlayed.reads, hasLength(12));
      },
    );

    test(
      'a write that relays refuse, asking for an authentication or a proof of work, is not recorded: the next opening writes again',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        for (final relay in relays.take(2)) {
          relaysPlayed.publicationAnswers[relay] = const NostrRelayRefused(
            NostrRelayRefusalReason.authRequired,
          );
        }
        relaysPlayed.publicationAnswers[relays[2]] = const NostrRelayRefused(
          NostrRelayRefusalReason.proofOfWork,
        );
        late String output;
        output = await captureKeyOutput(() async {
          final notes = sync();
          notes.opened(network);
          await settle(notes);
        });
        expect(output, contains('accepted by 3 of 6 relays'));
        expect(
          output,
          contains(
            'P2P words note write: 2 relays asked for an authentication',
          ),
        );
        expect(
          output,
          contains('P2P words note write: 1 relays asked for a proof of work'),
        );
        expect((await standingOn(database)).depositedAt, isNull);
        relaysPlayed
          ..publicationAnswers.clear()
          ..published.clear();
        now = at.add(const Duration(hours: 2));
        final again = sync();
        again.opened(network);
        await settle(again);
        expect(relaysPlayed.published, hasLength(6));
        expect((await standingOn(database)).depositedAt, now);
      },
    );

    test(
      'two devices on the same words converge: each writes the union of what it holds and what it read',
      () async {
        final other = P2pDatabase.forTesting(NativeDatabase.memory());
        addTearDown(other.close);
        await activate(database, 0);
        await activate(other, 1);
        await bind(database, internal(0), 0, 0);
        await bind(other, internal(1), 3, 1, open: true);
        final first = sync();
        first.opened(network);
        await settle(first);
        now = at.add(const Duration(minutes: 1));
        final second = syncOn(other);
        second.opened(network);
        await settle(second);
        // The second device read the first one's link and wrote both, with its key 1.
        final last = published().last;
        expect(last.index, 1);
        expect(
          last.links.map((link) => (link.key, link.robot)),
          unorderedEquals([('0', 0), ('1', 3)]),
        );
        // The first device, in a later run, reads both, and its own next note holds both and key 1.
        now = at.add(const Duration(hours: 1));
        relaysPlayed.published.clear();
        final firstAgain = sync();
        firstAgain.opened(network);
        await settle(firstAgain);
        expect((await standingOn(database)).keyIndex, 1);
        final converged = published().last;
        expect(converged.index, 1);
        expect(
          converged.links.map((link) => (link.key, link.robot, link.open)),
          unorderedEquals([('0', 0, false), ('1', 3, true)]),
        );
      },
    );

    test(
      'the key number written never goes below a number read, the keys still being activated',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        holdNote(WordsNoteContent(index: 40), at, relays);
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        // 32 keys activated at most in one reading; the note written carries the 40 read.
        expect(switch (await bookOf(database).activatedKeys(network)) {
          Ok(:final value) => value.last.index,
          Err() => -1,
        }, 32);
        expect(published().map((note) => note.index), everyElement(40));
      },
    );
  });

  group('the open mark', () {
    test(
      'a trade closed on this device is never open in what it writes, though its own earlier note said open (design note § 4, « Merging »)',
      () async {
        await activate(database, 0);
        final record =
            await bind(database, internal(0), 0, 0, open: true) ??
            (throw StateError('no record'));
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        expect(published().last.links.single.open, isTrue);
        // A later run reads its own note, open; the trade ends; the next note says it no more, nor nine days later.
        now = at.add(const Duration(hours: 1));
        final later = sync();
        await readOnce(later);
        expect((await linksOn(database)).single.link.open, isTrue);
        expect(await recordsOf(database).closeTrade(record), isA<Ok>());
        relaysPlayed.published.clear();
        later.keyActivated(network);
        await settle(later);
        expect(
          published().map((note) => note.links.single.open),
          everyElement(isFalse),
        );
        now = at.add(const Duration(days: 9));
        relaysPlayed.published.clear();
        final nineDays = sync();
        nineDays.opened(network);
        await settle(nineDays);
        expect(published(), isNotEmpty);
        expect(
          published().map((note) => note.links.single.open),
          everyElement(isFalse),
        );
      },
    );

    test(
      'a robot recorded seen without an active order (closed_seen_at) is not open in what this device writes, whatever the notes say',
      () async {
        await activate(database, 0);
        await bind(database, internal(0), 0, 0);
        holdNote(
          WordsNoteContent(
            index: 0,
            coordinators: [tagOf(1)],
            links: [WordsNoteLink.internal(0, 4, tagOf(1), open: true)],
          ),
          at,
          relays,
        );
        final notes = sync();
        await readOnce(notes);
        // What the step that reads robots again will write; never this one.
        await database.customStatement(
          "UPDATE words_note_links SET closed_seen_at = 5 WHERE robot_index = 4",
        );
        expect(
          (await linksOn(database)).where((link) => link.seenClosed),
          hasLength(1),
        );
        notes.keyActivated(network);
        await settle(notes);
        final robot4 = published().last.links.where((link) => link.robot == 4);
        expect(robot4.single.open, isFalse);
        // Read again open, the mark stays down.
        now = at.add(const Duration(days: 8));
        relaysPlayed.published.clear();
        final again = sync();
        again.keyActivated(network);
        await settle(again);
        expect(
          published().last.links.where((link) => link.robot == 4).single.open,
          isFalse,
        );
      },
    );
  });

  group('a pass that never ends', () {
    test(
      'is ended past its deadline: the next trade pays no more waits, and a later pass starts',
      () async {
        final blocked = Completer<Result<WordsNoteKeys, P2pFailure>>();
        noteKeys.answer = () => blocked.future;
        WordsNoteSync bounded() => WordsNoteSync(
          relays: relaysPlayed,
          compute: compute,
          keys: noteKeys,
          notes: WordsNoteRepositoryImpl(database),
          bindings: recordsOf(database).noteBindingsOf,
          activated: bookOf(database).activatedKeys,
          activateUpTo: activateOn(database),
          federation: Federation.robosats,
          clock: () => now,
          readDeadline: const Duration(seconds: 5),
          newTradeWait: const Duration(seconds: 3),
          passDeadline: const Duration(milliseconds: 300),
        );
        final notes = bounded();
        final first = Stopwatch()..start();
        await notes.beforeNewTrade(network);
        expect(first.elapsed, lessThan(const Duration(seconds: 2)));
        expect(await notes.readingEnded(network), isFalse);
        final second = Stopwatch()..start();
        await notes.beforeNewTrade(network);
        expect(second.elapsed, lessThan(const Duration(milliseconds: 200)));
        expect(noteKeys.asked, 1);
        // Past the freshness of ten minutes, a new pass starts.
        noteKeys.answer = null;
        now = at.add(const Duration(minutes: 11));
        await readOnce(notes);
        expect(noteKeys.asked, 2);
        expect(relaysPlayed.reads, hasLength(6));
        expect(wordsNotePassDeadline, const Duration(minutes: 7, seconds: 36));
      },
    );
  });

  test(
    'a write whose vault answers past its deadline publishes and records nothing, and the next write goes alone',
    () async {
      await activate(database, 0);
      await bind(database, internal(0), 0, 0);
      WordsNoteSync bounded() => WordsNoteSync(
        relays: relaysPlayed,
        compute: compute,
        keys: noteKeys,
        notes: WordsNoteRepositoryImpl(database),
        bindings: recordsOf(database).noteBindingsOf,
        activated: bookOf(database).activatedKeys,
        activateUpTo: activateOn(database),
        federation: Federation.robosats,
        clock: () => now,
        readDeadline: const Duration(seconds: 5),
        newTradeWait: const Duration(seconds: 3),
        passDeadline: const Duration(milliseconds: 300),
      );
      final notes = bounded();
      await readOnce(notes);
      // The reading has its keys at once; the write's come 900 ms later, past its deadline of 300 ms.
      noteKeys.answer = () async {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        return Ok(keysOfWords());
      };
      final output = await captureKeyOutput(() async {
        notes.keyActivated(network);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      });
      expect(
        output,
        contains('P2P words note: write past its deadline, ended'),
      );
      expect(relaysPlayed.published, isEmpty);
      expect(relaysPlayed.asked, isEmpty);
      expect(compute.wordsComposed, 0);
      expect((await standingOn(database)).depositedAt, isNull);
      // A write whose note is composed past its deadline (a slow isolate) does not publish it either: the flag is read again right before the publication.
      noteKeys.answer = null;
      compute.holdWordsCompose = Future<void>.delayed(
        const Duration(milliseconds: 900),
      );
      notes.keyActivated(network);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(compute.wordsComposed, 1);
      expect(relaysPlayed.asked, isEmpty);
      expect((await standingOn(database)).depositedAt, isNull);
      // The next write publishes alone: one note per relay.
      compute.holdWordsCompose = null;
      notes.keyActivated(network);
      await settle(notes);
      expect(relaysPlayed.published, hasLength(relays.length));
      expect((await standingOn(database)).depositedAt, now);
    },
  );

  test(
    'a binding to a coordinator a later list no longer has is written with the identity it recorded',
    () async {
      await activate(database, 0);
      final retired = CoordinatorIdentity(
        network: network,
        alias: 'retired',
        onion: 'http://${'r' * 56}.onion',
        nodeKeys: ['02${'aa' * 32}'],
        nostrKey: 'bb' * 32,
      );
      await bind(database, internal(0), 3, 0, identity: retired);
      final notes = sync();
      notes.opened(network);
      await settle(notes);
      final note = published().last;
      expect(note.links.single.robot, 3);
      expect(note.coordinators.values.single.alias, 'retired');
    },
  );

  group('the wait of a new trade', () {
    test('both notes are awaited at once, within one limit in all', () async {
      final limit = const Duration(milliseconds: 600);
      final wait =
          notesBeforeNewTrade(
            recovery: (_) => Completer<void>().future,
            words: (_) => Completer<void>().future,
            limit: limit,
          ) ??
          (throw StateError('no wait'));
      final waited = Stopwatch()..start();
      await wait(_key);
      expect(waited.elapsed, greaterThanOrEqualTo(limit));
      expect(waited.elapsed, lessThan(limit * 1.8));
      expect(newTradeNoteWait, const Duration(seconds: 40));
      expect(notesBeforeNewTrade(recovery: null, words: null), isNull);
    });

    test(
      'a reading that reached a majority lets the trade go without the relays left',
      () async {
        final slow = Completer<NostrRelayRead>();
        relaysPlayed.answers[relays[5]] = (_, _) => slow.future;
        final notes = sync(newTradeWait: const Duration(seconds: 3));
        final waited = Stopwatch()..start();
        await notes.beforeNewTrade(network);
        expect(waited.elapsed, lessThan(const Duration(seconds: 1)));
        slow.complete(NostrRelayRead.none('timedOut'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      },
    );
  });

  test(
    'the log holds counts and fixed words only: never N, W, V, a handle, a hash, an alias, a robot or an x reference',
    () async {
      await activate(database, 0);
      await bind(database, internal(2), 418273645, 0, open: true);
      await bind(database, external, 523918274, 1);
      holdNote(
        WordsNoteContent(
          index: 2,
          coordinators: [tagOf(3)],
          links: [WordsNoteLink.internal(1, 619283746, tagOf(3))],
        ),
        at,
        relays,
      );
      final output = await captureKeyOutput(() async {
        final notes = sync();
        notes.opened(network);
        await settle(notes);
        notes.tradeConfirmed(
          _recordOf(RobotSlot(network, internal(2), 418273645)),
        );
        await settle(notes);
      });
      expect(
        output,
        contains('P2P words note read: full, 6 of 6 relays answered'),
      );
      expect(
        output,
        contains('P2P words note written (opening, never written): tier 4096'),
      );
      expect(output, contains('P2P words note written (trade): tier 4096'));
      expect(output, contains('2 keys activated'));
      final forbidden = <String>[
        noteKeyHex,
        wrapPublic,
        recipientPublic,
        for (final coordinator in [0, 1, 3]) ...[
          tagOf(coordinator).hash,
          tagOf(coordinator).handle,
          tagOf(coordinator).alias,
        ],
        'x1df8c2da915a1a13',
        '1df8c2da915a1a13',
        external.hex,
        internal(2).hex,
        '418273645',
        '523918274',
        '619283746',
      ];
      for (final text in forbidden) {
        expect(output.contains(text), isFalse, reason: 'a forbidden value');
      }
    },
  );
}

/// How many times the output holds each log line: the logger prints each line it writes, in debug mode, and both reach the capture.
int _copies(String output) {
  final copies = RegExp(
    'P2P words note read: (full|since), ',
  ).allMatches(output).length;
  expect(copies, greaterThan(0));
  return copies;
}

/// A trade record of [robot], as the coordinator's confirmation hands it to the notes.
TradeRecord _recordOf(RobotSlot robot) => TradeRecord(
  robot: robot,
  coordinatorAlias: 'temple',
  coordinatorOnion: 'http://temple.onion',
  orderId: 1,
  role: TradeRole.buyer,
  origin: TradeOrigin.takenHere,
  takenAt: DateTime.utc(2026, 12, 1),
  confirmedAt: DateTime.utc(2026, 12, 1),
  closedAt: null,
);

/// A key of mainnet for the wait of a new trade.
final NetworkGarageKey _key = NetworkGarageKey(
  RobosatsNetwork.mainnet,
  switch (GarageKey.parse(abandonMainnet0)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  },
  index: 0,
);

/// The keys of the note of the test words, derived again at each call as the app's reader does, or refused as for a wallet with a passphrase.
final class _NoteKeys implements WordsNoteKeySource {
  final WordsNoteKeys Function() _derive;
  bool refused = false;
  int asked = 0;

  /// When set, answers in place of the derivation: a vault that never answers, say.
  Future<Result<WordsNoteKeys, P2pFailure>> Function()? answer;

  _NoteKeys(this._derive);

  @override
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(
    RobosatsNetwork network,
  ) async {
    asked++;
    if (answer case final given?) return given();
    if (refused) return const Err(GarageKeyPassphraseFailure());
    return Ok(_derive());
  }
}
