import 'dart:async';

import 'package:get_it/get_it.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../domain/repositories/words_note_repository.dart';
import '../domain/robot_binding.dart';
import '../domain/words_note_bindings.dart';
import '../domain/words_note_links.dart';

/// Relays of the notes played for the captures of the robot panel after a restore (#345): a read waits until [answer], then gives no event, a whole answer; a publication is refused at once. Never a real relay.
@visibleForTesting
final class QuietNoteRelaysForTesting implements OwnSessionNostrRelayTransport {
  final Completer<void> _answered = Completer<void>();

  /// The reads waiting, and every later one, answer: no event, complete.
  void answer() {
    if (!_answered.isCompleted) _answered.complete();
  }

  @override
  Future<NostrRelayRead> readOnOwnSession(
    Uri relay,
    List<NostrRelayFilter> filters, {
    int? maxEvents,
  }) async {
    await _answered.future;
    return NostrRelayRead(events: const [], complete: true, label: 'answered');
  }

  @override
  Future<NostrRelayOutcome> publishOnOwnSession(
    Uri relay,
    NostrRelayPublication message,
  ) async => const NostrRelayFailed();
}

/// A link of the note of the words, as a test gives it to [recordWordsNoteLinksForTesting]: internal Garage Key [key], robot [robot], at the coordinator [alias] of the embedded list, or at that alias under another onion address when [changedOnion] is given (a coordinator changed since the note was written), in progress when [open].
typedef WordsNoteLinkForTesting = ({
  int key,
  int robot,
  String alias,
  String? changedOnion,
  bool open,
});

/// Records [links] on [network] as a reading of the note of the words records the links it read, then lets them act as after a reading (`WordsNoteBindings.linksRead`): for the captures of the robot panel after a restore (#345), over a composition of [setUpP2pForTesting] given note relays and the keys of the words. Test values only, never a note read from a relay.
@visibleForTesting
Future<void> recordWordsNoteLinksForTesting(
  GetIt locator,
  RobosatsNetwork network,
  List<WordsNoteLinkForTesting> links,
) async {
  final read = <WordsNoteLinkRead>[];
  for (final link in links) {
    final coordinator =
        Federation.robosats.byAlias(link.alias) ??
        (throw ArgumentError('not in the list: ${link.alias}'));
    final listed =
        CoordinatorIdentity.of(coordinator, network) ??
        (throw ArgumentError('no onion address: ${link.alias}'));
    final identity = switch (link.changedOnion) {
      final onion? => CoordinatorIdentity(
        network: network,
        alias: listed.alias,
        onion: onion,
        nodeKeys: listed.nodeKeys,
        nostrKey: listed.nostrKey,
      ),
      null => listed,
    };
    final tag =
        WordsNoteLinks.tagOf(identity) ??
        (throw ArgumentError('no tag: ${link.alias}'));
    read.add(
      WordsNoteLinkRead(
        WordsNoteLink(
          key: '${link.key}',
          robot: link.robot,
          handle: tag.handle,
          open: link.open,
        ),
        tag,
      ),
    );
  }
  switch (await locator<WordsNoteRepository>().recordLinks(network, read)) {
    case Ok():
      break;
    case Err(:final failure):
      throw StateError('links not recorded: $failure');
  }
  await locator<WordsNoteBindings>().linksRead(network);
}
