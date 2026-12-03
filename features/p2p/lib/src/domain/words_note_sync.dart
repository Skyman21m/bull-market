import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:bull_logger/bull_logger.dart';
import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        Federation,
        NostrRelayAccepted,
        NostrRelayFilter,
        NostrRelayOutcome,
        NostrRelayRefusalReason,
        NostrRelayRefused,
        OwnSessionNostrRelayTransport,
        RobosatsNetwork,
        WordsNote,
        WordsNoteContent,
        WordsNoteCoordinator,
        WordsNoteKeys,
        WordsNoteLayout,
        WordsNoteLink,
        WordsNoteReading,
        nostrRelaysOfNetwork;

import 'garage_key_fingerprint.dart';
import 'garage_keyring.dart';
import 'garage_note_compute_port.dart';
import 'network_garage_key.dart';
import 'p2p_failure.dart';
import 'p2p_tor_state.dart';
import 'recovery_note_sync.dart'
    show newTradeNoteWait, noteReadDeadline, noteReadFreshness, noteTorWait;
import 'repositories/trade_record_repository.dart' show NoteBinding;
import 'repositories/words_note_repository.dart';
import 'trade_record.dart';
import 'words_note_key_source.dart';

/// The `limit` of a read of the note of the words, and the most events one relay's answer may hold (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a read asks »): a hundred wraps of the last tier, 5.5 MB, stay under the transport's 8 MiB. A relay that sends more than it was asked counts as one that did not answer, and its events are not read (security review of #335, R1: each event of W with a false signature costs its verification).
const wordsNoteReadLimit = 100;

/// How often a full reading, without `since`, is made at the latest: the rhythm of the writes, so that a note a shorter reading missed comes back with its writer's next write (§ 4).
const wordsNoteFullReadEvery = Duration(days: 7);

/// What a reading with `since` reaches before T, the time of the last reading that reached a majority: the two days a wrap is dated back at most (`NostrGiftWrap.maxBackdating` of the package), and one day for clocks that are wrong (§ 4).
const wordsNoteSinceMargin = Duration(days: 3);

/// How old the last write accepted by a majority may be before the opening of the P2P tab writes the note again with nothing changed (decided on 2026-12-01, carried into #309): with a write every seven days at most, the note lives at least 19 days after the app was last opened, on relays that erase what is older than 28 days.
const wordsNoteRewriteAfter = Duration(days: 7);

/// The longest the events of one relay are read, in an isolate killed past it, within what is left of the reading's own deadline ([noteReadDeadline]): a relay that takes longer counts as one that did not answer. A hundred events of W with true ids and false signatures, the most a relay can send here, took 1.2 seconds to refuse in the `bull-tools` container (a thousand, 11.6 seconds) (`words_note_sync_test.dart`, « a relay that sends events of W with false signatures »); twenty seconds keeps a slow phone well inside.
const wordsNoteRelayReadLimit = Duration(seconds: 20);

/// The longest one pass of the synchronisation, a reading or a write, may take in all (security review, R4): the wait for Tor ([noteTorWait]), a reading of the relays ([noteReadDeadline]), and a minute more for the vault (the keys derived again) and the keys a reading activates (at most [maxKeysActivatedAtOnce] derivations). A pass still running then is ended as one that reached no majority, or wrote nothing: a vault or a store that never answers then holds back no new trade beyond this once, and the next pass may start (a reading after [noteReadFreshness], as any). A write abandoned so checks its flag after the keys, after its content, after the wait for Tor and before it publishes: when the vault answers late it publishes nothing, records nothing and drops its keys, and the next write of the network goes alone. A reading whose deadline passes while it activates keys, its relays already read, still records what it read (T when a majority answered, the keys up to the number read): that is true, and nothing more goes to a relay, since the write waiting for that reading saw it ended without a majority.
final wordsNotePassDeadline =
    noteTorWait + noteReadDeadline + const Duration(minutes: 1);

