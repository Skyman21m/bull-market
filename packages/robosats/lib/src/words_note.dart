import 'dart:convert';
import 'dart:math';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/src/coordinator/nostr_relay.dart';
import 'package:robosats/src/coordinator/robosats_network.dart';
import 'package:robosats/src/nostr/gift_unwrap.dart';
import 'package:robosats/src/nostr/gift_wrap.dart';
import 'package:robosats/src/nostr/nip44.dart';
import 'package:robosats/src/nostr/nostr_event.dart';
import 'package:robosats/src/nostr_key_pair.dart';
import 'package:robosats/src/robosats_failure.dart';

/// The note of the words (#81): this app's own Nostr note, under keys drawn from the wallet's words, that says the number of the last internal Garage Key and, for every robot of the wallet's keys, the coordinator it is bound to, as the binding recorded it, and whether its trade is in progress.
///
/// The format is that of the design note `docs/design/garage-key-from-the-words.md` § 4, frozen with it (§ 9, step 4); the vectors of the design study are pinned byte for byte by `test/words_note_test.dart`.
/// - The rumor, kind [kind], authored by the note key N, unsigned: the tags `['d', 'garage-key-index']`, `['index', '<n>']`, one `['c', <handle>, <alias>, <hash>]` per coordinator identity the links name, sorted by handle, then by hash, and one `['r', <key>, <robot>, <handle>]` per link, with a fifth value `open` for a trade in progress, sorted by key as text, then by robot as a number; its content is spaces, as many as make its JSON exactly the size of its tier ([tiers]).
/// - The seal, kind 13 without tags, holds the rumor encrypted with NIP-44 from N to the recipient key V, signed by N; the wrap, kind 1059 with the one tag `['p', V]`, holds the seal encrypted from the wrap key W to V and is signed by W, not by a throwaway key: so it is read by `authors:[W]`, and nobody without the words can drown that read. The seal and the wrap are dated at random within the two days before, as [NostrGiftWrap] dates them.
///
/// Everything here is pure: no relay, no clock (the time and the randomness are parameters), nothing logged; the keys are never printed.
abstract final class WordsNote {
  /// The kind of the rumor: application-specific data (NIP-78), as the recovery note of a Garage Key.
  static const int kind = 30078;

  /// The value of the rumor's first tag, `d`.
  static const String dTagValue = 'garage-key-index';

  /// The fifth value of a link whose trade the writer knows to be in progress.
  static const String openMark = 'open';

  /// The sizes, in bytes of its JSON, a rumor is padded to: the smallest that holds every link, the last being the largest whose wrap (55,121 bytes) stays within the 65,536 bytes a coordinator's relay accepts (`docker/strfry/strfry.conf:21`, commit babf62e).
  static const List<int> tiers = [4096, 8192, 16384, 28672];

  /// The largest key number, robot index and `index` of a note: 2^31−1, the last hardened index.
  static const int maxIndex = 0x7fffffff;

  /// The longest event the reader decodes, in UTF-16 code units of its JSON: the largest event a coordinator's relay of the reference takes; a longer one is refused before it is decoded.
  static const int maxEventLength = 65536;

  /// How many events one call of [readAll] looks at, at most, duplicates and refused ones included: the bound of one relay's answer, as for the recovery note.
  static const int maxEvents = 1000;

