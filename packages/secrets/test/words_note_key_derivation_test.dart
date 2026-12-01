import 'dart:convert';

import 'package:convert/convert.dart' as convert;
import 'package:flutter_test/flutter_test.dart';
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';
import 'package:secrets/src/crypto/crypto.dart' show GarageDeriver;
import 'package:secrets/src/crypto/derivers/derivers.dart' show Deriver;
import 'package:secrets/testing.dart';

import 'result_helpers.dart';

/// The key of the note of the words (#81, design note `docs/design/garage-key-from-the-words.md` § 4), N, pinned through the real `bip85_entropy`.
///
/// Both values were computed by two independent implementations of BIP32, BIP39 and BIP85 and recomputed by an independent reviewer (the vectors of the design study, `packages/robosats/test/fixtures/words-note-vectors.json`, where W and V, its HMACs, are pinned too). Once a version that writes the note has shipped, a value that moves is a note no device reads again.
void main() {
  const abandon = [
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'abandon',
    'about',
  ];
  const mainnetN =
      '727734121e7914c7ed554b37e15e4f6bb0887c9a7a61f0b01756b066a3e958cd';
  const testnetN =
      '9bdf4ee1d4d8e558cd37d160705cf23a4aeb6145a015cfd84ec4484533b484fb';
  const mainnet = GarageKeySlot.mainnet;
  const testnet = GarageKeySlot.testnet;

  String hexOf(WordsNoteKeyMaterial key) => convert.hex.encode(key.bytes);

  Secrets service(FakeSecureStoragePlatform storage) {
    storage.install();
    return Secrets(scratchDirectory: () async => '/tmp');
  }

  Future<Secret> imported(
    Secrets secrets,
    List<String> words, {
    String? passphrase,
  }) async => ok(await secrets.import(words: words, passphrase: passphrase));

  test('the path: purpose 1 of the application, then the network', () {
    expect(GarageDeriver.notePurpose, 1);
    expect(
      GarageDeriver.notePath(network: mainnet),
      "m/83696968'/82796679'/1'/0'",
    );
    expect(
      GarageDeriver.notePath(network: testnet),
      "m/83696968'/82796679'/1'/1'",
    );
  });

  test('N of both networks, from the words and from the root', () async {
    final secret = await imported(
      service(FakeSecureStoragePlatform()),
      abandon,
    );
    expect(
      hexOf(ok(await secret.derive.wordsNoteKey(network: mainnet))),
      mainnetN,
    );
    expect(
      hexOf(ok(await secret.derive.wordsNoteKey(network: testnet))),
      testnetN,
    );
    expect(
      hexOf(Deriver.garage.noteKeyFromRoot(_abandonMaster, network: mainnet)),
      mainnetN,
    );
    expect(
      hexOf(Deriver.garage.noteKeyFromRoot(_abandonMaster, network: testnet)),
      testnetN,
    );
  });

  test('N is none of the Garage Keys of the same words', () {
    for (final network in GarageKeySlot.values) {
      final note = hexOf(
        Deriver.garage.noteKeyFromRoot(_abandonMaster, network: network),
      );
      for (final other in GarageKeySlot.values) {
        for (var index = 0; index < 16; index++) {
          expect(
            convert.hex.encode(
              Deriver.garage
                  .keyFromRoot(_abandonMaster, network: other, index: index)
                  .bytes,
            ),
            isNot(note),
          );
        }
      }
    }
  });

  test('every path that is not a note key path is refused', () {
    for (final path in [
      "m/83696968'/82796679'/1'/0",
      "m/83696968'/82796679'/1/0'",
      "m/83696968'/82796679/1'/0'",
      "m/83696968/82796679'/1'/0'",
      "83696968'/82796679'/1'/0'",
      "m/83696968'/82796679'/1'",
      "m/83696968'/82796679'/1'/0'/0'",
      "m/83696968'/82796679'/0'/0'",
      "m/83696968'/82796679'/2'/0'",
      "m/83696968'/82796680'/1'/0'",
      "m/83696968'/82796679'/1'/2'",
      "m/83696968'/82796679'/1'/00'",
      "m/83696968'/82796679'/1'/0h",
      "m/83696968'/82796679'/1'/2147483648",
      "m/83696968'/128169'/1'/0'",
    ]) {
      expect(
        () => Deriver.garage.noteKeyAtPath(_abandonMaster, path),
        throwsArgumentError,
        reason: path,
      );
    }
    // The Garage Key paths do not take the note key's purpose either.
    expect(
      () => Deriver.garage.keyAtPath(
        _abandonMaster,
        "m/83696968'/82796679'/1'/0'/0'",
      ),
      throwsArgumentError,
    );
  });

  test('a secp256k1 secret is above zero and below the order', () {
    List<int> bytesOf(String hex) => convert.hex.decode(hex);
    expect(GarageDeriver.isSecretScalar(List<int>.filled(32, 0)), isFalse);
    expect(
      GarageDeriver.isSecretScalar(
        bytesOf(
          'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
        ),
      ),
      isFalse,
    );
    expect(GarageDeriver.isSecretScalar(List<int>.filled(32, 0xff)), isFalse);
    expect(
      GarageDeriver.isSecretScalar(
        bytesOf(
          'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364140',
        ),
      ),
      isTrue,
    );
    expect(
      GarageDeriver.isSecretScalar([...List<int>.filled(31, 0), 1]),
      isTrue,
    );
    expect(GarageDeriver.isSecretScalar(List<int>.filled(31, 1)), isFalse);
  });

  test('a secret with a passphrase or without words is refused', () async {
    final withPassphrase = await imported(
      service(FakeSecureStoragePlatform()),
      abandon,
      passphrase: 'TREZOR',
    );
    for (final network in GarageKeySlot.values) {
      expect(
        err(await withPassphrase.derive.wordsNoteKey(network: network)),
        isA<PassphraseUnsupportedFailure>(),
      );
    }
    final seedOnly = ok(
      await service(
        FakeSecureStoragePlatform(
          entries: {
            'seed_aabbccdd': jsonEncode({
              'bytes': List<int>.filled(64, 7),
              'runtimeType': 'bytes',
            }),
          },
        ),
      ).fetch(Fingerprint('aabbccdd')),
    );
    expect(
      err(await seedOnly.derive.wordsNoteKey(network: mainnet)),
      isA<MnemonicRequiredFailure>(),
    );
  });

  test('the key never prints itself', () async {
    final secret = await imported(
      service(FakeSecureStoragePlatform()),
      abandon,
    );
    final result = await secret.derive.wordsNoteKey(network: mainnet);
    expect(ok(result).toString(), 'WordsNoteKeyMaterial(•••)');
    expect(result.toString(), isNot(contains('727734')));
  });
}

/// The master xprv of « abandon … about » without a passphrase, pinned in `derivation_vectors_test.dart`.
const _abandonMaster =
    'xprv9s21ZrQH143K3GJpoapnV8SFfukcVBSfeCficPSGfubmSFDxo1kuHnLisriDv'
    'SnRRuL2Qrg5ggqHKNVpxR86QEC8w35uxmGoggxtQTPvfUu';