/// Keeps the note of the words on the coordinators' relays (#81, design note `docs/design/garage-key-from-the-words.md` § 4): one note per wallet and network, under the keys N, W and V drawn from the words, that says the last internal Garage Key and, for every robot of the wallet's keys, the coordinator its binding recorded and whether its trade is in progress.
///
/// - **Read** once per network and run of the app at the first showing of the P2P tab ([opened]), again before a new trade or a write when the last reading ended more than [noteReadFreshness] ago, never in a loop: `{"kinds":[1059],"authors":[W],"limit":100}` on every coordinator relay of the network, each on a Tor session of its own ([OwnSessionNostrRelayTransport.readOnOwnSession]), its events read apart in an isolate killed past [wordsNoteRelayReadLimit] ([GarageNoteComputePort.readWordsNotes]). A full reading when the device never read the network in full, when the time kept lies in the future, and once a week ([wordsNoteFullReadEvery]); otherwise `since` = min(T, now) − 3 days ([wordsNoteSinceMargin]), rounded down to the UTC day. The calls go through places of their own on the transport (`TorCoordinatorTransport.wordsNoteLane`), so that they never delay the RoboSats note's. A relay that sends more events than asked (the transport cuts at the 101st, `tooManyEvents`) did not answer, and nothing of it is read. A pass, reading or write, is bounded by [wordsNotePassDeadline].
/// - **A majority**: a reading reaches it once a strict majority of the network's relays gave their whole answer (an `EOSE` within the bounds, no more events than asked) and their events were read in time. A relay that closes the read with `auth-required:` or `restricted:` did not answer, with a log line of its own; no NIP-42 authentication is made (#333).
/// - **What a reading keeps**, whatever the majority, since a valid note is authentic: its links, each with the identity its note gave the handle ([WordsNoteRepository.recordLinks], never deleted), those of the relays that answered first recorded as soon as a strict majority answered, before a new trade waiting for the note goes on, so that their robots are in use for it; the largest key number ([WordsNoteRepository.recordKeyIndex]), the keys up to it activated in the Garage as « New key » activates them, without changing a key the user chose, at most [maxKeysActivatedAtOnce] at a time. A reading that reached a majority then ends a selection by default, key 0 as the first opening of the Garage wrote it (#364, decided on 2026-12-03): moved to the key its note gives when that very key is activated and no trade was started on this device on the network, and a choice from then on, whether it moved or not ([_selectFromNote], one statement); a reading without a majority leaves it as it is. Then what the links do ([_linksRead], `WordsNoteBindings.linksRead`, the second half of step 5), as soon as a majority answered and again at the end of the reading: the robots of this device's keys bound again before any request, and those marked in progress read at their coordinator in the background.
/// - **Written** only after a reading of this run that reached a majority, read again first when it ended more than [noteReadFreshness] ago: after each make and take the coordinator confirmed ([tradeConfirmed]), at each « New internal Garage Key » ([keyActivated]), and at the opening of the P2P tab ([opened]) only when the note has something a restore would lose ([WordsNote.shouldWrite]) and what it holds changed since the last write a majority accepted, or that write is more than [wordsNoteRewriteAfter] old; the first opening of the version that brings the note is such an opening, with no write recorded. It carries every binding of the network ([NoteBinding], open when the device holds the robot's trade record not closed), under the number of its internal key or the `x` reference of an external one, and every link read, open only when a note said so and this device has not itself seen the robot without an active order (a trade record of it closed here, or `closed_seen_at`); the key number is the highest of the keys activated and of the numbers read. On every coordinator relay, each publication on a session of its own; the writes of a network run one after the other.
/// - **The wait of a new trade** ([beforeNewTrade]): the reading of this run, until it reached a majority or ended, within the same [newTradeNoteWait] as the RoboSats note ([notesBeforeNewTrade]), never in addition.
/// - **The keys**: N, W and V are derived again for each reading and each write ([WordsNoteKeySource.keysOf]), held in local variables of that pass only, and handed to the isolate for its work; no field, state or log line holds them. Words that cannot give N (a passphrase, a secret without words, no default wallet, a keystore locked) leave the note absent: nothing is read or written, nothing waits, nothing is shown, and the RoboSats note goes on as before.
/// - Nothing here retries in a tight loop, delays a trade more than [newTradeNoteWait], or makes one fail; nothing reaches the screens but whether a reading runs ([readingUnderway], #345, which the Garage's robot panel reads; [readingRuns], #364, which the Garage reads for its Garage Key card) and the networks whose reading activated keys or moved the selection ([keysChanged], #364), on which the Garage shown reads its keys again.
/// - The log holds counts and fixed words only, at the level the support log keeps (`fine`), so that a real trial can be followed in an export: never a key, W or V, a handle, a hash, an alias, a robot or an `x` reference.
final class WordsNoteSync {
  final OwnSessionNostrRelayTransport _relays;
  final GarageNoteComputePort _compute;
  final WordsNoteKeySource _keys;
  final WordsNoteRepository _notes;

  /// `TradeRecordRepository.noteBindingsOf`: every binding of a network, read only.
  final Future<Result<List<NoteBinding>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _bindings;

  /// `GarageKeyBookRepository.activatedKeys`: the keys of the words activated on a network, by index, with their fingerprints.
  final Future<Result<List<ActivatedGarageKey>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _activated;

  /// `GarageKeyRepository.activateUpTo`: the keys of the words activated up to a number read, without changing the key selected.
  final Future<Result<int, P2pFailure>> Function(
    RobosatsNetwork network,
    int index,
  )
  _activateUpTo;

  /// `WordsNoteBindings.linksRead`: what the links kept do, after each reading; `null` where nothing binds from them.
  final Future<void> Function(RobosatsNetwork network)? _linksRead;

  /// `GarageKeyBookRepository.selectFromNote` (#364): after a reading that reached a majority, a selection by default ended, moved first to the key the note gives (`null` when the reading gave no note) when that key is activated and no trade was started on this device; `true` when it moved. `null` where nothing selects.
  final Future<Result<bool, P2pFailure>> Function(
    RobosatsNetwork network, {
    required int? index,
  })?
  _selectFromNote;