  static final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]{0,9})$');
  static final RegExp _externalKey = RegExp(r'^x[0-9a-f]{16}$');
  static final RegExp _handle = RegExp(r'^[0-9a-f]{16}$');
  static final RegExp _hash = RegExp(r'^[0-9a-f]{64}$');

  /// Printable ASCII but space, `"` and `\`, 1 to 32 characters.
  static final RegExp _alias = RegExp(r'^[\x21\x23-\x5b\x5d-\x7e]{1,32}$');

  /// Whether [content] says something a restore would lose: a link, or an internal Garage Key above 0. A note that does not is never written (review C4 of the design study).
  static bool shouldWrite(WordsNoteContent content) =>
      content.index > 0 || content.links.isNotEmpty;

  /// What a note of [content] written at [createdAt] (Unix seconds) holds: every link, padded to the smallest of [tiers] that holds them, or, beyond the last tier, the window of the design note.
  ///
  /// The window: every link marked open first, then the others, internal Garage Keys from the highest number down, then the external keys in the order of their `x` reference as text, highest first, and in each key robots from the highest index down (two links of one robot, in conflict, by handle); the links are added in that order and the writer stops at the first that does not fit in the last tier, the identity tag it needs counted with it. The identities no kept link names are not written.
  static WordsNoteLayout layout(
    WordsNoteContent content, {
    required int createdAt,
  }) {
    final byHandle = <String, List<WordsNoteCoordinator>>{};
    for (final coordinator in content.coordinators) {
      final same = byHandle.putIfAbsent(coordinator.handle, () => []);
      if (!same.contains(coordinator)) same.add(coordinator);
    }
    final links = _deduplicated(content.links);
    for (final link in links) {
      if (!byHandle.containsKey(link.handle)) {
        throw ArgumentError('a link names an identity the note is not given');
      }
    }
    var length = _bareLength(content.index, createdAt);
    final kept = <WordsNoteLink>[];
    final named = <String>{};
    for (final link in windowOrder(links)) {
      var added = _tagLength(link.tag) + 1;
      if (!named.contains(link.handle)) {
        for (final coordinator in byHandle[link.handle] ?? const []) {
          added += _tagLength(coordinator.tag) + 1;
        }
      }
      if (length + added > tiers.last) break;
      length += added;
      kept.add(link);
      named.add(link.handle);
    }
    final tier = tiers.firstWhere((size) => size >= length);
    final coordinators = [for (final handle in named) ...?byHandle[handle]]
      ..sort(_byHandleThenHash);
    kept.sort(_byTagOrder);
    return WordsNoteLayout._(
      index: content.index,
      tier: tier,
      unpaddedLength: length,
      coordinators: List.unmodifiable(coordinators),
      links: List.unmodifiable(kept),
      complete: kept.length == links.length,
    );
  }

  /// The smallest of [tiers] that holds every link of [content], or `null` when they need the window.
  static int? tierOf(WordsNoteContent content, {required int createdAt}) {
    final written = layout(content, createdAt: createdAt);
    return written.complete ? written.tier : null;
  }

  /// The note of [content] by [keys], written at [now], ready to publish: the rumor dated [now] rounded down to the second, padded to its tier, sealed by N and wrapped by W for V.
  ///
  /// [random] is [Random.secure] in the app: the NIP-44 nonces, the signatures' aux and the dates of the seal and the wrap, drawn in the order of [NostrGiftWrap.wrapSignedBy].
  /// The caller decides whether to write it at all ([shouldWrite]); nothing here reads a clock or logs.
  static OutgoingWordsNote compose(
    WordsNoteKeys keys,
    WordsNoteContent content, {
    required DateTime now,
    required Random random,
  }) {
    final nowSeconds = (now.millisecondsSinceEpoch / 1000).floor();
    final written = layout(content, createdAt: nowSeconds);
    return OutgoingWordsNote._(
      wrapRumor(
        keys,
        rumorOf(keys, written, createdAt: nowSeconds),
        nowSeconds: nowSeconds,
        random: random,
      ),
      written,
    );
  }

  /// The rumor of [written], dated [createdAt], padded to its tier with spaces in its content, or unpadded when [padded] is false (for the tests of the sizes).
  ///
  /// A [StateError] when the padded rumor is not exactly its tier's size: a bug of the arithmetic, never a note of another size.
  @internal
  static NostrEvent rumorOf(
    WordsNoteKeys keys,
    WordsNoteLayout written, {
    required int createdAt,
    bool padded = true,
  }) {
    final tags = written.tags;
    NostrEvent rumor(String content) => NostrEvent.rumor(
      kind: kind,
      content: content,
      createdAt: createdAt,
      tags: tags,
      pubkey: keys._note.publicKeyHex,
    );
    final bare = rumor('');
    final bareLength = utf8.encode(bare.toJson()).length;
    if (bareLength != written.unpaddedLength) {
      throw StateError('the rumor is not the length its layout counted');
    }
    if (!padded) return bare;
    final full = rumor(' ' * (written.tier - bareLength));
    if (utf8.encode(full.toJson()).length != written.tier) {
      throw StateError('the padded rumor is not the size of its tier');
    }
    return full;
  }

  /// [rumor] sealed by N and wrapped by W for V, at [nowSeconds].
  @internal
  static NostrEvent wrapRumor(
    WordsNoteKeys keys,
    NostrEvent rumor, {
    required int nowSeconds,
    required Random random,
  }) => NostrGiftWrap.wrapSignedBy(
    rumor,
    keys._note,
    keys._recipient.publicKeyHex,
    signer: keys._wrap,
    nowSeconds: nowSeconds,
    random: random,
  );

  /// The order in which links are kept beyond the last tier (see [layout]).
  @visibleForTesting
  static List<WordsNoteLink> windowOrder(Iterable<WordsNoteLink> links) =>
      [...links]..sort(_byWindowOrder);

  /// The note [event] holds, the JSON text of one event a relay gave, read with [keys], or the check that refused it.
  ///
  /// The checks, each before the next (design note § 4, « Reading »): at most [maxEventLength] code units, before any decoding; a JSON object of kind 1059 whose `pubkey` is W; its id recomputed and its BIP-340 signature by W; exactly one `p` tag, which names V, any other tag ignored; its content decrypted from W to V; the seal of kind 13, without tags, whose `pubkey` is N, then its id and signature by N; the rumor decrypted from N to V, its `pubkey` N, kind [kind], every tag a list of strings, its first tag `['d', 'garage-key-index']`, its first `index` tag a canonical decimal up to [maxIndex]. Then, the note kept, a tag that does not read is skipped alone ([WordsNoteReading]).
  static Result<WordsNoteReading, WordsNoteRefusal> read(
    WordsNoteKeys keys,
    String event,
  ) => _Reader(keys).read(event);

  /// The notes among [events], the JSON texts of the events one relay answered, read with [keys]: each as [read] reads it, duplicates dropped, at most [maxEvents] looked at, the refused ones left out without a word.
  ///
  /// The two conversation keys of V are computed once for the call.
  /// [onRefusal], when given, is told the check that refused each event left out, a duplicate excepted, so that a caller can count the refusals by type (the P2P log, #81); it changes nothing of what is read.
  static List<WordsNoteReading> readAll(
    WordsNoteKeys keys,
    Iterable<String> events, {
    void Function(WordsNoteRefusal refusal)? onRefusal,
  }) {
    final reader = _Reader(keys);
    final seen = <String>{};
    final notes = <WordsNoteReading>[];
    var looked = 0;
    for (final text in events) {
      if (looked == maxEvents) break;
      looked++;
      if (text.length > maxEventLength) {
        onRefusal?.call(const WordsNoteTooLong());
        continue;
      }
      if (!seen.add(text)) continue;
      switch (reader.read(text)) {
        case Ok(:final value):
          notes.add(value);
        case Err(:final failure):
          onRefusal?.call(failure);
      }
    }
    return notes;
  }

  /// The union of [readings], with no clock: the largest `index`; the identities of every reading, a handle that two readings give two different contents naming nobody; every link of every reading, a link open when one reading says so. A robot named with two handles keeps both links, a conflict ([WordsNoteReading.conflicts]). `null` when [readings] is empty.
  static WordsNoteReading? merge(Iterable<WordsNoteReading> readings) {
    final all = [...readings];
    if (all.isEmpty) return null;
    final contents = <String, Set<WordsNoteCoordinator>>{};
    for (final reading in all) {
      for (final MapEntry(key: handle, value: coordinator)
          in reading.coordinators.entries) {
        contents.putIfAbsent(handle, () => {}).add(coordinator);
      }
    }
    return WordsNoteReading._(
      index: all.map((reading) => reading.index).reduce(max),
      coordinators: _uniqueByHandle(contents),
      links: _deduplicated([for (final reading in all) ...reading.links])
        ..sort(_byTagOrder),
    );
  }

  static Map<String, WordsNoteCoordinator> _uniqueByHandle(
    Map<String, Set<WordsNoteCoordinator>> contents,
  ) {
    final handles = contents.keys.toList()..sort();
    return Map.unmodifiable({
      for (final handle in handles)
        if (contents[handle] case final same? when same.length == 1)
          handle: same.single,
    });
  }

  /// One link per key, robot and handle, open when one of them is.
  static List<WordsNoteLink> _deduplicated(Iterable<WordsNoteLink> links) {
    final byIdentity = <(String, int, String), WordsNoteLink>{};
    for (final link in links) {
      final identity = (link.key, link.robot, link.handle);
      final known = byIdentity[identity];
      byIdentity[identity] = known == null || link.open ? link : known;
    }
    return byIdentity.values.toList();
  }

  /// The length of the JSON of a rumor with only its `d` and `index` tags and an empty content: its pubkey and id are 64 characters whatever they are.
  static int _bareLength(int index, int createdAt) => utf8
      .encode(
        NostrEvent.stringify({
          'created_at': createdAt,
          'content': '',
          'tags': [
            ['d', dTagValue],
            ['index', '$index'],
          ],
          'kind': kind,
          'pubkey': '0' * 64,
          'id': '0' * 64,
        }),
      )
      .length;

  static int _tagLength(List<String> tag) =>
      utf8.encode(NostrEvent.stringify(tag)).length;

  static int _byHandleThenHash(WordsNoteCoordinator a, WordsNoteCoordinator b) {
    final byHandle = a.handle.compareTo(b.handle);
    if (byHandle != 0) return byHandle;
    final byHash = a.hash.compareTo(b.hash);
    return byHash != 0 ? byHash : a.alias.compareTo(b.alias);
  }

  /// The order of the `r` tags: by key as text (code units), then by robot as a number, then by handle.
  static int _byTagOrder(WordsNoteLink a, WordsNoteLink b) {
    final byKey = a.key.compareTo(b.key);
    if (byKey != 0) return byKey;
    final byRobot = a.robot.compareTo(b.robot);
    return byRobot != 0 ? byRobot : a.handle.compareTo(b.handle);
  }

  static int _byWindowOrder(WordsNoteLink a, WordsNoteLink b) {
    if (a.open != b.open) return a.open ? -1 : 1;
    if (a.isExternal != b.isExternal) return a.isExternal ? 1 : -1;
    final byKey = a.isExternal
        ? b.key.compareTo(a.key)
        : int.parse(b.key).compareTo(int.parse(a.key));
    if (byKey != 0) return byKey;
    final byRobot = b.robot.compareTo(a.robot);
    return byRobot != 0 ? byRobot : a.handle.compareTo(b.handle);
  }

  /// Whether [text] is a canonical decimal from 0 to [maxIndex].
  static bool _isIndex(String text) =>
      _decimal.hasMatch(text) && int.parse(text) <= maxIndex;

  static bool _isKey(String text) =>
      _externalKey.hasMatch(text) || _isIndex(text);
}

