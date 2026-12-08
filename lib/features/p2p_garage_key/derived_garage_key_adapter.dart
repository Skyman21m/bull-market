import 'package:bb_mobile/core/settings/domain/settings_entity.dart';
import 'package:bb_mobile/core/wallet/data/repositories/wallet_repository.dart';
import 'package:bb_mobile/core/wallet/domain/entities/wallet.dart';
import 'package:p2p/p2p.dart'
    show
        P2pGarageKeyPort,
        P2pGarageKeyRefusal,
        P2pGarageKeyRefusalReason,
        RobosatsNetwork;
import 'package:primitives/primitives.dart' hide Network;
import 'package:secrets/secrets.dart';

/// The P2P feature's Garage Key, derived from the words of the default Bitcoin wallet (#81, design note `docs/design/garage-key-from-the-words.md` § 1, § 2), and the key of its note of the words (§ 4): the one place of the app that calls `secret.derive.garageKey` and `secret.derive.wordsNoteKey`, each exactly once, as the custody gate checks (file, class, method and shape of the call).
///
/// It finds the default wallet as the BIP85 use cases do (`DeriveNextBip85HexFromDefaultWalletUsecase`: the default Bitcoin wallet of an environment, its secret fetched by its fingerprint), by the wallet's marks rather than the first of the list, and the same one should several be marked default ([_defaultOf]), the environment being the one of the network asked, which the P2P tab takes from the wallet's own setting: so a testnet key comes from the testnet wallet's words, and never from the mainnet one's.
/// It never calls `secret.derive.bip85`, whose `hex` gives 32 bytes of the same shape from another path, and never draws a key: every case where the words cannot give it is a [P2pGarageKeyRefusal].
/// It holds no key and logs nothing; `AppLocator.setupP2p` builds it under the same flag as the vault's Garage Key handle, so never in the WorkManager isolate, and hands it to `P2pFeature.setup` alone, never to a container.
final class DerivedGarageKeyAdapter implements P2pGarageKeyPort {
  final Secrets _secrets;

  /// The wallet's repository, resolved at the first derivation, once every part of the app is registered.
  final WalletRepository Function() _wallets;

  DerivedGarageKeyAdapter(this._secrets, this._wallets);

  @override
  Future<Result<GarageKeyMaterial, P2pGarageKeyRefusal>> garageKey(
    RobosatsNetwork network, {
    required int index,
  }) async {
    if (index < 0 || index > 0x7fffffff) {
      throw ArgumentError.value(
        index,
        'index',
        'must be between 0 and 0x7fffffff',
      );
    }
    final Secret secret;
    switch (await _defaultSecret(network)) {
      case Ok(:final value):
        secret = value;
      case Err(:final failure):
        return Err(failure);
    }
    return switch (await secret.derive.garageKey(
      network: _slotOf(network),
      index: index,
    )) {
      Ok(:final value) => Ok(value),
      Err(:final failure) => Err(_refusalOf(failure)),
    };
  }

  /// The key N of the note of the words (#81, design note § 4), from the same wallet's words as [garageKey]: the one place of the app that calls `secret.derive.wordsNoteKey`, as the custody gate checks. A passphrase or a secret without words is refused as for [garageKey], and the note is then absent.
  @override
  Future<Result<WordsNoteKeyMaterial, P2pGarageKeyRefusal>> wordsNoteKey(
    RobosatsNetwork network,
  ) async {
    final Secret secret;
    switch (await _defaultSecret(network)) {
      case Ok(:final value):
        secret = value;
      case Err(:final failure):
        return Err(failure);
    }
    return switch (await secret.derive.wordsNoteKey(
      network: _slotOf(network),
    )) {
      Ok(:final value) => Ok(value),
      Err(:final failure) => Err(_refusalOf(failure)),
    };
  }

  /// The secret of the default Bitcoin wallet of the environment of [network], as the BIP85 use cases find it, or why it cannot be had.
  Future<Result<Secret, P2pGarageKeyRefusal>> _defaultSecret(
    RobosatsNetwork network,
  ) async {
    final List<Wallet> wallets;
    switch (await _wallets().getWallets(
      onlyDefaults: true,
      onlyBitcoin: true,
      environment: _environmentOf(network),
    )) {
      case Ok(:final value):
        wallets = value;
      case Err():
        return const Err(
          P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.unreadable),
        );
    }
    final wallet = _defaultOf(wallets, network);
    if (wallet == null) {
      return const Err(
        P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.noDefaultWallet),
      );
    }
    final id = Fingerprint.tryParse(wallet.masterFingerprint);
    if (id == null) {
      return const Err(
        P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.unreadable),
      );
    }
    return switch (await _secrets.fetch(id)) {
      Ok(:final value) => Ok(value),
      Err(:final failure) => Err(_refusalOf(failure)),
    };
  }

  /// The default Bitcoin wallet of the environment of [network] among [wallets], by the wallet's own marks (`isDefault`, a Bitcoin network of that environment), whatever the order of the list (review of #292, R-6): the mark the rest of the app means by default, which `WalletRepository.createWallet` allows once per network, so that with one such wallet it is the very wallet the BIP85 use cases take. Should several ever be marked so, a state that write refuses today, the one of the smallest id (`Wallet.origin`), so that the same wallet answers at every call: it may then differ from the one the BIP85 use cases take (the first of their list), and the keys already recorded from another wallet's words are then refused by the fingerprint check (`GarageKeyMismatchFailure`), never replaced (security review of PR 385, R-1). `null` when none is marked so, which the adapter refuses as before (no default wallet).
  static Wallet? _defaultOf(List<Wallet> wallets, RobosatsNetwork network) {
    final bitcoin = switch (network) {
      RobosatsNetwork.mainnet => Network.bitcoinMainnet,
      RobosatsNetwork.testnet => Network.bitcoinTestnet,
    };
    final defaults = [
      for (final wallet in wallets)
        if (wallet.isDefault && wallet.network == bitcoin) wallet,
    ]..sort((a, b) => a.origin.compareTo(b.origin));
    return defaults.firstOrNull;
  }

  /// The environment of the wallet whose words give the key of [network].
  static Environment _environmentOf(RobosatsNetwork network) =>
      switch (network) {
        RobosatsNetwork.mainnet => Environment.mainnet,
        RobosatsNetwork.testnet => Environment.testnet,
      };

  /// The network step of the BIP85 path: `0'` for mainnet, `1'` for testnet.
  static GarageKeySlot _slotOf(RobosatsNetwork network) => switch (network) {
    RobosatsNetwork.mainnet => GarageKeySlot.mainnet,
    RobosatsNetwork.testnet => GarageKeySlot.testnet,
  };

  /// What a failure of the vault means for the Garage; none is ever a reason to draw a key.
  static P2pGarageKeyRefusal _refusalOf(SecretFailure failure) =>
      P2pGarageKeyRefusal(switch (failure) {
        PassphraseUnsupportedFailure() => P2pGarageKeyRefusalReason.passphrase,
        MnemonicRequiredFailure() => P2pGarageKeyRefusalReason.noWords,
        KeystoreLockedFailure() => P2pGarageKeyRefusalReason.locked,
        _ => P2pGarageKeyRefusalReason.unreadable,
      });
}