  /// The networks whose reading activated keys of the words or moved the selection (#364), for the Garage shown, which reads its keys again; never a key nor an index.
  final StreamController<RobosatsNetwork> _keysChanged =
      StreamController.broadcast();

  final Federation _federation;
  final DateTime Function() _clock;
  final Stream<P2pTorReport> Function()? _torReports;
  final Duration _readDeadline;
  final Duration _relayReadLimit;
  final Duration _newTradeWait;
  final Duration _torWait;
  final Duration _passDeadline;

  /// The reading of each network in this run of the app.
  final Map<RobosatsNetwork, _Reading> _reads = {};

  /// The last write of each network, which the next one waits for, whatever it gave.
  final Map<RobosatsNetwork, Future<void>> _writes = {};

  /// The networks whose P2P tab was shown in this run of the app.
  final Set<RobosatsNetwork> _opened = {};

  WordsNoteSync({
    required this._relays,
    required this._compute,
    required this._keys,
    required this._notes,
    required this._bindings,
    required this._activated,
    required this._activateUpTo,
    this._linksRead,
    this._selectFromNote,
    required this._federation,
    required this._clock,
    this._torReports,
    Duration? readDeadline,
    this._relayReadLimit = wordsNoteRelayReadLimit,
    this._newTradeWait = newTradeNoteWait,
    this._torWait = noteTorWait,
    Duration? passDeadline,
  }) : _readDeadline = readDeadline ?? noteReadDeadline,
       _passDeadline = passDeadline ?? wordsNotePassDeadline;

  /// The P2P tab of [network] is shown: at the first time in this run, in the background, the note is read, then written when it has something a restore would lose and what it holds changed since the last write accepted, or that write is more than [wordsNoteRewriteAfter] old.
  void opened(RobosatsNetwork network) {
    if (!_opened.add(network)) return;
    _readingOf(network, fresh: false);
    unawaited(_guarded(_write(network, _WriteTrigger.opening)));
  }

  /// The coordinator confirmed the make or the take of [record]: the note of its network is written in the background, once a reading of this run reached a majority, before the bond is paid and without waiting for it.
  void tradeConfirmed(TradeRecord record) =>
      unawaited(_guarded(_write(record.robot.network, _WriteTrigger.trade)));

  /// « New internal Garage Key » activated a key on [network]: the links already kept act for it at once, with no relay read ([_linksRead]), and the note, which carries the highest key, is written in the background, once a reading of this run reached a majority.
  void keyActivated(RobosatsNetwork network) {
    if (_linksRead case final linksRead?) {
      unawaited(_guarded(linksRead(network)));
    }
    unawaited(_guarded(_write(network, _WriteTrigger.newKey)));
  }

  /// Before the robot of a new trade on [network] is reserved: the reading of this run, started when there is none or when the last one ended more than [noteReadFreshness] ago, waited for until it reached a majority or ended, at most [newTradeNoteWait]. It never fails.
  Future<void> beforeNewTrade(RobosatsNetwork network) async {
    final reading = _readingOf(network, fresh: true);
    await reading.tradesGo.future.timeout(_newTradeWait, onTimeout: () {});
  }

  /// The reading of [network] of this run while a new trade would still wait for it: a future that completes, never with an error, once a strict majority of the relays answered in full and their links were recorded, or once the reading ended (its deadline included); `null` when no reading of [network] started in this run, or the last one got that far.
  ///
  /// Read only: it starts no reading and changes nothing. The Garage's robot panel alone reads it (#345, `RobotCoordinatorCubit(noteReading:)`), to say « Reading your robots' backup… » for a robot the device knows nothing of, and bounds its wait by [newTradeNoteWait] itself.
  Future<void>? readingUnderway(RobosatsNetwork network) {
    final reading = _reads[network];
    if (reading == null || reading.tradesGo.isCompleted) return null;
    return reading.tradesGo.future;
  }

  /// The reading of [network] of this run while it runs: a future that completes, never with an error, once the reading ended, what it kept recorded, its deadline included; `null` when no reading of [network] started in this run, or the last one ended (#364).
  ///
  /// Read only: it starts no reading and changes nothing. The Garage alone reads it, to say « Reading your robots' backup… » on the Garage Key card while the key selected is the default of a first opening, until the reading ends.
  Future<void>? readingRuns(RobosatsNetwork network) {
    final reading = _reads[network];
    if (reading == null || reading.isEnded) return null;
    return reading.ended.future.then((_) {});
  }

  /// The network of each reading that activated keys of the words or moved the selection (#364), as soon as it did, before its links act: the Garage shown reads its keys and its selection again, with no navigation. A broadcast stream, never closed, that holds no key nor index; a listener added later hears only the readings after it.
  Stream<RobosatsNetwork> get keysChanged => _keysChanged.stream;

  /// Whether the last reading of [network] in this run reached a majority, once it ended; `null` when none started. For the tests: a new trade goes as soon as a majority answered, before what the reading kept is recorded.
  @visibleForTesting
  Future<bool>? readingEnded(RobosatsNetwork network) =>
      _reads[network]?.ended.future.then((run) => run.majority);