/// The three keys of the note of the words, all from the note key N that `packages/secrets` derives from the words (`secret.derive.wordsNoteKey`): N signs the seal and encrypts the rumor to V, W = HMAC-SHA256(N, [wrapLabel]) signs and encrypts the wrap, V = HMAC-SHA256(N, [recipientLabel]) receives it (design note § 4, « Its keys »).
///
/// Key material: whoever holds them reads and writes the note. Their secrets never leave this object, and it prints nothing.
@immutable
final class WordsNoteKeys {
  /// The text W's HMAC is keyed by N over. Frozen with the format.
  static const String wrapLabel = 'garage-key-index/wrap/v1';

  /// The text V's HMAC is keyed by N over. Frozen with the format.
  static const String recipientLabel = 'garage-key-index/recipient/v1';

  final NostrKeyPair _note;
  final NostrKeyPair _wrap;
  final NostrKeyPair _recipient;

  const WordsNoteKeys._(this._note, this._wrap, this._recipient);

  /// The keys of the note key [noteKey], 32 bytes: an [ArgumentError] for another length, and a hard failure, a [StateError], when N, W or V is not a secp256k1 secret (zero or not below the curve's order, a chance below 2^-127 for each), never other keys in their place.
  factory WordsNoteKeys.fromNoteKey(List<int> noteKey) {
    if (noteKey.length != 32) {
      throw ArgumentError('the note key is 32 bytes');
    }
    List<int> labelled(String label) =>
        Hmac(sha256, noteKey).convert(utf8.encode(label)).bytes;
    return WordsNoteKeys._(
      NostrKeyPair.fromSecretKey(noteKey),
      NostrKeyPair.fromSecretKey(labelled(wrapLabel)),
      NostrKeyPair.fromSecretKey(labelled(recipientLabel)),
    );
  }

