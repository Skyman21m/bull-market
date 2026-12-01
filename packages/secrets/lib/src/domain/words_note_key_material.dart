import 'dart:typed_data';

import 'package:meta/meta.dart';

/// The 32 bytes of the key of the P2P feature's note of the words (#81), N: a secp256k1 secret derived from a secret's words, of which the note's two other keys are HMACs (design note `docs/design/garage-key-from-the-words.md` § 4).
///
/// Whoever holds them can read and write that note, so learn where every robot of the wallet trades and make a device bind a robot elsewhere: they are key material. Never log or display them, and read [bytes] only where the custody gate allows it (nowhere yet).
///
/// No hex getter and no equality: the only way out is [bytes].
@immutable
final class WordsNoteKeyMaterial {
  static const lengthInBytes = 32;

  /// The key's own copy, so that whoever passed the bytes in cannot change them afterwards.
  final Uint8List _bytes;

  /// A read-only view on the key's own copy.
  Uint8List get bytes => _bytes.asUnmodifiableView();

  /// Refuses any other length in every build mode, and copies the bytes before anything can await.
  @internal
  factory WordsNoteKeyMaterial(Uint8List bytes) {
    if (bytes.length != lengthInBytes) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'the note key is $lengthInBytes bytes',
      );
    }
    return WordsNoteKeyMaterial._(Uint8List.fromList(bytes));
  }

  const WordsNoteKeyMaterial._(this._bytes);

  /// Never widen this: a key that prints itself ends up in a log.
  @override
  String toString() => 'WordsNoteKeyMaterial(•••)';
}