  /// The reading of [network] in this run, started at the first call; with [fresh], one that ended more than [noteReadFreshness] ago is replaced by a new one started now.
  _Reading _readingOf(RobosatsNetwork network, {required bool fresh}) {
    final current = _reads[network];
    final endedAt = current?.endedAt;
    if (current != null &&
        !(fresh &&
            endedAt != null &&
            _clock().difference(endedAt) > noteReadFreshness)) {
      return current;
    }
    final reading = _Reading();
    _reads[network] = reading;
    // Whatever the reading gives or throws, it ends: an Error is reported to the zone, and the reading then reached no majority.
    unawaited(
      _guarded(
        _readThenAct(network, reading).timeout(
          _passDeadline,
          onTimeout: () =>
              log.fine('P2P words note: reading past its deadline, ended'),
        ),
      ).whenComplete(() => reading.end(majority: false, at: _clock())),
    );
    return reading;
  }

  /// The reading of [network], then, when it did not get as far as the links (no note key, Tor not ready, no relay, the book unreadable, past its deadline), the links already kept acting all the same, from the book alone ([_linksRead]): they need no relay, and their reads wait for Tor themselves.
  Future<void> _readThenAct(RobosatsNetwork network, _Reading reading) async {
    if (await _readOnce(network, reading)) return;
    if (_linksRead case final linksRead?) await linksRead(network);
  }

  /// The reading of [network]; `true` once the links it kept acted.
  Future<bool> _readOnce(RobosatsNetwork network, _Reading reading) async {
    final WordsNoteKeys keys;
    switch (await _keys.keysOf(network)) {
      case Ok(:final value):
        keys = value;
      case Err():
        log.fine('P2P words note: no note key, not read');
        return false;
    }
    // A pass ended past its deadline records nothing when it comes back.
    if (reading.isEnded) return false;
    final clock = Stopwatch()..start();
    if (!await _torReady()) {
      log.fine('P2P words note: Tor not ready, not read');
      return false;
    }
    clock.reset();
    final relays = nostrRelaysOfNetwork(_federation, network);
    if (relays.isEmpty) return false;
    final WordsNoteStanding standing;
    switch (await _notes.standingOf(network)) {
      case Ok(:final value):
        standing = value;
      case Err():
        log.fine('P2P words note: storage unreadable, not read');
        return false;
    }
    final startedAt = _clock();
    final full = isFullReading(standing, startedAt);
    final filter = WordsNoteFilter(
      keys.wrapPublicKeyHex,
      since: full ? null : sinceOf(standing.readAt ?? startedAt, startedAt),
    );
    final notes = <WordsNoteReading>[];
    final refusals = <String, int>{};
    var answers = 0;
    var events = 0;
    var settled = false;
    Future<void> readOne(Uri relay) async {
      final read = await _readRelay(relay, filter, keys, clock);
      events += read.events;
      notes.addAll(read.notes);
      for (final MapEntry(key: word, value: count) in read.refusals.entries) {
        refusals.update(word, (n) => n + count, ifAbsent: () => count);
      }
      if (read.silence case final word?) {
        log.fine('P2P words note read: a relay did not answer ($word)');
      }
      if (!read.answered) return;
      answers++;
      if (settled || answers * 2 <= relays.length) return;
      settled = true;
      // A strict majority answered in full: the links read so far are recorded first, and again those of the notes that came while they were written, until none is left, so that a new trade waiting for the note never takes their robots (#81, design note § 4: a robot of a link is in use); then that trade goes on. What the relays still to answer give is kept below.
      var kept = 0;
      while (kept < notes.length) {
        final batch = notes.sublist(kept);
        kept = notes.length;
        await _keepLinks(network, batch);
      }
      reading.letTradesGo();
      // The links kept so far act at once, in the background, without waiting for a slow relay (functional review of PR 342, C5); they act again at the end of the reading, for what the relays left give.
      if (_linksRead case final linksRead?) {
        unawaited(_guarded(linksRead(network)));
      }
    }

    await Future.wait([for (final relay in relays) readOne(relay)]);
    if (reading.isEnded) return false;
    final majority = answers * 2 > relays.length;
    final merged = WordsNote.merge(notes);
    final kept = await _keep(network, notes, merged);
    // A selection by default ends at the first reading that reached a majority, moved first to the key the note gives (#364): after the keys are activated, before the links act; a reading without a majority leaves it for the next one.
    var moved = false;
    if (majority) {
      if (_selectFromNote case final select?) {
        switch (await select(network, index: kept.keyIndex)) {
          case Ok(:final value):
            moved = value;
          case Err():
            log.fine('P2P words note: selection not written');
        }
      }
    }
    if (kept.activated > 0 || moved) _keysChanged.add(network);
    // What the links kept do, whatever the majority (a valid note is authentic): bindings written again before any request, robots marked in progress read in the background, never awaited beyond the writes of the book.
    if (_linksRead case final linksRead?) await linksRead(network);
    if (majority) {
      if (await _notes.recordReading(network, at: startedAt, full: full)
          case Err()) {
        log.fine('P2P words note: reading not recorded');
      }
    }
    log.fine(
      'P2P words note read: ${full ? 'full' : 'since'}, '
      '$answers of ${relays.length} relays answered, $events events, '
      '${notes.length} valid notes, refused ${_counts(refusals)}, '
      'key number ${kept.keyIndex ?? 'none'}, ${kept.activated} keys activated, '
      '${kept.links} links read'
      '${moved ? ', key of the note selected' : ''}'
      '${majority ? '' : ', no majority'}',
    );
    reading.end(majority: majority, at: _clock());
    return true;
  }