  /// W's x-only public key, the author of every wrap: what a read asks relays for (`authors:[W]`).
  String get wrapPublicKeyHex => _wrap.publicKeyHex;

  /// V's x-only public key, the one `p` tag of every wrap.
  String get recipientPublicKeyHex => _recipient.publicKeyHex;

  /// N's x-only public key, which appears only inside the seal, encrypted to V: for the package and its tests.
  @internal
  String get notePublicKeyHex => _note.publicKeyHex;

  @override
  String toString() => 'WordsNoteKeys(•••)';
}

/// A coordinator as the note names it: its alias and the SHA-256 of its whole identity, whose first 16 characters are the handle its links carry.
///
/// The handle only joins a link to its identity; a link binds again only when the full [hash] is the one the embedded list of the reading version gives that alias.
@immutable
final class WordsNoteCoordinator {
  /// The first value of the identity's serialization. Frozen with the format.
  static const String label = 'garage-key-index/coordinator/v1';

  /// The coordinator's short alias: 1 to 32 printable ASCII characters but space, `"` and `\`.
  final String alias;

  /// The SHA-256 of the identity's serialization, 64 lowercase hexadecimal characters.
  final String hash;

  WordsNoteCoordinator._(this.alias, this.hash);

  /// An identity tag as a note gives it: an [ArgumentError] for an alias or a hash of another form.
  factory WordsNoteCoordinator({required String alias, required String hash}) {
    if (!WordsNote._alias.hasMatch(alias) || !WordsNote._hash.hasMatch(hash)) {
      throw ArgumentError('not an identity of the note');
    }
    return WordsNoteCoordinator._(alias, hash);
  }

