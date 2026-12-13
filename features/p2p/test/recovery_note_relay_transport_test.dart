import 'dart:typed_data';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bull_tor/tor.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:p2p/src/data/tor_coordinator_transport.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/held_handshake.dart';
import 'support/nip01_relay.dart';

/// The relay calls of the recovery note (#81) on a Tor session of their own, against a relay played on the loopback by `dart:io`: a read with one `REQ` per filter, its bounds (events, messages, bytes, time), its `CLOSE`, and a publication; each call on a session opened for it and closed after it.
void main() {
  late List<TorSession> opened;
  late List<TorSession> closed;
  final relays = <_NoteRelay>[];
  final nip01Relays = <Nip01Relay>[];
  final transports = <TorCoordinatorTransport>[];

  setUp(() {
    opened = [];
    closed = [];
  });

  tearDown(() async {
    for (final transport in transports) {
      await transport.closeSessions();
    }
    transports.clear();
    for (final relay in relays) {
      await relay.close();
    }
    relays.clear();
    for (final relay in nip01Relays) {
      await relay.close();
    }
    nip01Relays.clear();
  });

  Future<TorSession> openSession() async {
    late final TorSession session;
    session = TorSession(
      TorProxyEndpoint(host: '127.0.0.1', port: 9000 + opened.length),
      TorTransport.direct,
      () async => closed.add(session),
    );
    opened.add(session);
    return session;
  }

  TorCoordinatorTransport transport({
    Duration readDeadline = const Duration(seconds: 3),
    Duration deadline = const Duration(seconds: 3),
    int? ownPlaces,
    HttpClient Function()? client,
  }) {
    final transport = TorCoordinatorTransport.withSeams(
      openSession: openSession,
      createHttpClient: (_) => client?.call() ?? HttpClient(),
      deadline: deadline,
      attemptTimeout: const Duration(seconds: 2),
      acceptsHost: (host) => host == '127.0.0.1',
      readDeadline: readDeadline,
      ownPlaces: ownPlaces,
    );
    transports.add(transport);
    return transport;
  }

  Future<_NoteRelay> relay(_Behaviour behaviour) async {
    final relay = await _NoteRelay.start(behaviour);
    relays.add(relay);
    return relay;
  }

  final key = switch (GarageKey.fromBytes(
    Uint8List.fromList(List.filled(32, 7)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final filters = GarageRecoveryNote.filters(key);
  final note = switch (GarageRecoveryNote.compose(
    key,
    accountIndex: 3,
    now: DateTime.utc(2026, 11, 27),
    random: Random(1),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final event = (jsonDecode(note.relayMessages.single) as List<Object?>)[1];

  test(
    'a read sends one REQ per filter under the official client\'s ids, keeps the events of its subscriptions until each EOSE, sends a CLOSE for each, and closes its own session',
    () async {
      final fake = await relay(_Behaviour.answer)
        ..events = [event];
      final read = await transport().readOnOwnSession(fake.url, filters);
      expect(read.complete, isTrue);
      expect(read.events, [jsonEncode(event), jsonEncode(event)]);
      final requests = [
        for (final text in fake.received)
          if ((jsonDecode(text) as List<Object?>)[0] == 'REQ')
            jsonDecode(text) as List<Object?>,
      ];
      expect(requests, hasLength(2));
      expect(
        [for (final request in requests) jsonEncode(request[2])],
        [for (final filter in filters) filter.toJson()],
      );
      final ids = {for (final request in requests) request[1] as String};
      expect(ids, hasLength(2));
      expect(ids.every((id) => id.startsWith('accountRecovery_')), isTrue);
      await fake.closed.future.timeout(const Duration(seconds: 2));
      expect({
        for (final text in fake.received)
          if ((jsonDecode(text) as List<Object?>)[0] == 'CLOSE')
            (jsonDecode(text) as List<Object?>)[1],
      }, ids);
      await _until(() => closed.length == opened.length);
      expect(opened, hasLength(1));
    },
  );

  test('every call opens a session of its own, never shared', () async {
    final fake = await relay(_Behaviour.answer);
    final calls = transport();
    await calls.readOnOwnSession(fake.url, filters);
    await calls.readOnOwnSession(fake.url, filters);
    await calls.publishOnOwnSession(fake.url, note);
    expect(opened, hasLength(3));
    await _until(() => closed.length == 3);
    expect(calls.ownSessionsForTesting, (inUse: 0, waiting: 0, open: 0));
  });

  test(
    'a publication on its own session sends the event and awaits its OK',
    () async {
      final fake = await relay(_Behaviour.answer);
      expect(
        await transport().publishOnOwnSession(fake.url, note),
        isA<NostrRelayAccepted>(),
      );
      expect(fake.received, note.relayMessages);
    },
  );

  test(
    'a relay that never ends its subscriptions gives what it sent, incomplete, by the deadline',
    () async {
      final fake = await relay(_Behaviour.noEose)
        ..events = [event];
      final waited = Stopwatch()..start();
      final read = await transport(
        readDeadline: const Duration(milliseconds: 500),
      ).readOnOwnSession(fake.url, filters);
      expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
      expect(read.complete, isFalse);
      expect(read.events, isNotEmpty);
    },
  );

  test(
    'a relay that sends without end is cut at the bound of events',
    () async {
      final fake = await relay(_Behaviour.flood)
        ..events = [event];
      final read = await transport(
        readDeadline: const Duration(seconds: 20),
      ).readOnOwnSession(fake.url, filters);
      expect(read.complete, isFalse);
      expect(read.events.length, lessThanOrEqualTo(maxRelayReadEvents));
    },
  );

  test(
    'the bound of events, for a filter read in one page: 999 then the end, whole; exactly 1,000 then the end, whole; 1,001, cut at 1,000, incomplete (#310)',
    () async {
      const plain = [_PlainFilter()];
      for (final (count, complete, kept) in [
        (maxRelayReadEvents - 1, true, maxRelayReadEvents - 1),
        (maxRelayReadEvents, true, maxRelayReadEvents),
        (maxRelayReadEvents + 1, false, maxRelayReadEvents),
      ]) {
        final fake = await relay(_Behaviour.answer)
          ..events = List.filled(count, event);
        final read = await transport().readOnOwnSession(fake.url, plain);
        expect(read.complete, complete, reason: '$count events');
        expect(read.events, hasLength(kept), reason: '$count events');
        expect(
          read.label,
          complete ? 'answered' : 'tooManyEvents',
          reason: '$count events',
        );
      }
    },
  );

  group('the recovery note under a flood, read page after page (#310)', () {
    final identity = key.recoveryNostrKeyPair.publicKeyHex;
    final noteEvent = event as Map<String, Object?>;
    final noteAt = noteEvent['created_at'] as int;
    final noteReading = GarageRecoveryNote.latestNote(key, [jsonEncode(event)]);

    /// A relay of the reference holding [newer] events addressed to the identity dated after the note, one second apart, the note, and [older] such events dated before it.
    Future<Nip01Relay> flooded({
      required int newer,
      required int older,
      List<String>? throwawayKeys,
    }) async {
      final fake = await Nip01Relay.start();
      nip01Relays.add(fake);
      String? keyOf(int n) => throwawayKeys == null
          ? null
          : throwawayKeys[n % throwawayKeys.length];
      fake.stored.addAll([
        for (var n = 0; n < newer; n++)
          floodEvent(identity, n, noteAt + 1 + n, pubkey: keyOf(n)),
        noteEvent,
        for (var n = 0; n < older; n++)
          floodEvent(
            identity,
            newer + n,
            noteAt - 1 - n,
            pubkey: keyOf(newer + n),
          ),
      ]);
      return fake;
    }

    test(
      'a note under 900 newer events, the oldest of all: past the relay\'s 500 the next page asks `until`, the whole answer is read and it is whole',
      () async {
        expect(noteReading?.accountIndex, 3);
        final fake = await flooded(newer: 900, older: 0);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(read.complete, isTrue);
        expect(read.label, 'answered');
        expect(read.events, hasLength(901));
        expect(read.events.toSet(), hasLength(901));
        expect(GarageRecoveryNote.latestNote(key, read.events), noteReading);
        final requests = fake.requests;
        // The first request of each identity is the reference's, byte for byte; the next page adds `until` only.
        expect(
          [for (final request in requests.take(2)) jsonEncode(request)],
          [for (final filter in filters) filter.toJson()],
        );
        expect(requests, hasLength(3));
        expect(requests.last.keys, unorderedEquals(['kinds', '#p', 'until']));
        expect(requests.last['#p'], [identity]);
        expect(requests.last['until'], noteAt + 401);
        // The first page's subscription is closed before the next is asked, under an id of its own.
        final ids = [
          for (final text in fake.received)
            if (jsonDecode(text) case ['REQ', final String id, _]) id,
        ];
        expect(ids.toSet(), hasLength(3));
        expect(ids.every((id) => id.startsWith('accountRecovery_')), isTrue);
        final closedFirst = fake.received.indexWhere(
          (text) => switch (jsonDecode(text)) {
            ['CLOSE', final id] when id == ids.first => true,
            _ => false,
          },
        );
        final askedNext = fake.received.indexWhere(
          (text) => switch (jsonDecode(text)) {
            ['REQ', final id, _] when id == ids.last => true,
            _ => false,
          },
        );
        expect(closedFirst, isNonNegative);
        expect(closedFirst, lessThan(askedNext));
      },
    );

    test(
      'a note in the middle of 1,200 events addressed to the identity: the pages reach it, and the read, cut at 1,000 events, is never whole',
      () async {
        final fake = await flooded(newer: 600, older: 599);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(read.complete, isFalse);
        expect(read.label, 'tooManyEvents');
        expect(read.events, hasLength(maxRelayReadEvents));
        expect(GarageRecoveryNote.latestNote(key, read.events), noteReading);
      },
    );

    test(
      'a note in the middle of 1,200 events of throwaway keys, as a third party really sends them: reached, and every event before it costs a key agreement to drop (#310, review)',
      () async {
        // Keys of curve points from the package's public surface: the recovery identities of made-up Garage Keys.
        final keys = [
          for (var i = 0; i < 64; i++)
            switch (GarageKey.fromBytes(
              Uint8List.fromList(List.filled(32, 100 + i)),
            )) {
              Ok(:final value) => value.recoveryNostrKeyPair.publicKeyHex,
              Err(:final failure) => throw StateError('$failure'),
            },
        ];
        final fake = await flooded(newer: 600, older: 599, throwawayKeys: keys);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(read.complete, isFalse);
        expect(read.events, hasLength(maxRelayReadEvents));
        final unwrapping = Stopwatch()..start();
        expect(GarageRecoveryNote.latestNote(key, read.events), noteReading);
        // The cost a phone pays several times over, with six relays at once, against the 40 seconds a new trade waits: printed on failure only.
        printOnFailure('1,000 events unwrapped in ${unwrapping.elapsed}');
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'events dated in groups of 250 per second, 800 of them newer than the note: what a page gives again no longer counts against the bound, the note is reached and the read is whole (#310, review)',
      () async {
        final fake = await Nip01Relay.start();
        nip01Relays.add(fake);
        fake.stored.addAll([
          for (var n = 0; n < 800; n++)
            floodEvent(identity, n, noteAt + 1 + n ~/ 250),
          noteEvent,
        ]);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(GarageRecoveryNote.latestNote(key, read.events), noteReading);
        expect(read.complete, isTrue);
        expect(read.events, hasLength(801));
      },
    );

    test(
      'the note in the second where the first page is cut: the next page, `until` inclusive, gives it, and the read is whole (#310, review)',
      () async {
        final fake = await Nip01Relay.start();
        nip01Relays.add(fake);
        // 300 events a second after the note, then 250 in the note's second, whose ids come before the note's on a tie: the first page ends inside that second, without the note.
        fake.stored.addAll([
          for (var n = 0; n < 300; n++) floodEvent(identity, n, noteAt + 1),
          for (var n = 300; n < 550; n++) floodEvent(identity, n, noteAt),
          noteEvent,
        ]);
        final read = await transport().readOnOwnSession(fake.url, filters);
        // The note first: an exclusive `until` leaves it out of every page.
        expect(GarageRecoveryNote.latestNote(key, read.events), noteReading);
        expect(read.complete, isTrue);
        expect(read.events, hasLength(551));
        expect(fake.requests.last['until'], noteAt);
      },
    );

    for (final (name, relay) in [
      (
        'reads `until` as exclusive',
        () => Nip01Relay.start(untilExclusive: true),
      ),
      (
        'answers the next page empty',
        () => Nip01Relay.start(emptyAfterFirstPage: true),
      ),
    ]) {
      test(
        'a relay that $name gives back nothing of the first page: the read is incomplete, never whole without the note (#310, review)',
        () async {
          final fake = await relay();
          nip01Relays.add(fake);
          fake.stored.addAll([
            for (var n = 0; n < 300; n++) floodEvent(identity, n, noteAt + 1),
            for (var n = 300; n < 550; n++) floodEvent(identity, n, noteAt),
            noteEvent,
          ]);
          final read = await transport().readOnOwnSession(fake.url, filters);
          expect(read.complete, isFalse);
          expect(read.label, 'pageGap');
        },
      );
    }

    test(
      'a note under 1,200 newer events is out of reach: the read is cut, incomplete, never a whole answer without the note',
      () async {
        final fake = await flooded(newer: 1200, older: 0);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(read.complete, isFalse);
        expect(read.events, hasLength(maxRelayReadEvents));
        expect(GarageRecoveryNote.latestNote(key, read.events), isNull);
      },
    );

    test(
      'a page of 499 events is the relay\'s whole answer; a page of exactly 500 asks the next one',
      () async {
        final below = await flooded(newer: 498, older: 0);
        final whole = await transport().readOnOwnSession(below.url, filters);
        expect(whole.complete, isTrue);
        expect(whole.events, hasLength(499));
        expect(below.requests, hasLength(2));
        final at = await flooded(newer: 499, older: 0);
        final read = await transport().readOnOwnSession(at.url, filters);
        expect(read.complete, isTrue);
        expect(read.events, hasLength(500));
        expect(at.requests, hasLength(3));
        expect(at.requests.last['until'], noteAt);
      },
    );

    test(
      'a page that gives back only what was kept (more than 500 events dated the same second) ends the read, incomplete',
      () async {
        final fake = await Nip01Relay.start();
        nip01Relays.add(fake);
        fake.stored.addAll([
          for (var n = 0; n < 600; n++) floodEvent(identity, n, noteAt + 1),
          noteEvent,
        ]);
        final read = await transport().readOnOwnSession(fake.url, filters);
        expect(read.complete, isFalse);
        expect(read.label, 'pageStuck');
        expect(read.events, hasLength(500));
        expect(fake.requests, hasLength(3));
      },
    );
  });

  test(
    'a relay that cuts the connection gives what it sent, incomplete',
    () async {
      final fake = await relay(_Behaviour.cut)
        ..events = [event];
      final read = await transport().readOnOwnSession(fake.url, filters);
      expect(read.complete, isFalse);
      expect(read.events, [jsonEncode(event)]);
    },
  );

  test('a subscription the relay closes makes the read incomplete', () async {
    final fake = await relay(_Behaviour.closeSubscriptions);
    final read = await transport().readOnOwnSession(fake.url, filters);
    expect(read.complete, isFalse);
    expect(read.label, 'closedByRelay');
    // The prefix of the relay's message, as a fixed word (#81); the label of the log line stays.
    expect(read.closedBecause, NostrRelayRefusalReason.authRequired);
  });

  test(
    'a read may lower the bound of events to what its filter asks (#81): exactly that many, whole; one more, cut; never above the transport\'s own',
    () async {
      final one = [filters.first];
      final whole = await relay(_Behaviour.answer)
        ..events = List.filled(100, event);
      final read = await transport().readOnOwnSession(
        whole.url,
        one,
        maxEvents: 100,
      );
      expect(read.complete, isTrue);
      expect(read.events, hasLength(100));
      final over = await relay(_Behaviour.answer)
        ..events = List.filled(101, event);
      final cut = await transport().readOnOwnSession(
        over.url,
        one,
        maxEvents: 100,
      );
      expect(cut.complete, isFalse);
      expect(cut.label, 'tooManyEvents');
      expect(cut.events, hasLength(100));
      final above = await relay(_Behaviour.answer)
        ..events = List.filled(maxRelayReadEvents + 1, event);
      final clamped = await transport().readOnOwnSession(
        above.url,
        one,
        maxEvents: maxRelayReadEvents * 2,
      );
      expect(clamped.complete, isFalse);
      expect(clamped.events, hasLength(maxRelayReadEvents));
    },
  );

  test(
    'a publication refused says why from the prefix of the relay\'s message, never its text, and its log line stays « refused »',
    () async {
      for (final (message, reason) in [
        (
          'auth-required: we only accept events from registered users',
          NostrRelayRefusalReason.authRequired,
        ),
        (
          'pow: difficulty 8 is less than 20',
          NostrRelayRefusalReason.proofOfWork,
        ),
        ('restricted: not allowed', NostrRelayRefusalReason.restricted),
        ('blocked: no', NostrRelayRefusalReason.other),
      ]) {
        final fake = await relay(_Behaviour.answer)
          ..refusal = message;
        final outcome = await transport().publishOnOwnSession(fake.url, note);
        expect(outcome, NostrRelayRefused(reason), reason: message);
        expect(outcome.label, 'refused');
      }
    },
  );

  test(
    'messages of other subscriptions, notices, binary and over-long messages are ignored',
    () async {
      final fake = await relay(_Behaviour.noisy)
        ..events = [event];
      final read = await transport().readOnOwnSession(fake.url, filters);
      expect(read.complete, isTrue);
      expect(read.events, [jsonEncode(event), jsonEncode(event)]);
    },
  );

  test('a relay past the bound of bytes is cut', () async {
    final fake = await relay(_Behaviour.bigEvents);
    final read = await transport(
      readDeadline: const Duration(seconds: 20),
    ).readOnOwnSession(fake.url, filters);
    expect(read.complete, isFalse);
  });

  test('an address that is not a coordinator relay opens no session', () async {
    final calls = transport();
    for (final url in [
      Uri.parse('wss://127.0.0.1/relay/'),
      Uri.parse('ws://127.0.0.1/other/'),
      Uri.parse('ws://example.com/relay/'),
    ]) {
      expect(
        (await calls.readOnOwnSession(url, filters)).label,
        'failed',
        reason: '$url',
      );
    }
    expect(opened, isEmpty);
  });

  test('no relay listening: unreachable, and the session is closed', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    final read = await transport().readOnOwnSession(
      Uri.parse('ws://127.0.0.1:$port/relay/'),
      filters,
    );
    expect(read.complete, isFalse);
    expect(read.events, isEmpty);
    await _until(() => closed.length == opened.length);
  });

  test(
    'a call beyond the places waits for one, within its own deadline',
    () async {
      final fake = await relay(_Behaviour.noEose);
      final calls = transport(
        readDeadline: const Duration(milliseconds: 600),
        ownPlaces: 1,
      );
      final first = calls.readOnOwnSession(fake.url, filters);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final second = calls.readOnOwnSession(fake.url, filters);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // The second waits for the place the first holds: no second session yet.
      expect(calls.ownSessionsForTesting.inUse, 1);
      expect(calls.ownSessionsForTesting.waiting, 1);
      expect(opened, hasLength(1));
      expect((await first).complete, isFalse);
      expect((await second).complete, isFalse);
      await _until(() => closed.length == opened.length);
      expect(calls.ownSessionsForTesting, (inUse: 0, waiting: 0, open: 0));
    },
  );

  test(
    'the note of the words has places of its own: six of its reads held open, the RoboSats note reads at once, and a seventh of the note of the words waits (#81)',
    () async {
      final held = await relay(_Behaviour.noEose);
      final whole = await relay(_Behaviour.answer)
        ..events = [event];
      final calls = transport(readDeadline: const Duration(seconds: 3));
      final lane = calls.wordsNoteLane;
      final words = [
        for (var i = 0; i < maxWordsNoteRelaySessions; i++)
          lane.readOnOwnSession(held.url, [filters.first], maxEvents: 100),
      ];
      await _until(() => calls.wordsNoteSessionsForTesting.inUse == 6);
      expect(calls.wordsNoteSessionsForTesting, (inUse: 6, waiting: 0));
      // The RoboSats note does not wait for any of them.
      final waited = Stopwatch()..start();
      final recovery = await calls.readOnOwnSession(whole.url, filters);
      expect(recovery.complete, isTrue);
      expect(waited.elapsed, lessThan(const Duration(seconds: 1)));
      // A seventh call of the note of the words waits for its own places only.
      final seventh = lane.readOnOwnSession(held.url, [filters.first]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls.wordsNoteSessionsForTesting, (inUse: 6, waiting: 1));
      expect(calls.ownSessionsForTesting.waiting, 0);
      for (final read in [...words, seventh]) {
        expect((await read).complete, isFalse);
      }
      await _until(() => closed.length == opened.length);
      expect(calls.wordsNoteSessionsForTesting, (inUse: 0, waiting: 0));
      expect(maxWordsNoteRelaySessions, 6);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // The deadline of a call passes at one of two steps of its websocket's handshake, the event loop held there by the client (#327): a moment before the transport checks it once the websocket connected, or between that check and the websocket being watched by the deadline, where only microtasks run. Both give what a deadline passed gives, its usual line in the support log, nothing sent, and never an `Error`.
  for (final at in HandshakeHold.values) {
    test(
      'a read whose deadline passes ${at.name}: timed out, nothing sent, its usual log line, never an Error (#327)',
      () async {
        final fake = await relay(_Behaviour.answer)
          ..events = [event];
        const deadline = Duration(milliseconds: 300);
        final client = HeldHandshakeClient(
          HttpClient(),
          at: at,
          hold: deadline + const Duration(milliseconds: 100),
        );
        final call = await _guarded(
          () => transport(
            readDeadline: deadline,
            client: () => client,
          ).readOnOwnSession(fake.url, filters),
          settled: () => closed.length == opened.length,
        );
        expect(client.held, isTrue);
        expect(call.thrown, isNull);
        expect(call.errors, isEmpty);
        final read = call.outcome ?? fail('no outcome');
        expect(read.label, 'timedOut');
        expect(read.complete, isFalse);
        expect(read.events, isEmpty);
        expect(fake.received, isEmpty);
        expect(call.nostrLines, [contains('P2P Nostr relay read: timedOut')]);
      },
    );

    test(
      'a publication on its own session whose deadline passes ${at.name}: timed out, nothing sent, its usual log line, never an Error (#327)',
      () async {
        final fake = await relay(_Behaviour.answer);
        const deadline = Duration(milliseconds: 300);
        final client = HeldHandshakeClient(
          HttpClient(),
          at: at,
          hold: deadline + const Duration(milliseconds: 100),
        );
        final call = await _guarded(
          () => transport(
            deadline: deadline,
            client: () => client,
          ).publishOnOwnSession(fake.url, note),
          settled: () => closed.length == opened.length,
        );
        expect(client.held, isTrue);
        expect(call.thrown, isNull);
        expect(call.errors, isEmpty);
        expect(call.outcome, isA<NostrRelayTimedOut>());
        expect(fake.received, isEmpty);
        expect(call.nostrLines, [
          contains('P2P Nostr note publication: timedOut'),
        ]);
      },
    );
  }

  test(
    'the suffix of a subscription id: the reference\'s lengths, from 1 to 11 characters, and its alphabet, the last character never 0, drawn anew at every call (#311)',
    () {
      const weights = TorCoordinatorTransport.subscriptionSuffixLengths;
      const total = TorCoordinatorTransport.subscriptionSuffixDraws;
      const alphabet = TorCoordinatorTransport.subscriptionSuffixAlphabet;
      expect(weights.fold<int>(0, (sum, weight) => sum + weight), total);
      expect(alphabet.split('').toSet(), hasLength(36));
      const draws = 200000;
      final lengths = List.filled(weights.length + 1, 0);
      final characters = <String, int>{};
      final lasts = <String, int>{};
      final seen = <String>{};
      var characterCount = 0;
      var sameAsLast = 0;
      String? last;
      for (var i = 0; i < draws; i++) {
        final suffix = TorCoordinatorTransport.subscriptionSuffixForTesting();
        expect(suffix, matches(RegExp(r'^[0-9a-z]{1,11}$')));
        lengths[suffix.length]++;
        for (final character
            in suffix.substring(0, suffix.length - 1).split('')) {
          characters[character] = (characters[character] ?? 0) + 1;
          characterCount++;
        }
        final end = suffix.substring(suffix.length - 1);
        lasts[end] = (lasts[end] ?? 0) + 1;
        seen.add(suffix);
        if (suffix == last) sameAsLast++;
        last = suffix;
      }
      // Each length as often as in the reference, within five standard deviations.
      for (var length = 1; length <= weights.length; length++) {
        final share = weights[length - 1] / total;
        final expected = draws * share;
        final deviation = sqrt(draws * share * (1 - share));
        expect(
          (lengths[length] - expected).abs(),
          lessThanOrEqualTo(5 * deviation + 1),
          reason: 'length $length: ${lengths[length]}, about $expected',
        );
      }
      // The common lengths are all drawn: no fixed length any more.
      for (final length in [3, 4, 5, 6, 7, 8]) {
        expect(lengths[length], greaterThan(0), reason: 'length $length');
      }
      // Before the last, every character of the alphabet, as often as the others.
      expect(characters.keys.toSet(), alphabet.split('').toSet());
      final each = characterCount / 36;
      for (final MapEntry(key: character, value: count) in characters.entries) {
        expect(
          (count - each).abs(),
          lessThanOrEqualTo(5 * sqrt(each)),
          reason: character,
        );
      }
      // The last, never `0`, as the reference's shortest digits never end with it; the 35 others as often as each other.
      expect(lasts['0'], isNull);
      expect(lasts.keys.toSet(), alphabet.substring(1).split('').toSet());
      final eachLast = draws / 35;
      for (final MapEntry(key: character, value: count) in lasts.entries) {
        expect(
          (count - eachLast).abs(),
          lessThanOrEqualTo(5 * sqrt(eachLast)),
          reason: 'last $character',
        );
      }
      // Nothing stable from one call to the next.
      expect(seen.length, greaterThan(draws * 0.99));
      expect(sameAsLast, lessThan(10));
    },
  );
}

/// [call] run in a zone of its own: what it gave or threw, the errors that reached the zone, and the lines of the support log on Nostr, once [settled] holds (its session closed) and a moment more has passed for a late error.
Future<
  ({T? outcome, Object? thrown, List<Object> errors, List<String> nostrLines})
>
_guarded<T>(
  Future<T> Function() call, {
  required bool Function() settled,
}) async {
  final errors = <Object>[];
  final lines = <String>[];
  final print = debugPrint;
  debugPrint = (String? line, {int? wrapWidth}) {
    if (line != null) lines.add(line);
  };
  T? outcome;
  Object? thrown;
  try {
    await runZonedGuarded(() async {
      try {
        outcome = await call();
      } on Object catch (error) {
        thrown = error;
      }
      await _until(settled);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }, (error, _) => errors.add(error));
  } finally {
    debugPrint = print;
  }
  return (
    outcome: outcome,
    thrown: thrown,
    errors: errors,
    nostrLines: [
      for (final line in lines)
        if (line.contains('P2P Nostr')) line,
    ],
  );
}

Future<void> _until(bool Function() done) async {
  final waited = Stopwatch()..start();
  while (!done() && waited.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// A filter read in one page, as the note of the words' is: what the transport's own bound of events does, apart from the pages of the recovery note (#310).
final class _PlainFilter implements NostrRelayFilter {
  const _PlainFilter();

  @override
  String toJson() => '{"kinds":[1059]}';

  @override
  String get subscriptionLabel => 'plain';
}

enum _Behaviour {
  answer,
  noEose,
  flood,
  cut,
  closeSubscriptions,
  noisy,
  bigEvents,
}

/// A relay on the loopback: it answers each `REQ` as [_behaviour] says, with [events] for each subscription, and an `OK` to each event published.
final class _NoteRelay {
  final HttpServer _server;
  final _Behaviour _behaviour;
  final List<String> received = [];
  final Completer<void> closed = Completer<void>();
  List<Object?> events = [];

  /// When set, every event published is refused with this message.
  String? refusal;

  _NoteRelay._(this._server, this._behaviour) {
    _server.listen(_serve);
  }

  static Future<_NoteRelay> start(_Behaviour behaviour) async => _NoteRelay._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    behaviour,
  );

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/relay/');

  Future<void> _serve(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    var flooding = false;
    socket.listen(
      (Object? frame) {
        final text = frame as String;
        received.add(text);
        final message = jsonDecode(text) as List<Object?>;
        switch (message[0]) {
          case 'EVENT':
            final id = (message[1] as Map<String, Object?>)['id'];
            socket.add(jsonEncode(['OK', id, refusal == null, refusal ?? '']));
          case 'REQ':
            final id = message[1] as String;
            void send(Object? event) =>
                socket.add(jsonEncode(['EVENT', id, event]));
            switch (_behaviour) {
              case _Behaviour.answer:
                events.forEach(send);
                socket.add(jsonEncode(['EOSE', id]));
              case _Behaviour.noEose:
                events.forEach(send);
              case _Behaviour.flood:
                if (flooding) return;
                flooding = true;
                Future<void> flood() async {
                  for (var i = 0; i < 5000; i++) {
                    if (socket.readyState != WebSocket.open) return;
                    send({...events.first as Map<String, Object?>, 'n': i});
                    if (i % 100 == 0) await Future<void>.delayed(Duration.zero);
                  }
                }
                unawaited(flood());
              case _Behaviour.cut:
                if (flooding) return;
                flooding = true;
                send(events.first);
                unawaited(socket.close());
              case _Behaviour.closeSubscriptions:
                socket.add(jsonEncode(['CLOSED', id, 'auth-required: no']));
              case _Behaviour.noisy:
                socket
                  ..add(jsonEncode(['NOTICE', 'hello']))
                  ..add(jsonEncode(['EVENT', 'other_1', events.first]))
                  ..add([1, 2, 3])
                  ..add('not json')
                  ..add(
                    jsonEncode([
                      'EVENT',
                      id,
                      {'content': 'x' * (maxRelayReadFrameLength + 1)},
                    ]),
                  );
                events.forEach(send);
                socket.add(jsonEncode(['EOSE', id]));
              case _Behaviour.bigEvents:
                if (flooding) return;
                flooding = true;
                Future<void> big() async {
                  for (var i = 0; i < 400; i++) {
                    if (socket.readyState != WebSocket.open) return;
                    send({'content': 'y' * 60000, 'n': i});
                    await Future<void>.delayed(Duration.zero);
                  }
                }
                unawaited(big());
            }
        }
      },
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
    );
  }

  Future<void> close() => _server.close(force: true);
}