  /// The links of the valid [notes], each with the identity its own note gave the handle, recorded; a link recorded already is kept.
  Future<void> _keepLinks(
    RobosatsNetwork network,
    List<WordsNoteReading> notes,
  ) async {
    final links = [
      for (final note in notes)
        for (final link in note.links)
          WordsNoteLinkRead(link, note.coordinators[link.handle]),
    ];
    if (links.isEmpty) return;
    if (await _notes.recordLinks(network, links) case Err()) {
      log.fine('P2P words note: links not recorded');
    }
  }

  /// What the valid [notes] of a reading give, kept whatever the majority since each is authentic: their links, each with the identity its own note gave the handle, and the largest key number, the keys up to it activated.
  Future<({int? keyIndex, int links, int activated})> _keep(
    RobosatsNetwork network,
    List<WordsNoteReading> notes,
    WordsNoteReading? merged,
  ) async {
    await _keepLinks(network, notes);
    if (merged == null) return (keyIndex: null, links: 0, activated: 0);
    if (await _notes.recordKeyIndex(network, merged.index) case Err()) {
      log.fine('P2P words note: key number not recorded');
    }
    var activated = 0;
    if (merged.index > 0) {
      final before = switch (await _activated(network)) {
        Ok(value: [..., final last]) => last.index,
        Ok() => -1,
        Err() => null,
      };
      switch (await _activateUpTo(network, merged.index)) {
        case Ok(:final value) when before != null && value > before:
          activated = value - before;
        case Ok():
          break;
        case Err():
          log.fine('P2P words note: keys not activated');
      }
    }
    return (
      keyIndex: merged.index,
      links: merged.links.length,
      activated: activated,
    );
  }

  /// One relay's reading: the valid notes its events hold, the refusals by check, and whether it gave its whole answer within the bounds and its events were read in time; the word of why it did not, when it did not. A failure of this relay's reading, whatever it is, makes it a relay that did not answer and leaves the others; an [Error] is reported to the zone.
  Future<_RelayRead> _readRelay(
    Uri relay,
    WordsNoteFilter filter,
    WordsNoteKeys keys,
    Stopwatch clock,
  ) async {
    try {
      final read = await _relays.readOnOwnSession(relay, [
        filter,
      ], maxEvents: wordsNoteReadLimit);
      final count = read.events.length;
      // More than the filter asked (the transport cuts the read at the 101st event and says so, or a transport that did not cut): nothing of this relay is read, and it did not answer.
      if (read.label == 'tooManyEvents' || count > wordsNoteReadLimit) {
        return _RelayRead.silent('tooManyEvents', events: count);
      }
      final silence = read.complete
          ? null
          : switch (read.closedBecause) {
              NostrRelayRefusalReason.authRequired => 'authRequired',
              NostrRelayRefusalReason.restricted => 'restricted',
              _ => read.label,
            };
      if (count == 0) {
        return _RelayRead(
          notes: const [],
          refusals: const {},
          events: 0,
          answered: read.complete,
          silence: silence,
        );
      }
      final left = _readDeadline - clock.elapsed;
      final limit = left < _relayReadLimit ? left : _relayReadLimit;
      if (limit <= Duration.zero) {
        return _RelayRead.silent('tooSlow', events: count);
      }
      return switch (await _compute.readWordsNotes(
        keys,
        read.events,
        limit: limit,
      )) {
        Ok(:final value) => _RelayRead(
          notes: value.notes,
          refusals: value.refusals,
          events: count,
          answered: read.complete,
          silence: silence,
        ),
        Err() => _RelayRead.silent('tooSlow', events: count),
      };
    } on Object catch (error, trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
      return _RelayRead.silent('failed', events: 0);
    }
  }

  /// The note of [network] written on every relay, after the write before it of the same network, whatever that one gave.
  Future<void> _write(RobosatsNetwork network, _WriteTrigger trigger) {
    final previous = _writes[network] ?? Future<void>.value();
    final next = previous.then<void>((_) {}, onError: (Object _) {}).then((_) {
      final pass = _WritePass();
      return _writeNow(network, trigger, pass).timeout(
        _passDeadline,
        onTimeout: () {
          // The pass goes on in the background until its next check, which ends it: it publishes and records nothing.
          pass.abandoned = true;
          log.fine('P2P words note: write past its deadline, ended');
        },
      );
    });
    _writes[network] = next;
    return next;
  }