  /// The identity a binding recorded: the SHA-256 of the compact JSON `["garage-key-index/coordinator/v1", <network>, <alias>, <onion>, [<node keys>], <Nostr key>]`, as `JSON.stringify` writes it.
  ///
  /// Its conventions (design note § 4, « The coordinator, as the binding recorded it »): the network written `mainnet` or `testnet`; the onion origin exactly as the binding holds it (`http://`, the 56 characters and `.onion`, no trailing slash, the list's case); the node keys and the Nostr key in hexadecimal as the list writes them, the node keys sorted by code unit, an empty list staying `[]`. The caller passes the fields of a `CoordinatorIdentity` of the P2P feature, never raw columns.
  factory WordsNoteCoordinator.ofIdentity({
    required RobosatsNetwork network,
    required String alias,
    required String onion,
    required Iterable<String> nodeKeys,
    required String nostrKey,
  }) => WordsNoteCoordinator(
    alias: alias,
    hash: hex.encode(
      sha256
          .convert(
            utf8.encode(
              NostrEvent.stringify([
                label,
                network.name,
                alias,
                onion,
                [...nodeKeys]..sort(),
                nostrKey,
              ]),
            ),
          )
          .bytes,
    ),
  );

  /// The first 16 characters of [hash], which the links carry.
  String get handle => hash.substring(0, 16);

  /// The tag `['c', <handle>, <alias>, <hash>]`.
  List<String> get tag => ['c', handle, alias, hash];

  @override
  bool operator ==(Object other) =>
      other is WordsNoteCoordinator &&
      other.alias == alias &&
      other.hash == hash;

  @override
  int get hashCode => Object.hash(alias, hash);

  @override
  String toString() => 'WordsNoteCoordinator($alias, $handle)';
}

/// One robot of the wallet's keys and the coordinator it is bound to: `['r', <key>, <robot>, <handle>]`, with `open` when its trade is in progress.
@immutable
final class WordsNoteLink {
  /// The canonical decimal number of an internal Garage Key, or `x` and the first 16 lowercase hexadecimal characters of the `GarageKeyFingerprint` of an external one.
  final String key;

  /// The robot's index, 0 to [WordsNote.maxIndex].
  final int robot;

  /// The handle of the coordinator identity it is bound to.
  final String handle;

  /// Whether the writer knew its trade to be in progress.
  final bool open;

  const WordsNoteLink._(this.key, this.robot, this.handle, this.open);

  /// A link whose [key] is already in its text form: an [ArgumentError] for a key, a robot or a handle of another form.
  factory WordsNoteLink({
    required String key,
    required int robot,
    required String handle,
    bool open = false,
  }) {
    if (!WordsNote._isKey(key) ||
        robot < 0 ||
        robot > WordsNote.maxIndex ||
        !WordsNote._handle.hasMatch(handle)) {
      throw ArgumentError('not a link of the note');
    }
    return WordsNoteLink._(key, robot, handle, open);
  }

  /// A link of robot [robot] of the internal Garage Key [keyIndex], bound to [coordinator].
  factory WordsNoteLink.internal(
    int keyIndex,
    int robot,
    WordsNoteCoordinator coordinator, {
    bool open = false,
  }) {
    if (keyIndex < 0 || keyIndex > WordsNote.maxIndex) {
      throw ArgumentError('not an internal Garage Key');
    }
    return WordsNoteLink(
      key: '$keyIndex',
      robot: robot,
      handle: coordinator.handle,
      open: open,
    );
  }

  /// A link of robot [robot] of the external Garage Key whose `GarageKeyFingerprint` is [fingerprintHex], 64 lowercase hexadecimal characters, bound to [coordinator].
  factory WordsNoteLink.external(
    String fingerprintHex,
    int robot,
    WordsNoteCoordinator coordinator, {
    bool open = false,
  }) {
    if (!WordsNote._hash.hasMatch(fingerprintHex)) {
      throw ArgumentError('not a Garage Key fingerprint');
    }
    return WordsNoteLink(
      key: 'x${fingerprintHex.substring(0, 16)}',
      robot: robot,
      handle: coordinator.handle,
      open: open,
    );
  }

