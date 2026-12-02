import 'dart:async';

import 'package:bull_logger/bull_logger.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        CoordinatorFailure,
        CoordinatorRobot,
        Federation,
        RobosatsNetwork,
        RobotUnknown,
        WordsNoteCoordinator;

import 'garage_key_fingerprint.dart';
import 'garage_keyring.dart';
import 'network_garage_key.dart';
import 'p2p_failure.dart';
import 'repositories/trade_record_repository.dart' show NoteBinding;
import 'repositories/words_note_repository.dart';
import 'robot_binding.dart';
import 'robot_on_coordinator_face.dart';
import 'robot_request_limiter.dart';

/// The shortest wait before each background read of a robot bound again from a note and marked in progress (#81, design note § 4): the reads never leave together, and never at the moment the note was read.
const wordsNoteRobotReadGap = Duration(seconds: 20);

/// How much more, drawn at random for each read, the wait before a background read may last: from [wordsNoteRobotReadGap] to that plus this.
const wordsNoteRobotReadSpread = Duration(seconds: 40);

/// What the links of the note of the words do on this device (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a link does on a device », the second half of step 5): the robots bound again from them, the robots marked in progress read at their coordinator in the background, and the rule that decides, for one robot, what its links say ([linksOf]).
///
/// - **Which robots**: those of a key of this device on the network read, an internal Garage Key activated on it (its index and the fingerprint recorded when it was activated) or the external Garage Key of its vault slot, named by a link of either network's notes, by the key's number (an internal key of the link's network with that fingerprint) or by `x` and the first 16 characters of the key's fingerprint, whatever the key. A link for a key this device does not have does nothing.
/// - **Before any request**, each link of a robot without a binding that [linksOf] finds bindable binds it again ([WordsNoteRepository.restoreBinding], the second writer of `robot_bindings` beside `FetchRobotUsecase` and the reservation of a new trade's robot), provenance `acknowledged`, and marks the links that produced it; a conflict, a handle without a valid identity, an alias the embedded list no longer has, a coordinator changed or one of the other network binds nothing and sends nothing. A bound robot keeps its binding, whatever a link says.
/// - **Read in the background**: each robot bound again from a note and marked in progress, not seen without an active order and not set aside, once per run of the app, one at a time, in a random order, each after a wait of [wordsNoteRobotReadGap] to that plus [wordsNoteRobotReadSpread] drawn at random, by `ReadRobotOnCoordinatorUsecase`, the read of the Garage's panel, at the coordinator of its binding only; its sessions closed after it. That read records a `RobotUnknown` (the binding set aside) and a robot seen without an active order (`closed_seen_at`).
/// - The links are kept whatever the majority of the reading that gave them: a valid note is authentic, and the majority only keeps a write from carrying less than the relays hold, and the lookup of a robot the note says nothing of (step 8) from concluding too early.
/// - Nothing here waits for a coordinator, delays a trade, or reaches a screen; the log holds counts and fixed words only.
final class WordsNoteBindings {
  final WordsNoteRepository _notes;

  /// `GarageKeyBookRepository.activatedKeys`: the internal Garage Keys activated on a network, with their fingerprints.
  final Future<Result<List<ActivatedGarageKey>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _activated;

  /// The fingerprint of the external Garage Key of a network's vault slot, `null` when the slot is empty.
  final Future<Result<GarageKeyFingerprint?, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _external;

  /// `TradeRecordRepository.noteBindingsOf`: the bindings of a network, read only.
  final Future<Result<List<NoteBinding>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _bindings;

  /// `TradeRobots.robotOfSlot`: the robot of a slot, its key derived again and its fingerprint compared.
  final Future<Result<NetworkRobot, P2pFailure>> Function(RobotSlot slot)
  _robotOf;

  /// `ReadRobotOnCoordinatorUsecase.execute`: the robot read back from the coordinator of its binding.
  final Future<
    Result<Result<RobotOnCoordinatorFace, CoordinatorFailure>, P2pFailure>
  >
  Function(NetworkRobot robot, {RobotCallOwner? owner})
  _read;

