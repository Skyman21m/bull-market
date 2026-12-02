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

import 'repositories/words_note_repository.dart';
import 'robot_binding.dart';

/// The rule of « What a link does on a device » for one robot (#81, design note `docs/design/garage-key-from-the-words.md` § 4), shared by the step that binds robots again from the links (`WordsNoteBindings`), the Garage's local read of a robot (`ReadRobotStandingUsecase`) and the two robot use cases, which read the links of the robot they are given with its binding.
abstract final class WordsNoteLinks {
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