  /// Whether [key] is an external Garage Key's.
  bool get isExternal => key.startsWith('x');

  /// The tag `['r', <key>, <robot>, <handle>]`, with `open` when [open].
  List<String> get tag => [
    'r',
    key,
    '$robot',
    handle,
    if (open) WordsNote.openMark,
  ];

  @override
  bool operator ==(Object other) =>
      other is WordsNoteLink &&
      other.key == key &&
      other.robot == robot &&
      other.handle == handle &&
      other.open == open;

  @override
  int get hashCode => Object.hash(key, robot, handle, open);

  @override
  String toString() =>
      'WordsNoteLink($key, $robot, $handle${open ? ', open' : ''})';
}

/// What a device would write: the number of its last internal Garage Key, its links, and the identities they name.
@immutable
final class WordsNoteContent {
  /// The number of the last internal Garage Key, 0 to [WordsNote.maxIndex].
  final int index;

  /// The identities the links name; two of one handle are both written, and the reader keeps neither.
  final List<WordsNoteCoordinator> coordinators;

  /// The links; one of the same key, robot and handle as another counts once, open when either is.
  final List<WordsNoteLink> links;

  /// An [ArgumentError] for an [index] out of range; [WordsNote.layout] refuses a link whose handle none of [coordinators] has.
  WordsNoteContent({
    required this.index,
    Iterable<WordsNoteCoordinator> coordinators = const [],
    Iterable<WordsNoteLink> links = const [],
  }) : coordinators = List.unmodifiable(coordinators),
       links = List.unmodifiable(links) {
    if (index < 0 || index > WordsNote.maxIndex) {
      throw ArgumentError('not an internal Garage Key');
    }
  }

  @override
  String toString() =>
      'WordsNoteContent($index, ${coordinators.length} identities, ${links.length} links)';
}

/// What a note holds once laid out ([WordsNote.layout]): its tier, its tags in their order, and whether every link fits.
@immutable
final class WordsNoteLayout {
  final int index;

  /// The size of the padded rumor, one of [WordsNote.tiers].
  final int tier;

  /// The size of the rumor's JSON with an empty content.
  final int unpaddedLength;

  /// The identities written, by handle, then by hash.
  final List<WordsNoteCoordinator> coordinators;

  /// The links written, in the order of their tags.
  final List<WordsNoteLink> links;

  /// Whether every link of the content was written; otherwise the window kept [links].
  final bool complete;

  const WordsNoteLayout._({
    required this.index,
    required this.tier,
    required this.unpaddedLength,
    required this.coordinators,
    required this.links,
    required this.complete,
  });

  /// The rumor's tags, in their fixed order.
  List<List<String>> get tags => [
    ['d', WordsNote.dTagValue],
    ['index', '$index'],
    for (final coordinator in coordinators) coordinator.tag,
    for (final link in links) link.tag,
  ];

  @override
  String toString() =>
      'WordsNoteLayout($tier, ${links.length} links${complete ? '' : ', windowed'})';
}

/// A note of the words written, ready to publish: one `["EVENT", <wrap>]`.
///
/// It prints nothing of the event, whose author W is a lasting pseudonym of the wallet.
@immutable
final class OutgoingWordsNote implements NostrRelayPublication {
  final NostrEvent _wrap;

  /// What the note holds.
  final WordsNoteLayout layout;

  const OutgoingWordsNote._(this._wrap, this.layout);

  /// The gift wrap, for the tests.
  @visibleForTesting
  NostrEvent get wrap => _wrap;

  @override
  List<String> get relayMessages =>
      List.unmodifiable(['["EVENT",${_wrap.toJson()}]']);

  @override
  List<String> get eventIds => List.unmodifiable([_wrap.id]);

  @override
  String toString() => 'OutgoingWordsNote';
}

/// What one note says once read: the number of the last internal Garage Key, the identities whose tags read (one content per handle), and every link that reads, whether or not its handle names an identity.
@immutable
final class WordsNoteReading {
  final int index;

  /// The identities by handle, sorted by handle: a handle that two tags give two different contents is not here.
  final Map<String, WordsNoteCoordinator> coordinators;

  /// The links, by key as text, then robot, then handle; one per key, robot and handle.
  final List<WordsNoteLink> links;

  WordsNoteReading._({
    required this.index,
    required Map<String, WordsNoteCoordinator> coordinators,
    required List<WordsNoteLink> links,
  }) : coordinators = Map.unmodifiable(coordinators),
       links = List.unmodifiable(links);