  Future<void> _writeNow(
    RobosatsNetwork network,
    _WriteTrigger trigger,
    _WritePass pass,
  ) async {
    // Never without a reading of this run that reached a majority, read again first when it ended more than [noteReadFreshness] ago: a note written since by another device may hold more than this device knows.
    var reading = _readingOf(network, fresh: true);
    var run = await reading.ended.future;
    if (run.majority && _clock().difference(run.at) > noteReadFreshness) {
      reading = _readingOf(network, fresh: true);
      run = await reading.ended.future;
    }
    if (!run.majority) {
      log.fine('P2P words note: not written, no reading with a majority');
      return;
    }
    if (pass.abandoned) return;
    final WordsNoteKeys keys;
    switch (await _keys.keysOf(network)) {
      case Ok(:final value):
        keys = value;
      case Err():
        log.fine('P2P words note: no note key, not written');
        return;
    }
    if (pass.abandoned) return;
    final content = await _contentOf(network);
    if (pass.abandoned) return;
    if (content == null) {
      log.fine('P2P words note: storage unreadable, not written');
      return;
    }
    if (!WordsNote.shouldWrite(content.content)) {
      log.fine('P2P words note: nothing a restore would lose, not written');
      return;
    }
    final now = _clock();
    final layout = WordsNote.layout(
      content.content,
      createdAt: now.millisecondsSinceEpoch ~/ 1000,
    );
    final digest = digestOf(network, layout);
    // The opening writes only on change or past seven days; a trade and « New key » always write.
    var why = trigger.word;
    if (trigger == _WriteTrigger.opening) {
      switch (await _notes.standingOf(network)) {
        case Ok(value: final standing):
          final reason = rewriteReason(standing, digest: digest, now: now);
          if (reason == null) {
            log.fine('P2P words note: unchanged, not written at the opening');
            return;
          }
          why = '$why, $reason';
        case Err():
          log.fine('P2P words note: storage unreadable, not written');
          return;
      }
    }
    if (!await _torReady()) {
      log.fine('P2P words note: Tor not ready, not written');
      return;
    }
    if (pass.abandoned) return;
    final relays = nostrRelaysOfNetwork(_federation, network);
    if (relays.isEmpty) return;
    final note = switch (await _compute.composeWordsNote(
      keys,
      content.content,
      now: now,
    )) {
      Ok(:final value) => value,
      Err() => null,
    };
    if (note == null) {
      log.fine('P2P words note: not composed');
      return;
    }
    // Abandoned past its deadline: nothing is published.
    if (pass.abandoned) return;
    final outcomes = await Future.wait([
      for (final relay in relays) _relays.publishOnOwnSession(relay, note),
    ]);
    final accepted = outcomes.whereType<NostrRelayAccepted>().length;
    log.fine(
      'P2P words note written ($why): tier ${note.layout.tier}, '
      '${note.layout.links.length} of ${content.links} links, '
      '${content.bindings} bindings, '
      'accepted by $accepted of ${relays.length} relays',
    );
    for (final (reason, word) in [
      (NostrRelayRefusalReason.authRequired, 'an authentication'),
      (NostrRelayRefusalReason.proofOfWork, 'a proof of work'),
    ]) {
      final count = _refused(outcomes, reason);
      if (count > 0) {
        log.fine('P2P words note write: $count relays asked for $word');
      }
    }
    if (accepted * 2 > relays.length && !pass.abandoned) {
      if (await _notes.recordDeposit(network, at: now, digest: digest)
          case Err()) {
        log.fine('P2P words note: write not recorded');
      }
    }
  }

