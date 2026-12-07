import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show Coordinator, RobosatsNetwork, WordsNoteCoordinator;

import 'garage_key_fingerprint.dart';
import 'p2p_failure.dart';

/// A robot as its binding knows it: the network of its Garage Key, the fingerprint of that key and its index.
///
/// It holds no token, so it is what the feature's database is handed; a `NetworkRobot` gives it as `slot`.
/// Its binding is looked up by fingerprint and index alone, since the robot's credential is the same on both networks; its network decides which history of the key applies and must match the network of the coordinator it is bound to.
@immutable
final class RobotSlot {
  final RobosatsNetwork network;
  final GarageKeyFingerprint keyFingerprint;

  /// The index of the robot in its Garage Key, from 0.
  final int accountIndex;

  const RobotSlot(this.network, this.keyFingerprint, this.accountIndex);

  @override
  bool operator ==(Object other) =>
      other is RobotSlot &&
      other.network == network &&
      other.keyFingerprint == keyFingerprint &&
      other.accountIndex == accountIndex;

  @override
  int get hashCode => Object.hash(network, keyFingerprint, accountIndex);

  @override
  String toString() => 'RobotSlot(${network.name}, $accountIndex)';
}

/// What this device knows of the history of a Garage Key on one network: where its robots may already have gone.
enum GarageKeyHistory {
  /// The key was drawn on this device and recorded so: a robot of it without a binding has been sent to no coordinator, and may be bound for the first time.
  drawnHere,

  /// The history of the key is unknown, and the user acknowledged that its robots may already live on coordinators: a robot of it without a binding may be bound, and its binding records that provenance.
  ///
  /// An import of the key makes its history unknown again, since a pasted copy may have travelled.
  acknowledged,

  /// The key was imported, or this device has no record of drawing it (the record could not be written, or the database was lost), and the user did not acknowledge it since: a robot of it without a binding may already live on a coordinator, so it is not bound.
  unknown,
}

/// The history of a robot's key on the robot's network when the robot was bound, recorded with the binding and never changed.
///
/// Phase 2 reads it to decide what such a robot may do with an order.
/// It is the history on the robot's own network only, while a robot's token is the same on both: a key drawn on testnet and pasted into the mainnet slot keeps `drawnHere` for the robots bound on testnet.
/// So `drawnHere` does not mean that the key never left the device: phase 2 must read the key's history on the other network too before it relies on that.
enum BindingProvenance {
  /// The key was drawn on this device: the robot had been sent to no coordinator before.
  drawnHere,

  /// The history of the key was unknown and the user acknowledged it: the robot may also live on other coordinators, from elsewhere, which hold its credential.
  acknowledged,
}

/// What this device records about where the robots of one Garage Key may be: the history of the key on one network, and whether any robot index of it is bound to a coordinator, on either network.
///
/// It holds no key, no fingerprint and no coordinator: only what decides whether a robot of the key may live on a coordinator.
@immutable
final class GarageKeyExposure {
  /// The history of the key on the network of its slot.
  final GarageKeyHistory history;

  /// Whether a robot index of the key is bound to a coordinator, on either network.
  final bool hasBinding;

  const GarageKeyExposure({required this.history, required this.hasBinding});

  /// Whether a robot of the key may live on a coordinator: one is bound, on either network, or the key was not recorded as drawn on this device for its network (imported, acknowledged or never recorded), so its robots may have reached coordinators from elsewhere.
  ///
  /// Only a key drawn here, recorded so, with no robot bound, has none: deleting it loses no robot that a coordinator knows.
  bool get mayHaveRobotsOnCoordinators =>
      hasBinding || history != GarageKeyHistory.drawnHere;

  @override
  bool operator ==(Object other) =>
      other is GarageKeyExposure &&
      other.history == history &&
      other.hasBinding == hasBinding;

  @override
  int get hashCode => Object.hash(history, hasBinding);

  @override
  String toString() => 'GarageKeyExposure(${history.name}, $hasBinding)';
}

/// A coordinator as a binding records it: the network of its instance, its short alias, the onion address of that instance, and the keys the federation list publishes for it there.
///
/// Its alias alone would not do: the federation list of a later version of the app could give that alias another server, node or Nostr key, which must not receive the robot without a review.
/// Its network is part of it: a robot index has one credential on both networks, so its binding to a coordinator of one network refuses every coordinator of the other.
@immutable
final class CoordinatorIdentity {
  /// The network of the instance the binding names.
  final RobosatsNetwork network;

