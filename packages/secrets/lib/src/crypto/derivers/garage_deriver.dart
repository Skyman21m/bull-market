import 'dart:typed_data';

import 'package:bip85_entropy/bip85_entropy.dart' as bip85;
import 'package:meta/meta.dart';
import 'package:secrets/src/crypto/derivers/bip85_deriver.dart';
import 'package:secrets/src/crypto/exceptions.dart';
import 'package:secrets/src/domain/domain.dart';

/// The RoboSats Garage Keys of a secret, as BIP85 children. Reached as `Deriver.garage`.
///
/// A Garage Key is the first 32 bytes of the 64 bytes of BIP85 entropy at `m/83696968'/82796679'/0'/{network}'/{index}'`: BIP85's own branch, the application `82796679'` (« ROBO » in ASCII decimal), the purpose `0'` (a Garage Key, this layout), the network `0'` for mainnet and `1'` for testnet, and the index of the key, `0'` for the first. The path, the purpose and the truncation are frozen once a version that derives a key has shipped: a change gives other keys, so other robots. The application number and its purpose `0'` are reserved for this key; its purpose `1'` is the key of the note of the words (#81), [noteKey].
///
/// The path is built here from the enum and one integer, never from a caller's string, and checked before `bip85_entropy` sees it: that library accepts an unhardened step without a word, and its entropy is then an HMAC over a non-hardened child, which this deriver must never hand out.
final class GarageDeriver {
  @internal
  const GarageDeriver();

  /// BIP85's branch, the first step of every BIP85 path.
  static const _bip85Branch = 83696968;

  /// The application number, « ROBO » in ASCII decimal (82 79 66 79). Reserved.
  static const application = 82796679;

  /// The purpose of a Garage Key in this layout. Reserved.
  static const purpose = 0;

  /// The purpose of the key of the note of the words (#81, design note `docs/design/garage-key-from-the-words.md` § 4). Reserved.
  static const notePurpose = 1;

  /// The order of secp256k1: the key of the note must be a secret below it, and not zero.
  static final _curveOrder = BigInt.parse(
    'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
    radix: 16,
  );

  /// The first hardened child number: every step is below it once its hardening mark is read.
  static const _hardened = 0x80000000;

  /// The 64 bytes BIP85 gives for this application, of which a Garage Key keeps the first 32.
  static const _entropyLength = 64;

  /// The Garage Key of [secret] for [network] at [index].
  ///
  /// Refuses a secret with a passphrase: the words alone must give the key back, after a reinstall as on another device. The caller checks [index].
  GarageKeyMaterial key(
    Mnemonic secret, {
    required GarageKeySlot network,
    required int index,
  }) {
    if (secret.hasPassphrase) {
      throw const PassphraseUnsupported(
        'a Garage Key must come back from the words alone',
      );
    }
    return keyFromRoot(
      const Bip85Deriver().root(secret),
      network: network,
      index: index,
    );
  }

  /// [key], from a root already in hand.
  ///
  /// The seam the vectors are pinned through, as `Bip85Deriver.hexFromRoot`. Package-internal; the xprv never leaves `crypto/`.
  GarageKeyMaterial keyFromRoot(
    String xprv, {
    required GarageKeySlot network,
    required int index,
  }) => keyAtPath(xprv, path(network: network, index: index));

  /// The path of the Garage Key for [network] at [index].
  static String path({required GarageKeySlot network, required int index}) =>
      "m/$_bip85Branch'/$application'/$purpose'/${_networkNumber(network)}'/$index'";

  /// The key at [path], once [path] passed every check of a Garage Key path.
  ///
  /// Refuses with an [ArgumentError], before `bip85_entropy` is called, a path that is not `m` followed by exactly five steps, a step without its hardening mark or not in canonical decimal below 2^31, a branch other than BIP85's, another application, another purpose, or a network other than `0'` and `1'`. Only [keyFromRoot] passes a path; the tests pass malformed ones.
  @visibleForTesting
  GarageKeyMaterial keyAtPath(String xprv, String path) {
    final numbers = _hardenedSteps(path, 5);
    if (numbers[0] != _bip85Branch ||
        numbers[1] != application ||
        numbers[2] != purpose ||
        !const {0, 1}.contains(numbers[3])) {
      throw ArgumentError.value(path, 'path', 'not a Garage Key path');
    }
    return GarageKeyMaterial(
      Uint8List.fromList(
        _entropy(xprv, path).sublist(0, GarageKeyMaterial.lengthInBytes),
      ),
    );
  }

