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
  /// - A bound robot keeps its binding: [RobotLinkBound], with whether a link of the binding's identity produced it, whether that binding was set aside by a `RobotUnknown`, whether such a link says in progress, whether the robot was seen without an active order, and whether a link names another identity, but a link set aside when the robot, placed at several coordinators, was bound at the one that alone knew it (#349).
  /// - Two handles: [RobotLinksInConflict], with the aliases their tags give, each with its coordinator of the list when the list gives it the very identity of a tag; always, whatever the links say, a link set aside included (#349: such a robot is bound in the same transaction).
  /// - One handle without a valid tag in a note that gave it, or with two tags (a handle two notes give two identities names nobody): [RobotLinkWithoutIdentity].
  /// - An alias the embedded list does not have, or without an onion address on the link's network: [RobotLinkCoordinatorGone], with whether a link says in progress.
  /// - An alias the list gives an identity of another full hash: [RobotLinkCoordinatorChanged], with whether a link says in progress.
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
      // A link of another identity whose coordinator answered `RobotUnknown` while the coordinator of this binding knew the robot, which the note placed at both, set aside when the binding was written (#349), no longer places the robot elsewhere.
      return RobotLinkBound(
        restored: same.any((link) => link.restored),
        setAside: same.any((link) => link.restored && link.setAside),
        open: same.any((link) => link.link.open),
        seenClosed: links.any((link) => link.seenClosed),
        others: links.any(
          (link) => !same.contains(link) && (link.restored || !link.setAside),
        ),
      );
    }
    if ({for (final link in links) link.link.handle}.length > 1) {
      // The coordinators the panel names (#345), once per alias, in the order of the handles, each with the coordinator of the list only when the list gives that alias the very identity of a tag, by its full hash, on the robot's network (security review of PR 350, R2); the rule itself does not change.
      final ordered = [...links]
        ..sort((a, b) => a.link.handle.compareTo(b.link.handle));
      final tagsByAlias = <String, List<WordsNoteCoordinator>>{};
      for (final link in ordered) {
        if (link.coordinator case final tag?) {
          tagsByAlias.putIfAbsent(tag.alias, () => []).add(tag);
        }
      }
      return RobotLinksInConflict([
        for (final MapEntry(key: alias, value: tags) in tagsByAlias.entries)
          RobotNamedIdentity(alias, switch (federation.byAlias(alias)) {
            final listed?
                when switch (CoordinatorIdentity.of(listed, network)) {
                  final identity? => tags.any(
                    (tag) => tagOf(identity)?.hash == tag.hash,
                  ),
                  null => false,
                } =>
              listed,
            _ => null,
          }),
      ]);
    }
    final tags = {for (final link in links) link.coordinator};
    final tag = tags.length == 1 ? tags.single : null;
    if (tag == null) return const RobotLinkWithoutIdentity();
    // Whether a link says the robot's trade is in progress, for a coordinator changed or gone (#345).
    final open = links.any((link) => link.link.open);
    final coordinator = federation.byAlias(tag.alias);
    if (coordinator == null) {
      return RobotLinkCoordinatorGone(tag.alias, open: open);
    }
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
        ? RobotLinkCoordinatorChanged(tag.alias, coordinator, open: open)
        : RobotLinkCoordinatorGone(tag.alias, open: open);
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

  /// What a read back of [robot] from the coordinator of its binding, [bound], whose links say [links], records, whoever made it: a `RobotUnknown` sets a binding bound again from a note aside, once; a robot shown without an active order is seen closed, once, unless [seenClosed] is false: the background pass of the history after a restore (#365) records it itself, once the robot's last order is dealt with ([recordSeenClosed]). A record that fails is logged and changes nothing else.
  static Future<void> recordRead(
    WordsNoteRepository notes,
    RobotSlot robot,
    CoordinatorIdentity bound,
    RobotLinkBound links,
    Result<CoordinatorRobot, CoordinatorFailure> answer, {
    required DateTime at,
    bool seenClosed = true,
  }) async {
    final tag = tagOf(bound);
    if (tag == null) return;
    switch (answer) {
      case Err(failure: RobotUnknown()) when links.restored && !links.setAside:
        if (await notes.recordRobotUnknown(robot, tag, at: at) case Err()) {
          log.fine('P2P words note links: a set-aside not recorded');
        }
      case Ok(value: CoordinatorRobot(activeOrderId: null))
          when seenClosed && !links.seenClosed:
        await recordSeenClosed(notes, robot, bound, at: at);
      case _:
        break;
    }
  }

  /// Records, once, that the coordinator of its binding, [bound], showed [robot] without an active order: a note this device writes no longer says its trade is in progress, and the robot is read no more in the background. A record that fails is logged and changes nothing else.
  static Future<void> recordSeenClosed(
    WordsNoteRepository notes,
    RobotSlot robot,
    CoordinatorIdentity bound, {
    required DateTime at,
  }) async {
    final tag = tagOf(bound);
    if (tag == null) return;
    if (await notes.recordSeenClosed(robot, tag, at: at) case Err()) {
      log.fine('P2P words note links: a robot seen closed not recorded');
    }
  }
}