  /// `ReleaseRobotUsecase.execute`: the robot's sessions closed once its calls of [_owner] ended.
  final Future<void> Function(
    NetworkRobot robot, {
    required RobotCallOwner owner,
  })
  _release;

  final Federation _federation;
  final DateTime Function() _clock;
  final Future<void> Function(Duration wait) _delay;
  final double Function() _random;

  /// The owner of the background reads, released after each.
  final RobotCallOwner _owner = RobotCallOwner();

  /// The robots read in the background in this run, or waiting for it.
  final Set<RobotSlot> _scheduled = {};
  final List<RobotSlot> _queue = [];
  bool _reading = false;

  WordsNoteBindings({
    required this._notes,
    required this._activated,
    required this._external,
    required this._bindings,
    required this._robotOf,
    required this._read,
    required this._release,
    required this._federation,
    required this._clock,
    required this._delay,
    required this._random,
  });

  /// The links of [network] were read and kept: the robots of this device's keys they name are bound again where [linksOf] says so, then the robots bound again from a note and marked in progress are read in the background. It never fails; a book that cannot be read binds nothing.
  Future<void> linksRead(RobosatsNetwork network) async {
    try {
      await _bindAgain(network);
    } on Object catch (error, trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
      log.fine('P2P words note links: not bound again');
    }
  }

  Future<void> _bindAgain(RobosatsNetwork network) async {
    final internal = <(RobosatsNetwork, int), GarageKeyFingerprint>{};
    for (final each in RobosatsNetwork.values) {
      switch (await _activated(each)) {
        case Ok(:final value):
          for (final key in value) {
            internal[(each, key.index)] = key.fingerprint;
          }
        case Err():
          log.fine('P2P words note links: keys unreadable, nothing bound');
          return;
      }
    }
    final targets = <GarageKeyFingerprint>{
      for (final MapEntry(key: (each, _), value: fingerprint)
          in internal.entries)
        if (each == network) fingerprint,
    };
    switch (await _external(network)) {
      case Ok(value: final fingerprint?):
        targets.add(fingerprint);
      case Ok():
        break;
      case Err():
        // The vault refused the read: the external key's links wait for the next reading.
        log.fine('P2P words note links: external key unreadable');
    }
    final List<StoredWordsNoteLink> rows;
    switch (await _notes.allLinks()) {
      case Ok(:final value):
        rows = value;
      case Err():
        log.fine('P2P words note links: links unreadable, nothing bound');
        return;
    }
    if (rows.isEmpty) return;
    final bound = <(GarageKeyFingerprint, int), CoordinatorIdentity>{};
    for (final each in RobosatsNetwork.values) {
      switch (await _bindings(each)) {
        case Ok(:final value):
          for (final binding in value) {
            bound[(binding.robot.keyFingerprint, binding.robot.accountIndex)] =
                binding.coordinator;
          }
        case Err():
          log.fine('P2P words note links: bindings unreadable, nothing bound');
          return;
      }
    }
    final named = <(GarageKeyFingerprint, int), List<StoredWordsNoteLink>>{};
    for (final row in rows) {
      for (final fingerprint in _keysNamedBy(row, targets, internal)) {
        named.putIfAbsent((fingerprint, row.link.robot), () => []).add(row);
      }
    }
    final counts = <String, int>{};
    void count(String word) =>
        counts.update(word, (n) => n + 1, ifAbsent: () => 1);
    final toRead = <RobotSlot>[];
    for (final MapEntry(key: (fingerprint, robot), value: links)
        in named.entries) {
      final slot = RobotSlot(network, fingerprint, robot);
      switch (linksOf(
        links,
        bound: bound[(fingerprint, robot)],
        network: network,
        federation: _federation,
      )) {
        case RobotLinkToBind(:final identity, :final tag):
          switch (await _notes.restoreBinding(
            slot,
            identity,
            tag,
            at: _clock(),
          )) {
            case Ok(value: true):
              count('bound again');
              if (links.any((link) => link.link.open) &&
                  !links.any((link) => link.seenClosed)) {
                toRead.add(slot);
              }
            case Ok(value: false):
              // Bound meanwhile, by whatever writer: the binding that won stays, and the next reading looks again.
              count('bound meanwhile');
            case Err():
              count('not recorded');
          }
        case final RobotLinkBound links:
          count(links.restored ? 'bound from a note' : 'bound here');
          if (links.readInBackground) toRead.add(slot);
        case RobotLinksInConflict():
          count('in conflict');
        case RobotLinkWithoutIdentity():
          count('without identity');
        case RobotLinkCoordinatorGone():
          count('coordinator gone');
        case RobotLinkCoordinatorChanged():
          count('coordinator changed');
        case RobotLinkOnOtherNetwork():
          count('other network');
        case RobotWithoutLink():
          break;
      }
    }
    log.fine(
      'P2P words note links: ${named.length} robots of this device named, '
      '${counts.isEmpty ? 'nothing done' : ([...counts.keys]..sort()).map((word) => '$word ${counts[word]}').join(', ')}, '
      '${toRead.length} read in the background',
    );
    _schedule(toRead);
  }