  /// What a note of [network] holds now: every binding of the network, under the number of its internal key or the `x` reference of an external one, open when the device holds its trade not closed; every link read with an identity, with every identity read for its handle; and the highest of the keys activated and of the numbers read. `null` when the book cannot be read.
  Future<({WordsNoteContent content, int links, int bindings})?> _contentOf(
    RobosatsNetwork network,
  ) async {
    final List<NoteBinding> bindings;
    final List<ActivatedGarageKey> activated;
    final List<WordsNoteLinkRead> read;
    final WordsNoteStanding standing;
    switch ((
      await _bindings(network),
      await _activated(network),
      await _notes.linksOf(network),
      await _notes.standingOf(network),
    )) {
      case (
        Ok(value: final b),
        Ok(value: final a),
        Ok(value: final l),
        Ok(value: final s),
      ):
        bindings = b;
        activated = a;
        read = l;
        standing = s;
      default:
        return null;
    }
    final internal = <GarageKeyFingerprint, int>{
      for (final key in activated) key.fingerprint: key.index,
    };
    final coordinators = <WordsNoteCoordinator>{};
    final links = <WordsNoteLink>[];
    // The robots this device saw without an active order (a trade record closed here): a robot serves once, so a note that still says `open` for one of them is not followed (design note § 4, « Merging »).
    final seenClosed = <(String, int)>{};
    var written = 0;
    for (final binding in bindings) {
      final index = internal[binding.robot.keyFingerprint];
      if (binding.tradeClosed) {
        seenClosed.add((
          index != null
              ? '$index'
              : 'x${binding.robot.keyFingerprint.hex.substring(0, 16)}',
          binding.robot.accountIndex,
        ));
      }
      final WordsNoteCoordinator coordinator;
      try {
        coordinator = WordsNoteCoordinator.ofIdentity(
          network: binding.coordinator.network,
          alias: binding.coordinator.alias,
          onion: binding.coordinator.onion,
          nodeKeys: binding.coordinator.nodeKeys,
          nostrKey: binding.coordinator.nostrKey,
        );
      } on ArgumentError {
        // An alias the note cannot write: never one of the embedded list. A binding to a coordinator a later list no longer has is written all the same, with the identity it recorded: its robot stays in use.
        continue;
      }
      coordinators.add(coordinator);
      links.add(
        index != null
            ? WordsNoteLink.internal(
                index,
                binding.robot.accountIndex,
                coordinator,
                open: binding.tradeOpen,
              )
            : WordsNoteLink.external(
                binding.robot.keyFingerprint.hex,
                binding.robot.accountIndex,
                coordinator,
                open: binding.tradeOpen,
              ),
      );
      written++;
    }
    // The links read, each with every identity read for its handle: two of them are both written, and every reader then keeps neither, as it would have read them; a link read without any identity cannot be written (its note gave no tag the format can carry).
    final identities = <(String, int, String), Set<WordsNoteCoordinator>>{};
    final open = <(String, int, String)>{};
    for (final link in read) {
      final id = (link.link.key, link.link.robot, link.link.handle);
      final same = identities.putIfAbsent(id, () => {});
      if (link.coordinator case final coordinator?) same.add(coordinator);
      if (link.link.open) open.add(id);
      // Recorded by the robot use cases when a read shows the robot without an active order (`closed_seen_at`, `WordsNoteLinks.recordRead`), never here.
      if (link.seenClosed) seenClosed.add((link.link.key, link.link.robot));
    }
    for (final MapEntry(key: id, value: same) in identities.entries) {
      if (same.isEmpty) continue;
      final (key, robot, handle) = id;
      coordinators.addAll(same);
      links.add(
        WordsNoteLink(
          key: key,
          robot: robot,
          handle: handle,
          open: open.contains(id) && !seenClosed.contains((key, robot)),
        ),
      );
    }
    final highest = activated.isEmpty ? 0 : activated.last.index;
    return (
      content: WordsNoteContent(
        index: max(highest, standing.keyIndex ?? 0),
        coordinators: coordinators,
        links: links,
      ),
      // Counted as the note holds them: a link of a binding and the same link read count once.
      links: {
        for (final link in links) (link.key, link.robot, link.handle),
      }.length,
      bindings: written,
    );
  }

  /// Whether the embedded Tor is ready, waiting for it at most [noteTorWait]; `true` where nothing reports it, `false` when its reports end without « ready ».
  Future<bool> _torReady() async {
    final reports = _torReports;
    if (reports == null) return true;
    try {
      return await reports()
          .any((report) => report.state == P2pTorState.ready)
          .timeout(_torWait);
    } on Exception {
      return false;
    }
  }

  /// Whether a reading at [now] is a full one, without `since`: the network was never read in full with a majority, T or the last full reading lies in the future, or the last full reading is [wordsNoteFullReadEvery] old.
  static bool isFullReading(WordsNoteStanding standing, DateTime now) {
    final readAt = standing.readAt;
    final fullReadAt = standing.fullReadAt;
    if (readAt == null || fullReadAt == null) return true;
    if (readAt.isAfter(now) || fullReadAt.isAfter(now)) return true;
    return now.difference(fullReadAt) >= wordsNoteFullReadEvery;
  }

  /// The `since` of a reading at [now] after a reading with a majority at [readAt], in Unix seconds: min(T, now) − [wordsNoteSinceMargin], rounded down to the start of its UTC day.
  static int sinceOf(DateTime readAt, DateTime now) {
    final from = (readAt.isAfter(now) ? now : readAt).toUtc().subtract(
      wordsNoteSinceMargin,
    );
    // Rounded down to the UTC day (security review, R5): the exact second of the last reading would let a relay tell apart the devices of one wallet; the window only grows.
    final day = DateTime.utc(from.year, from.month, from.day);
    return max(0, day.millisecondsSinceEpoch) ~/ 1000;
  }

  /// Why the opening of the tab writes the note, as a fixed word for the log: never written (no write a majority accepted), changed (what it would hold, [digest], differs from that write), or a week old (that write is [wordsNoteRewriteAfter] old, or dated in the future); `null` when it writes nothing.
  static String? rewriteReason(
    WordsNoteStanding standing, {
    required String digest,
    required DateTime now,
  }) {
    final depositedAt = standing.depositedAt;
    if (depositedAt == null) return 'never written';
    if (standing.depositDigest != digest) return 'changed';
    if (depositedAt.isAfter(now) ||
        now.difference(depositedAt) >= wordsNoteRewriteAfter) {
      return 'a week old';
    }
    return null;
  }