  /// The key of the note of the words of [secret] for [network], N of the design note (`docs/design/garage-key-from-the-words.md` § 4): the first 32 bytes of the 64 bytes of BIP85 entropy at `m/83696968'/82796679'/1'/{network}'`, a secp256k1 secret.
  ///
  /// Refuses a secret with a passphrase, as [key] does. Independent of every Garage Key: another purpose of the same application, one step shorter. The path and the truncation are frozen with the note's format.
  WordsNoteKeyMaterial noteKey(
    Mnemonic secret, {
    required GarageKeySlot network,
  }) {
    if (secret.hasPassphrase) {
      throw const PassphraseUnsupported(
        'the note key must come back from the words alone',
      );
    }
    return noteKeyFromRoot(const Bip85Deriver().root(secret), network: network);
  }

  /// [noteKey], from a root already in hand: the seam the vectors are pinned through. Package-internal; the xprv never leaves `crypto/`.
  WordsNoteKeyMaterial noteKeyFromRoot(
    String xprv, {
    required GarageKeySlot network,
  }) => noteKeyAtPath(xprv, notePath(network: network));

  /// The path of the key of the note of the words for [network].
  static String notePath({required GarageKeySlot network}) =>
      "m/$_bip85Branch'/$application'/$notePurpose'/${_networkNumber(network)}'";

  /// The note key at [path], once [path] passed every check of a note key path.
  ///
  /// Refuses with an [ArgumentError], before `bip85_entropy` is called, a path that is not `m` followed by exactly four steps, a step without its hardening mark or not in canonical decimal below 2^31, a branch other than BIP85's, another application, another purpose than [notePurpose], or a network other than `0'` and `1'`.
  /// A hard failure, a [StateError], when the 32 bytes are zero or not below the order of secp256k1 (a chance below 2^-127): never another key in its place. Only [noteKeyFromRoot] passes a path; the tests pass malformed ones.
  @visibleForTesting
  WordsNoteKeyMaterial noteKeyAtPath(String xprv, String path) {
    final numbers = _hardenedSteps(path, 4);
    if (numbers[0] != _bip85Branch ||
        numbers[1] != application ||
        numbers[2] != notePurpose ||
        !const {0, 1}.contains(numbers[3])) {
      throw ArgumentError.value(path, 'path', 'not a note key path');
    }
    final secret = Uint8List.fromList(
      _entropy(xprv, path).sublist(0, WordsNoteKeyMaterial.lengthInBytes),
    );
    if (!isSecretScalar(secret)) {
      throw StateError('the note key is not a secp256k1 secret');
    }
    return WordsNoteKeyMaterial(secret);
  }

  /// Whether [bytes], 32 bytes read as a big-endian number, is a secp256k1 secret: not zero and below the order of the curve.
  @visibleForTesting
  static bool isSecretScalar(List<int> bytes) {
    if (bytes.length != 32) return false;
    var value = BigInt.zero;
    for (final byte in bytes) {
      value = (value << 8) | BigInt.from(byte);
    }
    return value > BigInt.zero && value < _curveOrder;
  }

  static int _networkNumber(GarageKeySlot network) => switch (network) {
    GarageKeySlot.mainnet => 0,
    GarageKeySlot.testnet => 1,
  };

  /// The numbers of the [depth] steps of [path], each hardened and in canonical decimal below 2^31, or an [ArgumentError].
  static List<int> _hardenedSteps(String path, int depth) {
    final steps = path.split('/');
    if (steps.length != depth + 1 || steps.first != 'm') {
      throw ArgumentError.value(
        path,
        'path',
        depth == 5 ? 'not m and five steps' : 'not m and four steps',
      );
    }
    final numbers = <int>[];
    for (final step in steps.skip(1)) {
      final match = RegExp(r"^(0|[1-9][0-9]{0,9})'$").firstMatch(step);
      final number = match == null ? null : int.parse(match.group(1) ?? '');
      if (number == null || number >= _hardened) {
        throw ArgumentError.value(
          path,
          'path',
          'a step is not hardened, or not a canonical number below 2^31',
        );
      }
      numbers.add(number);
    }
    return numbers;
  }

  /// The 64 bytes of BIP85 entropy of this application at [path], a path whose every step was checked.
  static List<int> _entropy(String xprv, String path) {
    final entropy = bip85.Bip85Entropy.derive(
      xprvBase58: xprv,
      application: bip85.CustomApplication.fromNumber(application),
      path: path.split('/').skip(3).join('/'),
    );
    if (entropy.length != _entropyLength) {
      throw StateError('BIP85 gave ${entropy.length} bytes, not 64');
    }
    return entropy;
  }
}