  /// The short alias of the coordinator in the federation list, such as `temple`.
  final String alias;

  /// The onion origin of its instance on the network, `http://<56 characters>.onion`, where the requests of the robot go.
  final String onion;

  /// The public keys of the Lightning nodes of that instance, sorted.
  final List<String> nodeKeys;

  /// The Nostr public key of the coordinator, in hexadecimal.
  final String nostrKey;

  CoordinatorIdentity({
    required this.network,
    required this.alias,
    required this.onion,
    required Iterable<String> nodeKeys,
    required this.nostrKey,
  }) : nodeKeys = List.unmodifiable([...nodeKeys]..sort());

  /// The identity of [coordinator] on [network], as the federation list of this version of the app gives it, or `null` when it has no onion address there, where no robot request can go.
  static CoordinatorIdentity? of(
    Coordinator coordinator,
    RobosatsNetwork network,
  ) {
    final onion = coordinator.origins(network).onion;
    if (onion == null) return null;
    return CoordinatorIdentity(
      network: network,
      alias: coordinator.shortAlias,
      onion: onion,
      nodeKeys: coordinator.nodesPubkeys(network),
      nostrKey: coordinator.nostrHexPubkey,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CoordinatorIdentity &&
      other.network == network &&
      other.alias == alias &&
      other.onion == onion &&
      _sameList(other.nodeKeys, nodeKeys) &&
      other.nostrKey == nostrKey;

  @override
  int get hashCode =>
      Object.hash(network, alias, onion, Object.hashAll(nodeKeys), nostrKey);

  @override
  String toString() => 'CoordinatorIdentity(${network.name}, $alias)';

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// The coordinator a robot index is bound to: the first coordinator that was sent its token hash, as it was then.
///
/// A binding is never changed or removed: a robot whose token hash went to a coordinator never goes to another one.
@immutable
final class RobotBinding {
  final CoordinatorIdentity coordinator;

  /// When the binding was written, just before the first request of the robot left for [coordinator].
  final DateTime boundAt;

  /// The history of the robot's key on the robot's network when it was bound.
  final BindingProvenance provenance;

  const RobotBinding(this.coordinator, this.boundAt, this.provenance);

  /// Whether a request of the robot may go to [requested]: only to the coordinator it is bound to, on the same network, with the onion address and the keys it had then.
  ///
  /// A coordinator of the other network, whatever its alias, and any other coordinator are a [RobotBoundToAnotherCoordinatorFailure]; the same alias or onion address on the same network, with anything else changed, is a [RobotCoordinatorChangedFailure].
  Result<void, P2pFailure> admits(CoordinatorIdentity requested) {
    if (requested == coordinator) return const Ok(null);
    if (requested.network != coordinator.network) {
      return const Err(RobotBoundToAnotherCoordinatorFailure());
    }
    if (requested.alias == coordinator.alias ||
        requested.onion == coordinator.onion) {
      return const Err(RobotCoordinatorChangedFailure());
    }
    return const Err(RobotBoundToAnotherCoordinatorFailure());
  }

  @override
  bool operator ==(Object other) =>
      other is RobotBinding &&
      other.coordinator == coordinator &&
      other.boundAt == boundAt &&
      other.provenance == provenance;

  @override
  int get hashCode => Object.hash(coordinator, boundAt, provenance);

  @override
  String toString() => 'RobotBinding($coordinator, ${provenance.name})';
}

/// Where a robot stands on this device: the coordinator its index is bound to, if any, the history of its key on the robot's network, and whether the device holds a trade record of it.
///
/// It is what the Garage reads to show a robot, with no request.
/// It holds no token, no key and no fingerprint: the network of the robot, the coordinator as its binding recorded it with the provenance of that binding, the history, and a flag.
@immutable
final class RobotStanding {
  /// The network of the robot's key, the one [history] is about.
  final RobosatsNetwork network;

  /// The binding of the robot's index, made on either network, or `null` when this device sent its credential to no coordinator.
  final RobotBinding? binding;

  /// The history of the robot's key on [network].
  final GarageKeyHistory history;

  /// What the links of the note of the words read say of the robot (#81): [RobotWithoutLink] when none names it.
  final RobotNoteLinks noteLinks;

  /// Whether this device holds a trade record of the robot, whatever its origin and whether it is open or closed, a take whose bond was never locked included (#352): a coordinator that answers `RobotUnknown` for such a robot has forgotten a robot that served, and the panel says it in grey, with no « Retry ».
  final bool hasTradeRecord;

  const RobotStanding({
    required this.network,
    required this.binding,
    required this.history,
    this.noteLinks = const RobotWithoutLink(),
    this.hasTradeRecord = false,
  });

  /// This standing with whether the device holds a trade record of the robot.
  RobotStanding withTradeRecord(bool hasTradeRecord) => RobotStanding(
    network: network,
    binding: binding,
    history: history,
    noteLinks: noteLinks,
    hasTradeRecord: hasTradeRecord,
  );

  /// This standing with what the links read say of the robot.
  RobotStanding withNoteLinks(RobotNoteLinks links) => RobotStanding(
    network: network,
    binding: binding,
    history: history,
    noteLinks: links,
    hasTradeRecord: hasTradeRecord,
  );

  /// Whether the user must acknowledge the history of the robot's key before the robot can be bound: it has no binding, and its key is neither recorded as drawn here nor acknowledged on [network].
  bool get needsAcknowledgement =>
      binding == null && history == GarageKeyHistory.unknown;

  /// Whether the robot is bound to a coordinator of the other network, so that no coordinator of [network] may receive it.
  bool get isBoundOnOtherNetwork => switch (binding) {
    final bound? => bound.coordinator.network != network,
    null => false,
  };

  @override
  bool operator ==(Object other) =>
      other is RobotStanding &&
      other.network == network &&
      other.binding == binding &&
      other.history == history &&
      other.noteLinks == noteLinks &&
      other.hasTradeRecord == hasTradeRecord;

  @override
  int get hashCode =>
      Object.hash(network, binding, history, noteLinks, hasTradeRecord);

  @override
  String toString() =>
      'RobotStanding(${network.name}, ${binding ?? 'unbound'}, ${history.name})';
}

/// What the links of the note of the words read on this device say of one robot of its keys (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a link does on a device »), as `WordsNoteLinks.linksOf` decides it: whether a link binds it again, and why not.
///
/// It holds no key, fingerprint or token: an alias, a coordinator as the federation list gives it, a network or an identity the list gave, and marks.
sealed class RobotNoteLinks {
  const RobotNoteLinks();

  /// Whether a link names the robot, whatever it says: such a robot is in use, and no new trade ever takes it.
  bool get named => true;

  @override
  String toString() => '$runtimeType';
}

/// No link read names the robot.
final class RobotWithoutLink extends RobotNoteLinks {
  const RobotWithoutLink();

  @override
  bool get named => false;

  @override
  bool operator ==(Object other) => other is RobotWithoutLink;

  @override
  int get hashCode => (RobotWithoutLink).hashCode;
}

/// The links of an unbound robot name it with two handles: no binding written by the links and no read in the background; the Garage's panel of the robot shown reads it at each coordinator a verified identity names, without a binding (#349).
final class RobotLinksInConflict extends RobotNoteLinks {
  /// The coordinators the links' identity tags name, once per alias, in the order of their handles (#345: the panel names them, from the note alone); a handle without a valid tag names none.
  final List<RobotNamedIdentity> coordinators;

  const RobotLinksInConflict(this.coordinators);

  /// The aliases of [coordinators], in their order.
  List<String> get aliases => [for (final each in coordinators) each.alias];

  @override
  bool operator ==(Object other) {
    if (other is! RobotLinksInConflict ||
        other.coordinators.length != coordinators.length) {
      return false;
    }
    for (var i = 0; i < coordinators.length; i++) {
      if (other.coordinators[i] != coordinators[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(coordinators);
}

/// A coordinator a tag of the note of the words names, for a robot in conflict (#345): the alias the tag gives, and the coordinator of the embedded list only when the list gives that alias, on the robot's network, the very identity of the tag, compared by its full SHA-256 (security review of PR 350, R2); an alias the list does not have, or whose identity there is another one (changed, or written wrong), has none, and is shown as the note gives it.
final class RobotNamedIdentity {
  final String alias;
  final Coordinator? verified;

  const RobotNamedIdentity(this.alias, this.verified);

  @override
  bool operator ==(Object other) =>
      other is RobotNamedIdentity &&
      other.alias == alias &&
      other.verified?.shortAlias == verified?.shortAlias;

  @override
  int get hashCode => Object.hash(alias, verified?.shortAlias);

  @override
  String toString() => 'RobotNamedIdentity($alias, ${verified != null})';
}

/// The handle of the link of an unbound robot has no valid identity tag in a note that gave it, or two notes gave it two identities, so that it names nobody: no binding, and the robot is never looked up elsewhere.
final class RobotLinkWithoutIdentity extends RobotNoteLinks {
  const RobotLinkWithoutIdentity();

  @override
  bool operator ==(Object other) => other is RobotLinkWithoutIdentity;

  @override
  int get hashCode => (RobotLinkWithoutIdentity).hashCode;
}

/// The link of an unbound robot names an alias the embedded list no longer has, or that has no onion address on the link's network: no binding, and the robot is never looked up elsewhere.
final class RobotLinkCoordinatorGone extends RobotNoteLinks {
  /// The alias the link's tag gives.
  final String alias;

  /// A link says the robot's trade is in progress (#345).
  final bool open;

  const RobotLinkCoordinatorGone(this.alias, {this.open = false});

  @override
  bool operator ==(Object other) =>
      other is RobotLinkCoordinatorGone &&
      other.alias == alias &&
      other.open == open;

  @override
  int get hashCode => Object.hash(alias, open);
}

/// The link of an unbound robot names an alias the embedded list now gives an identity of another full hash (another server, node or Nostr key): no binding, no automatic read; the robot is shown as on a device that kept its records, its coordinator « changed ».
final class RobotLinkCoordinatorChanged extends RobotNoteLinks {
  final String alias;

  /// The coordinator of that alias as the list gives it now.
  final Coordinator listed;

  /// A link says the robot's trade is in progress (#345).
  final bool open;

  const RobotLinkCoordinatorChanged(
    this.alias,
    this.listed, {
    this.open = false,
  });

  @override
  bool operator ==(Object other) =>
      other is RobotLinkCoordinatorChanged &&
      other.alias == alias &&
      other.listed.shortAlias == listed.shortAlias &&
      other.open == open;

  @override
  int get hashCode => Object.hash(alias, open);
}

/// The link of an unbound robot names a coordinator of the other network than its key's: no binding from this network's keys.
final class RobotLinkOnOtherNetwork extends RobotNoteLinks {
  /// The network of the coordinator the link names.
  final RobosatsNetwork network;

  const RobotLinkOnOtherNetwork(this.network);

  @override
  bool operator ==(Object other) =>
      other is RobotLinkOnOtherNetwork && other.network == network;

  @override
  int get hashCode => network.hashCode;
}

/// The links of an unbound robot name one coordinator of the embedded list, with the very identity the binding recorded: the robot is bound again to [identity], before any request.
final class RobotLinkToBind extends RobotNoteLinks {
  final CoordinatorIdentity identity;

  /// The tag of [identity] the links carry.
  final WordsNoteCoordinator tag;

  const RobotLinkToBind(this.identity, this.tag);

  @override
  bool operator ==(Object other) =>
      other is RobotLinkToBind &&
      other.identity == identity &&
      other.tag == tag;

  @override
  int get hashCode => Object.hash(identity, tag);
}

/// The robot is bound, and links name it with the identity of its binding, or with another one ([others]): its binding stays what it is, as every binding does.
final class RobotLinkBound extends RobotNoteLinks {
  /// A link with the binding's identity produced the binding: it was bound again from a note.
  final bool restored;

  /// That binding's coordinator answered `RobotUnknown`: it is set aside, with no more automatic reads and never a first contact.
  final bool setAside;

  /// A link with the binding's identity says its trade is in progress.
  final bool open;

  /// This device saw the robot without an active order.
  final bool seenClosed;

  /// A link names the robot with another handle or identity than its binding's, but a link set aside when the robot, placed at several coordinators, was bound at the one that alone knew it (#349).
  final bool others;

  const RobotLinkBound({
    required this.restored,
    required this.setAside,
    required this.open,
    required this.seenClosed,
    required this.others,
  });

  /// Whether the robot may be read at its coordinator in the background: bound again from a note, not seen without an active order and not set aside, whatever its links say of its trade (#365: since the history after a restore, a robot the note does not mark in progress is read too, its last order with it); `WordsNoteBindings` also leaves out a robot that has a trade record.
  bool get readInBackground => restored && !seenClosed && !setAside;

  @override
  bool operator ==(Object other) =>
      other is RobotLinkBound &&
      other.restored == restored &&
      other.setAside == setAside &&
      other.open == open &&
      other.seenClosed == seenClosed &&
      other.others == others;

  @override
  int get hashCode => Object.hash(restored, setAside, open, seenClosed, others);
}