  /// The robots named with more than one handle, each with its handles sorted: no link of theirs names « the » coordinator.
  List<WordsNoteConflict> get conflicts {
    final handles = <(String, int), List<String>>{};
    for (final link in links) {
      handles.putIfAbsent((link.key, link.robot), () => []).add(link.handle);
    }
    return [
      for (final MapEntry(key: (key, robot), value: named) in handles.entries)
        if (named.toSet().length > 1)
          WordsNoteConflict._(key, robot, (named.toSet().toList()..sort())),
    ];
  }

  /// What the note alone says of each link, against the embedded list of the reading version, [hashInList] giving the full hash of the identity that list gives an alias on the note's network, or `null` when it has none.
  ///
  /// In this order: a robot named with two handles is a conflict; a handle without a valid identity tag names nobody; an alias the list no longer has binds nothing; an alias the list gives another identity is a coordinator changed; otherwise the link may bind. What the device itself holds (its own bindings, on both networks) is the caller's to add.
  List<(WordsNoteLink, WordsNoteVerdict)> verdicts(
    String? Function(String alias) hashInList,
  ) {
    final conflicted = {
      for (final conflict in conflicts) (conflict.key, conflict.robot),
    };
    return [
      for (final link in links)
        (
          link,
          switch (coordinators[link.handle]) {
            _ when conflicted.contains((link.key, link.robot)) =>
              WordsNoteVerdict.conflict,
            null => WordsNoteVerdict.noIdentity,
            final WordsNoteCoordinator coordinator => switch (hashInList(
              coordinator.alias,
            )) {
              null => WordsNoteVerdict.aliasNotInList,
              final hash when hash != coordinator.hash =>
                WordsNoteVerdict.coordinatorChanged,
              _ => WordsNoteVerdict.bind,
            },
          },
        ),
    ];
  }

  @override
  String toString() =>
      'WordsNoteReading($index, ${coordinators.length} identities, ${links.length} links)';
}

/// A robot that the links name with more than one handle.
@immutable
final class WordsNoteConflict {
  final String key;
  final int robot;
  final List<String> handles;

  WordsNoteConflict._(this.key, this.robot, List<String> handles)
    : handles = List.unmodifiable(handles);

  @override
  bool operator ==(Object other) =>
      other is WordsNoteConflict &&
      other.key == key &&
      other.robot == robot &&
      other.handles.join(',') == handles.join(',');

  @override
  int get hashCode => Object.hash(key, robot, handles.join(','));

  @override
  String toString() => 'WordsNoteConflict($key, $robot, $handles)';
}

/// What a link of a note may do on a device, as far as the note and the embedded list say ([WordsNoteReading.verdicts]).
enum WordsNoteVerdict {
  /// The identity its handle names is the one the list gives that alias: the binding may be written again.
  bind,

  /// The robot is named with two handles: no binding, no read of the app's own accord.
  conflict,

  /// Its handle names no valid identity tag: no binding, and the robot is never looked up elsewhere.
  noIdentity,

  /// The list of the reading version no longer has the alias: no binding.
  aliasNotInList,

  /// The list gives the alias an identity of another hash: no binding and no automatic read.
  coordinatorChanged,
}

/// The reader of one set of keys: the two conversation keys of V computed once.
final class _Reader {
  final WordsNoteKeys _keys;
  final List<int> _fromWrap;
  final List<int> _fromNote;

  _Reader(this._keys)
    : _fromWrap = _keys._recipient.conversationKeyWith(
        _keys._wrap.publicKeyHex,
      ),
      _fromNote = _keys._recipient.conversationKeyWith(
        _keys._note.publicKeyHex,
      );