  /// The keys of [targets] that [row] names: by the number of an internal Garage Key activated on the row's network with that fingerprint, or by `x` and the first 16 characters of the fingerprint.
  static Iterable<GarageKeyFingerprint> _keysNamedBy(
    StoredWordsNoteLink row,
    Set<GarageKeyFingerprint> targets,
    Map<(RobosatsNetwork, int), GarageKeyFingerprint> internal,
  ) {
    final key = row.link.key;
    if (key.startsWith('x')) {
      final prefix = key.substring(1);
      return targets.where((target) => target.hex.startsWith(prefix));
    }
    final index = int.tryParse(key);
    final fingerprint = index == null ? null : internal[(row.network, index)];
    return fingerprint != null && targets.contains(fingerprint)
        ? [fingerprint]
        : const [];
  }

  /// [robots] read in the background, each once per run.
  void _schedule(Iterable<RobotSlot> robots) {
    for (final robot in robots) {
      if (_scheduled.add(robot)) _queue.add(robot);
    }
    if (_reading || _queue.isEmpty) return;
    _reading = true;
    unawaited(
      _readQueue()
          .then(
            (_) {},
            onError: (Object error, StackTrace trace) {
              if (error is! Exception) {
                Zone.current.handleUncaughtError(error, trace);
              }
            },
          )
          .whenComplete(() => _reading = false),
    );
  }

  /// One robot at a time, drawn at random among those waiting, each after its wait.
  Future<void> _readQueue() async {
    while (_queue.isNotEmpty) {
      final slot = _queue.removeAt(
        (_random() * _queue.length).floor().clamp(0, _queue.length - 1),
      );
      await _delay(
        wordsNoteRobotReadGap +
            Duration(
              milliseconds:
                  (wordsNoteRobotReadSpread.inMilliseconds * _random()).floor(),
            ),
      );
      final NetworkRobot robot;
      switch (await _robotOf(slot)) {
        case Ok(:final value):
          robot = value;
        case Err():
          log.fine('P2P words note links: a robot not derived, not read');
          continue;
      }
      try {
        await _read(robot, owner: _owner);
      } finally {
        await _release(robot, owner: _owner);
      }
    }
  }

