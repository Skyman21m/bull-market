import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork, WordsNoteKeys;

import '../../public/p2p_garage_key_port.dart';
import '../domain/p2p_failure.dart';
import '../domain/words_note_key_source.dart';

/// The one place of the app where the bytes of the key N of the note of the words become keys (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « Its keys »): the custody gate refuses `WordsNoteKeyMaterial.bytes` in every other file, class and method, and here in any other shape than the one argument of `WordsNoteKeys.fromNoteKey`.
///
/// N comes from the shell's port, derived from the words at each call ([P2pGarageKeyPort.wordsNoteKey]); its bytes go straight into W and V and the keys object, and are kept in no field. The reader holds the port only: no key, no state. It logs nothing, and none of its failures carries data.
final class WordsNoteKeyReader implements WordsNoteKeySource {
  final P2pGarageKeyPort _words;

  const WordsNoteKeyReader(this._words);

  @override
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(
    RobosatsNetwork network,
  ) async => switch (await _words.wordsNoteKey(network)) {
    Ok(value: final material) => Ok(WordsNoteKeys.fromNoteKey(material.bytes)),
    Err(:final failure) => Err(switch (failure.reason) {
      P2pGarageKeyRefusalReason.noDefaultWallet =>
        const GarageKeyNoWalletFailure(),
      P2pGarageKeyRefusalReason.passphrase =>
        const GarageKeyPassphraseFailure(),
      P2pGarageKeyRefusalReason.noWords => const GarageKeyNoWordsFailure(),
      P2pGarageKeyRefusalReason.locked => const GarageKeyLockedFailure(),
      P2pGarageKeyRefusalReason.unreadable =>
        const GarageKeyUnreadableFailure(),
    }),
  };
}