  /// The digest of what a note of [network] laid out as [layout] holds: the SHA-256 of its tags, under a label of its own; nothing the book does not already say (the links read, the bindings, the keys activated), and never a time.
  static String digestOf(RobosatsNetwork network, WordsNoteLayout layout) =>
      sha256
          .convert(
            utf8.encode(
              jsonEncode([
                'garage-key-index/deposit/v1',
                network.name,
                layout.tags,
              ]),
            ),
          )
          .toString();

  static int _refused(
    List<NostrRelayOutcome> outcomes,
    NostrRelayRefusalReason reason,
  ) => outcomes
      .whereType<NostrRelayRefused>()
      .where((outcome) => outcome.reason == reason)
      .length;

  static String _counts(Map<String, int> counts) => counts.isEmpty
      ? 'none'
      : ([
          ...counts.keys,
        ]..sort()).map((word) => '$word ${counts[word]}').join(', ');

  /// [work], whose failure stays out of the trades and the screens: an [Error], a bug, is reported to the zone.
  static Future<void> _guarded(Future<void> work) => work.then(
    (_) {},
    onError: (Object error, StackTrace trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
    },
  );
}

/// The filter of a read of the note of the words: `{"kinds":[1059],"authors":[W],"limit":100}` (1059, a NIP-59 gift wrap), with `since` for a reading that is not full (#81, design note § 4).
final class WordsNoteFilter implements NostrRelayFilter {
  /// W's public key, the one author asked for.
  final String _author;

  /// Unix seconds; `null` for a full reading.
  final int? since;

  const WordsNoteFilter(this._author, {this.since});

  @override
  String toJson() => jsonEncode({
    'kinds': [1059],
    'authors': [_author],
    'limit': wordsNoteReadLimit,
    'since': ?since,
  });

  /// A fixed word, the same for every wallet.
  @override
  String get subscriptionLabel => 'notes';

  @override
  String toString() => 'WordsNoteFilter(${since == null ? 'full' : 'since'})';
}

/// Both notes awaited before the robot of a new trade is chosen (#81): the RoboSats note of the key ([recovery], `RecoveryNoteSync.beforeNewTrade`) and the note of the words of its network ([words], [WordsNoteSync.beforeNewTrade]), at once, within one [limit] in all, never one after the other; `null` when neither is read.
///
/// A failure of either is reported to the zone when it is an [Error], and never makes the trade fail.
Future<void> Function(NetworkGarageKey key)? notesBeforeNewTrade({
  required Future<void> Function(NetworkGarageKey key)? recovery,
  required Future<void> Function(RobosatsNetwork network)? words,
  Duration limit = newTradeNoteWait,
}) {
  if (recovery == null && words == null) return null;
  Future<void> quiet(Future<void> wait) => wait.then(
    (_) {},
    onError: (Object error, StackTrace trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
    },
  );
  return (key) => Future.wait<void>([
    if (recovery != null) quiet(recovery(key)),
    if (words != null) quiet(words(key.network)),
  ]).timeout(limit, onTimeout: () => const []).then((_) {});
}

/// What one relay's reading gave.
final class _RelayRead {
  final List<WordsNoteReading> notes;
  final Map<String, int> refusals;
  final int events;
  final bool answered;

  /// The fixed word of why the relay did not answer in full; `null` when it did.
  final String? silence;

  const _RelayRead({
    required this.notes,
    required this.refusals,
    required this.events,
    required this.answered,
    required this.silence,
  });

  const _RelayRead.silent(String this.silence, {required this.events})
    : notes = const [],
      refusals = const {},
      answered = false;
}

/// The reading of one network's note in one run of the app.
final class _Reading {
  /// Completes when a new trade may go: a strict majority of the relays answered in full, or the reading ended.
  final Completer<void> tradesGo = Completer<void>();

  /// The end of the reading: whether it reached a majority, and when it ended.
  final Completer<({bool majority, DateTime at})> ended = Completer();

  /// When the reading ended; `null` while it runs.
  DateTime? endedAt;

  /// Whether the reading ended, past its deadline included.
  bool get isEnded => ended.isCompleted;

  void letTradesGo() {
    if (!tradesGo.isCompleted) tradesGo.complete();
  }

  void end({required bool majority, required DateTime at}) {
    letTradesGo();
    if (!ended.isCompleted) {
      endedAt = at;
      ended.complete((majority: majority, at: at));
    }
  }
}

/// One write of the note of the words: whether its deadline passed, which its checks read so that a pass abandoned publishes and records nothing.
final class _WritePass {
  bool abandoned = false;
}

/// What started a write of the note of the words, a fixed word for the log.
enum _WriteTrigger {
  trade('trade'),
  newKey('new key'),
  opening('opening');

  final String word;

  const _WriteTrigger(this.word);
}