  /// What the links read that name one robot say of it, for a robot of [network] bound to [bound] (or to none): the rule of « What a link does on a device » (design note § 4), in its order.
  ///
  /// - A bound robot keeps its binding: [RobotLinkBound], with whether a link of the binding's identity produced it, whether that binding was set aside by a `RobotUnknown`, whether such a link says in progress, whether the robot was seen without an active order, and whether a link names another identity.
  /// - Two handles: [RobotLinksInConflict].
  /// - One handle without a valid tag in a note that gave it, or with two tags (a handle two notes give two identities names nobody): [RobotLinkWithoutIdentity].
  /// - An alias the embedded list does not have, or without an onion address on the link's network: [RobotLinkCoordinatorGone].
  /// - An alias the list gives an identity of another full hash: [RobotLinkCoordinatorChanged].
  /// - The very identity, of the other network than [network]: [RobotLinkOnOtherNetwork].
  /// - The very identity, on [network]: [RobotLinkToBind].
  static RobotNoteLinks linksOf(
    List<StoredWordsNoteLink> links, {
    required CoordinatorIdentity? bound,
    required RobosatsNetwork network,
    required Federation federation,
  }) {
    if (links.isEmpty) return const RobotWithoutLink();
    if (bound != null) {
      final tag = tagOf(bound);
      final same = [
        if (tag != null)
          for (final link in links)
            if (link.coordinator == tag) link,
      ];
      return RobotLinkBound(
        restored: same.any((link) => link.restored),
        setAside: same.any((link) => link.restored && link.setAside),
        open: same.any((link) => link.link.open),
        seenClosed: links.any((link) => link.seenClosed),
        others: same.length != links.length,
      );
    }
    if ({for (final link in links) link.link.handle}.length > 1) {
      return const RobotLinksInConflict();
    }
    final tags = {for (final link in links) link.coordinator};
    final tag = tags.length == 1 ? tags.single : null;
    if (tag == null) return const RobotLinkWithoutIdentity();
    final coordinator = federation.byAlias(tag.alias);
    if (coordinator == null) return RobotLinkCoordinatorGone(tag.alias);
    // The hash covers the network: the identity the list gives that alias on either network, compared in full.
    for (final each in RobosatsNetwork.values) {
      final identity = CoordinatorIdentity.of(coordinator, each);
      if (identity != null && tagOf(identity)?.hash == tag.hash) {
        return each == network
            ? RobotLinkToBind(identity, tag)
            : RobotLinkOnOtherNetwork(each);
      }
    }
    final onNetwork = links.any(
      (link) => CoordinatorIdentity.of(coordinator, link.network) != null,
    );
    return onNetwork
        ? RobotLinkCoordinatorChanged(tag.alias, coordinator)
        : RobotLinkCoordinatorGone(tag.alias);
  }

  /// The tag of [identity], as the note commits to it, or `null` for an alias the note cannot write (never one of the embedded list).
  static WordsNoteCoordinator? tagOf(CoordinatorIdentity identity) {
    try {
      return WordsNoteCoordinator.ofIdentity(
        network: identity.network,
        alias: identity.alias,
        onion: identity.onion,
        nodeKeys: identity.nodeKeys,
        nostrKey: identity.nostrKey,
      );
    } on ArgumentError {
      return null;
    }
  }

  /// What a read back of [robot] from the coordinator of its binding, [bound], whose links say [links], records, whoever made it: a `RobotUnknown` sets a binding bound again from a note aside, once; a robot shown without an active order is seen closed, once. A record that fails is logged and changes nothing else.
  static Future<void> recordRead(
    WordsNoteRepository notes,
    RobotSlot robot,
    CoordinatorIdentity bound,
    RobotLinkBound links,
    Result<CoordinatorRobot, CoordinatorFailure> answer, {
    required DateTime at,
  }) async {
    final tag = tagOf(bound);
    if (tag == null) return;
    switch (answer) {
      case Err(failure: RobotUnknown()) when links.restored && !links.setAside:
        if (await notes.recordRobotUnknown(robot, tag, at: at) case Err()) {
          log.fine('P2P words note links: a set-aside not recorded');
        }
      case Ok(value: CoordinatorRobot(activeOrderId: null))
          when !links.seenClosed:
        if (await notes.recordSeenClosed(robot, tag, at: at) case Err()) {
          log.fine('P2P words note links: a robot seen closed not recorded');
        }
      case _:
        break;
    }
  }
}