  Result<WordsNoteReading, WordsNoteRefusal> read(String text) {
    // 1. The size, before any decoding.
    if (text.length > WordsNote.maxEventLength) {
      return const Err(WordsNoteTooLong());
    }
    // 2. A JSON object of kind 1059 whose author is W.
    final wrap = _object(text);
    if (wrap == null ||
        wrap['kind'] != NostrGiftWrap.giftWrapKind ||
        wrap['pubkey'] != _keys._wrap.publicKeyHex) {
      return const Err(WordsNoteNotAWrapOfW());
    }
    // 3. Its id and its signature by W.
    if (!NostrGiftUnwrap.verifies(wrap)) {
      return const Err(WordsNoteWrapSignature());
    }
    // 4. One `p` tag, naming V; every other tag ignored. The tags are lists of strings since check 3.
    final recipients = [
      for (final tag in wrap['tags'] as List<Object?>)
        if (tag is List<Object?> && tag.isNotEmpty && tag[0] == 'p') tag,
    ];
    if (recipients.length != 1 ||
        recipients.single.length < 2 ||
        recipients.single[1] != _keys._recipient.publicKeyHex) {
      return const Err(WordsNoteWrapRecipient());
    }
    // 5. The seal, decrypted from W to V.
    final seal = _decrypted(wrap['content'], _fromWrap);
    if (seal == null) return const Err(WordsNoteWrapUndecryptable());
    // 6. The seal of N: kind 13, no tags, N's, before its signature; then its id and signature.
    final sealTags = seal['tags'];
    if (seal['kind'] != NostrGiftWrap.sealKind ||
        sealTags is! List<Object?> ||
        sealTags.isNotEmpty ||
        seal['pubkey'] != _keys._note.publicKeyHex) {
      return const Err(WordsNoteSealNotOfN());
    }
    if (!NostrGiftUnwrap.verifies(seal)) {
      return const Err(WordsNoteSealSignature());
    }
    // 7. The rumor, decrypted from N to V, and what makes it a note.
    final rumor = _decrypted(seal['content'], _fromNote);
    if (rumor == null) return const Err(WordsNoteRumorUndecryptable());
    final tags = _noteTags(rumor, _keys._note.publicKeyHex);
    if (tags == null) return const Err(WordsNoteRumorNotANote());
    final index = _firstIndex(tags);
    if (index == null) return const Err(WordsNoteRumorNotANote());
    // 8. The tags that read, each alone.
    return Ok(_readingOf(index, tags));
  }

  /// The rumor's tags when its author is N and its kind, tags and first tag are a note's, or `null`.
  static List<List<String>>? _noteTags(
    Map<String, Object?> rumor,
    String notePublicKeyHex,
  ) {
    if (rumor['pubkey'] != notePublicKeyHex ||
        rumor['kind'] != WordsNote.kind) {
      return null;
    }
    final rawTags = rumor['tags'];
    if (rawTags is! List<Object?>) return null;
    final tags = <List<String>>[];
    for (final tag in rawTags) {
      if (tag is! List<Object?> || tag.any((value) => value is! String)) {
        return null;
      }
      tags.add(tag.cast<String>());
    }
    if (tags.isEmpty ||
        tags.first.length != 2 ||
        tags.first[0] != 'd' ||
        tags.first[1] != WordsNote.dTagValue) {
      return null;
    }
    return tags;
  }

  /// The value of the first tag named `index`, when it is a canonical decimal up to [WordsNote.maxIndex], or `null`.
  static int? _firstIndex(List<List<String>> tags) {
    for (final tag in tags) {
      if (tag.isNotEmpty && tag[0] == 'index') {
        return tag.length > 1 && WordsNote._isIndex(tag[1])
            ? int.parse(tag[1])
            : null;
      }
    }
    return null;
  }

  static WordsNoteReading _readingOf(int index, List<List<String>> tags) {
    final contents = <String, Set<WordsNoteCoordinator>>{};
    final links = <WordsNoteLink>[];
    for (final tag in tags) {
      if (tag.isEmpty) continue;
      if (tag[0] == 'c' &&
          tag.length == 4 &&
          WordsNote._handle.hasMatch(tag[1]) &&
          WordsNote._alias.hasMatch(tag[2]) &&
          WordsNote._hash.hasMatch(tag[3]) &&
          tag[3].startsWith(tag[1])) {
        contents
            .putIfAbsent(tag[1], () => {})
            .add(WordsNoteCoordinator._(tag[2], tag[3]));
      }
    }
    for (final tag in tags) {
      if (tag.isEmpty ||
          tag[0] != 'r' ||
          (tag.length != 4 && tag.length != 5) ||
          !WordsNote._isKey(tag[1]) ||
          !WordsNote._isIndex(tag[2]) ||
          !WordsNote._handle.hasMatch(tag[3])) {
        continue;
      }
      links.add(
        WordsNoteLink._(
          tag[1],
          int.parse(tag[2]),
          tag[3],
          tag.length == 5 && tag[4] == WordsNote.openMark,
        ),
      );
    }
    return WordsNoteReading._(
      index: index,
      coordinators: WordsNote._uniqueByHandle(contents),
      links: WordsNote._deduplicated(links)..sort(WordsNote._byTagOrder),
    );
  }

  static Map<String, Object?>? _object(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  /// The JSON object [content] holds, encrypted with [conversationKey], or `null`.
  static Map<String, Object?>? _decrypted(
    Object? content,
    List<int> conversationKey,
  ) {
    if (content is! String) return null;
    try {
      return _object(Nip44.decrypt(content, conversationKey));
    } on FormatException {
      return null;
    }
  }
}
