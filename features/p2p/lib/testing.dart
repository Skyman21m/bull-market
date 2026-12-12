/// Test seam of the P2P feature: its real screens and cubits over a fake coordinator transport, fake Tor states and a fixed clock, without network, and its real transport for the live integration tests.
///
/// For tests and screenshots only: the app registers the feature with `P2pFeature.setup`.
library;

import 'dart:async' show Completer, StreamController, StreamSubscription, Timer;
import 'dart:io' show FileSystemException;
import 'dart:typed_data' show Uint8List;

import 'package:bull_tor/tor.dart';
import 'package:drift/drift.dart' show DatabaseConnection, QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart' show Widget;
import 'package:get_it/get_it.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart'
    show GarageKeyMaterial, GarageKeySlot, GarageKeys, WordsNoteKeyMaterial;

import 'public/p2p_garage_key_port.dart';
import 'public/p2p_wallet_port.dart';
import 'src/data/p2p_database.dart';
import 'src/data/tor_coordinator_transport.dart';
import 'src/domain/checked_bolt11_invoice.dart';
import 'src/domain/coordinator_sessions_port.dart';
import 'src/domain/garage_note_compute_port.dart';
import 'src/domain/map_tiles.dart';
import 'src/domain/p2p_shuffle.dart';
import 'src/domain/p2p_tor_state.dart';
import 'src/domain/p2p_waits.dart';
import 'src/domain/repositories/garage_key_repository.dart';
import 'src/domain/repositories/robot_binding_repository.dart';
import 'src/domain/robot_avatar_port.dart';
import 'src/domain/robot_key_compute_port.dart';
import 'src/domain/trade/bolt11.dart';
import 'src/testing/bolt11_test_invoice.dart';
import 'src/p2p_locator.dart';
import 'src/p2p_router.dart';

// What a fake transport needs, so that a test of the app builds one without depending on `robosats` itself.
// And what a live integration test needs to make a throwaway robot and drive the coordinator client itself over [liveCoordinatorTransportForTesting].
// The app-facing library exports none of the robot types: they are here for tests only, and `test/features/p2p/p2p_testing_seam_test.dart` checks that no library of the app imports this file.
export 'package:robosats/robosats.dart'
    show
        CoordinatorClient,
        CoordinatorHttpMethod,
        CoordinatorRequest,
        CoordinatorResponse,
        CoordinatorRobot,
        CoordinatorRobotAnswer,
        CoordinatorTransport,
        Federation,
        GarageKey,
        NostrKeyDerivation,
        OutgoingChatMessage,
        PgpPublicKey,
        RobotIdentity,
        RobotKeysRefused,
        RobotPgpKey,
        RobotPgpKeyNotProven,
        RobotUnknown,
        UnlockedRobotPgpKey,
        UnprovenCoordinatorRobot;

// The port that makes and proves a robot's key pair in isolates of their own, for the live test to prove what a coordinator returns on the path of the app.
export 'src/data/isolate_robot_key_compute.dart' show IsolateRobotKeyCompute;
// The port of that work, for a test that gives its own (#93).
export 'src/domain/robot_key_compute_port.dart' show RobotKeyComputePort;
export 'src/domain/p2p_shuffle.dart' show P2pShuffle;
// BOLT11 invoices made by the tests (never real ones), for the tests of the app's decoder against the trade's checks (#86).
export 'src/testing/bolt11_test_invoice.dart'
    show Bolt11TestDecoder, Bolt11TestInvoice;
// A coordinator and an order of its book played for the tests of the trade use cases (#87): the take, the reads and the cancel as the reference backend answers them, over no network.
export 'src/testing/scripted_coordinator.dart'
    show ScriptedCoordinator, ScriptedFault, ScriptedRequest;
// A coordinator that the maker tests make orders on (#179): the make, the maker's reads and cancel, the robot's orders, as the reference backend answers them, over no network.
export 'src/testing/scripted_maker_coordinator.dart'
    show ScriptedMadeOrder, ScriptedMakerCoordinator, ScriptedMakerRequest;
// Quiet relays of the notes and links of the note of the words recorded as a reading records them, for the captures of the robot panel after a restore (#345): test values, never a relay.
export 'src/testing/words_note_testing.dart'
    show
        QuietNoteRelaysForTesting,
        WordsNoteLinkForTesting,
        recordWordsNoteLinksForTesting;
export 'src/domain/p2p_tor_state.dart' show P2pTorReport, P2pTorState;
// The coordinator images and their pinned sources, which the app's tests load through the app's own asset bundle.
export 'src/ui/widgets/coordinator_images.dart'
    show CoordinatorImage, coordinatorImages;
// The marks of the « Map » view and the painter that lays them out, so that the captures find where an order is drawn.
export 'src/domain/map_marks.dart' show MapGroup, MapMark, MapPin;
// The world map of the « Map » view and its pinned source, which the app's tests load through the app's own asset bundle.
export 'src/domain/world_map.dart' show WorldMap, WorldMapSource;
export 'src/ui/map_chart_view.dart' show MapChartPainter, MapLayout;
// The robots' avatars (#22): the port a test gives, the app's adapter for the captures, and the images they wait for.
export 'src/data/isolate_robot_avatars.dart' show IsolateRobotAvatars;
export 'src/domain/robot_avatar_port.dart'
    show RobotAvatarPort, RobotAvatarResolution;
export 'src/ui/widgets/robot_avatar_images.dart' show RobotAvatarImages;
// The tiles of the maps (#246), for a test that gives its own provider: tests never ask a real one.
export 'src/domain/map_tiles.dart'
    show
        MapTile,
        MapTileDropped,
        MapTileFailed,
        MapTileImage,
        MapTileOutcome,
        MapTilePort,
        MapTileRefused,
        MapTileSession;
// « Don't trust, verify » over an export the test gives, for the app's captures (#93): test values, never a robot's.
export 'src/ui/trade/chat_actions.dart' show ChatAuditDialog;

/// Registers what [P2pFeature.route] needs in [locator]: every coordinator request goes to [transport], Tor reports [torStates] to each new listener, and the screens read [clock].
///
/// Tor reports either [torStates], or [torReports] when a test needs the share of its start too; [shuffle] orders what the screens show in no order of their own, as given by default.
/// The book waits before it asks a coordinator again on the timers of the test's zone (those of `WidgetTester` in a widget test), each wait exactly as long as its rule says, without the random spread of the app.
///
/// With [garageKeys], a handle on a vault the test made over its own keystore, the Garage is registered as the app registers it, over a database in memory; without it, the Garage is disabled, as in a feature set up without the vault's handle.
/// The keys of the words (#81) come from [derivedGarageKeys], a port the test wrote (the Garage's tests derive real test words); without it, key 0 of the words is the key the test imported in the vault's slot of the network, and every other index is refused: for the tests of trades, whose coordinators play the robots of a key they know. Never a port of the app's: no wallet is read.
/// The trade's invoices are decoded by [bolt11Decoder], a decoder of the tests' invoices by default.
/// With [wallet], a port the test wrote (never the shell's), the bond can be paid from the wallet in the trade screen (#100), as when the shell lends its port.
/// The chat's messages are published over Nostr to [relays], a port the test wrote; by default to none, every publication answering « failed » at once.
/// With [noteRelays], a port the test wrote (never the app's transport), the recovery notes of the Garage Keys, and the note of the words when [derivedGarageKeys] gives its key, are read and written on it as the app's composition reads and writes them on the coordinators' relays (#81), their events read by [noteCompute] when given (the app's isolate otherwise); without it, as by default, nothing reads or writes the notes.
/// A meeting point pinned in the create form is moved by [locationDraws] (#189), each from 0 included to 1 excluded; by default 0.5, which leaves it where it was pinned.
/// The maps' tiles come from [tiles], a provider the test wrote (#246), never OpenStreetMap; by default from none, every tile failing at once without any request.
/// The robots' avatars (#22) are drawn by [avatars]; by default by none, every avatar staying the provisional one, so that a test's screens are the same at each run; the captures give [IsolateRobotAvatars], the app's, and let the real time pass while [RobotAvatarImages.isDrawing].
/// With [databaseUnavailable], that database cannot be opened, as when the directory the shell gives cannot be read: every record and read of it fails, a key drawn is stored of unknown history, and a delete asks the PIN.
/// With [databaseOpener], the database is opened over the executor it gives instead of one in memory (a file of the test's): a new composition over the same file is the app started again, its records kept and nothing of the earlier run's memory (schema 9, #204, #231, #233).
@visibleForTesting
void setUpP2pForTesting(
  GetIt locator, {
  required CoordinatorTransport transport,
  Stream<P2pTorState> Function()? torStates,
  Stream<P2pTorReport> Function()? torReports,
  required DateTime Function() clock,
  P2pShuffle shuffle = P2pShuffle.unshuffled,
  GarageKeys? garageKeys,
  P2pGarageKeyPort? derivedGarageKeys,
  bool databaseUnavailable = false,
  QueryExecutor Function()? databaseOpener,
  Bolt11Decoder? bolt11Decoder,
  P2pWalletPort? wallet,
  RobotKeyComputePort? robotKeys,
  NostrRelayTransport? relays,
  OwnSessionNostrRelayTransport? noteRelays,
  GarageNoteComputePort? noteCompute,
  double Function() locationDraws = _middle,
  MapTilePort tiles = const _NoTiles(),
  RobotAvatarPort avatars = const _NoAvatars(),
}) {
  final Stream<P2pTorReport> Function() reports = switch ((
    torStates,
    torReports,
  )) {
    (final states?, null) => () => states().map(P2pTorReport.new),
    (null, final reports?) => reports,
    _ => throw ArgumentError('Tor reports either states or reports'),
  };
  final tor = _StatesOnlyTor(reports);
  // The trade's checks read the tests' invoices, never real ones.
  locator.registerSingleton<Bolt11Decoder>(
    bolt11Decoder ?? Bolt11TestDecoder(),
  );
  P2pLocator.registerOver(
    locator,
    transport: () => transport,
    sessions: () => const _NoSessions(),
    tor: () => tor,
    clock: clock,
    waits: const P2pWaits(start: Timer.new, random: _middle),
    // The lottery of the create form's default coordinator with every draw at the middle: the order of the chances, the same at each run.
    lotteryDraws: _middle,
    // The draws that move a meeting point pinned (#189): the test's, the middle by default, which leaves the place where it was pinned.
    locationDraws: locationDraws,
    tiles: () => tiles,
    avatars: () => avatars,
    shuffle: shuffle,
  );
  if (garageKeys == null && derivedGarageKeys != null) {
    throw ArgumentError('The words of the Garage need its vault too');
  }
  if (garageKeys != null) {
    P2pLocator.registerGarageKeys(
      locator,
      garageKeys,
      derivedGarageKeys ?? _SlotKeyAsWords(garageKeys),
      database: () => P2pDatabase.forTesting(
        // Query streams closed at once when their last listener goes, so that a screen the test disposes, such as the tab and its list of the active trades (#88), leaves no timer of drift behind.
        DatabaseConnection(
          databaseOpener?.call() ??
              NativeDatabase.memory(
                // Each opening fails, as for a file that cannot be opened, and closing it has nothing to release.
                setup: databaseUnavailable
                    ? (_) => throw const FileSystemException(
                        'unavailable for the test',
                      )
                    : null,
              ),
          closeStreamsSynchronously: true,
        ),
      ),
      transport: () => transport,
      relays: () => relays ?? const _NoRelays(),
      noteRelays: noteRelays == null ? null : () => noteRelays,
      clock: clock,
      // The wait of a panel the Garage moved to by itself (#275, #425), the middle of its 2 to 8 s: a random wait made a route test's layout move at a random time (PR 428, `garage_note_key_route_test.dart`).
      movedWait: _middleMovedWait,
      // The delay of each key in use other than the key of new trades at the opening of the tab (#309), the middle of its ten to sixty seconds: one fixed delay, so that a route test reads and writes at the same moments at each run.
      noteSpreadWait: _middleNoteSpreadWait,
    );
    if (noteRelays != null && noteCompute != null) {
      locator
        ..unregister<GarageNoteComputePort>()
        ..registerSingleton<GarageNoteComputePort>(noteCompute);
    }
  }
  if (wallet != null) locator.registerSingleton<P2pWalletPort>(wallet);
  // The key work of the robots, when the test gives its own (#93: the captures date the robots' keys by the screen's clock, so that the chat's messages sign and verify at it).
  if (robotKeys != null) {
    locator
      ..unregister<RobotKeyComputePort>()
      ..registerSingleton<RobotKeyComputePort>(robotKeys);
  }
}

/// The create page of #181 over [locator], as `P2pRouter.createPage` builds it, for the app's captures: no route of the tab opens it before #182, and the app never imports this file.
@visibleForTesting
Widget createOrderPageForTesting(
  GetIt locator, {
  required RobosatsNetwork network,
  required RobosatsCurrency currency,
  OrderType? initialType,
}) => P2pRouter.createPage(
  locator,
  P2pCreateRouteArgs(network, currency: currency, initialType: initialType),
);

/// Key 0 of the words as the key a test imported in the vault's slot of the network, every other index refused, and no note of the words: the default of [setUpP2pForTesting] for the tests of trades, never a derivation.
final class _SlotKeyAsWords implements P2pGarageKeyPort {
  final GarageKeys _vault;

  const _SlotKeyAsWords(this._vault);

  @override
  Future<Result<GarageKeyMaterial, P2pGarageKeyRefusal>> garageKey(
    RobosatsNetwork network, {
    required int index,
  }) async {
    if (index != 0) {
      return const Err(
        P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.unreadable),
      );
    }
    return switch (await _vault.read(
      slot: switch (network) {
        RobosatsNetwork.mainnet => GarageKeySlot.mainnet,
        RobosatsNetwork.testnet => GarageKeySlot.testnet,
      },
    )) {
      Ok(:final value) => Ok(value),
      Err() => const Err(
        P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.unreadable),
      ),
    };
  }

  /// No note of the words: a key in a slot has no words (#81).
  @override
  Future<Result<WordsNoteKeyMaterial, P2pGarageKeyRefusal>> wordsNoteKey(
    RobosatsNetwork network,
  ) async => const Err(P2pGarageKeyRefusal(P2pGarageKeyRefusalReason.noWords));
}

/// The draw in the middle of the range, which spreads no wait.
double _middle() => 0.5;

/// The middle of the 2 to 8 s of `RobotCoordinatorCubit.movedWait`.
Duration _middleMovedWait() => const Duration(seconds: 5);

/// The middle of the ten to sixty seconds of `RecoveryNoteSync.spreadWait`.
Duration _middleNoteSpreadWait() => const Duration(seconds: 35);

/// Whether the feature registered in [locator] was given the vault's Garage Key handle, which `P2pFeature.setup` receives from the foreground composition of the shell only.
@visibleForTesting
bool hasGarageKeysForTesting(GetIt locator) =>
    locator.isRegistered<GarageKeyRepository>();

/// Whether the feature registered in [locator] has its database and the bindings of the robots, which it gets with the directory `P2pFeature.setup` receives from the foreground composition of the shell only.
@visibleForTesting
bool hasP2pDatabaseForTesting(GetIt locator) =>
    locator.isRegistered<P2pDatabase>() &&
    locator.isRegistered<RobotBindingRepository>();

/// Whether the feature registered in [locator] was given the wallet's port, which `P2pFeature.setup` receives from the foreground composition of the shell only.
@visibleForTesting
bool hasWalletPortForTesting(GetIt locator) =>
    locator.isRegistered<P2pWalletPort>();

/// A [CheckedBolt11Invoice] as `walletPaymentFor` would build it from what the trade's checks decoded at [now] (the device's clock by default), or `null` where the value refuses it: for the tests of the wallet's port, which take no invoice but this type.
///
/// [paymentHash] is [testPaymentHash] unless given, and [payableUntil] is [expiresAt] unless given.
/// Tests give obviously fake strings, never a real invoice.
@visibleForTesting
CheckedBolt11Invoice? checkedBolt11InvoiceForTesting({
  required String bolt11,
  required Sats amount,
  required RobosatsNetwork network,
  String paymentHash = testPaymentHash,
  required DateTime expiresAt,
  DateTime? payableUntil,
  DateTime? now,
}) => CheckedBolt11Invoice.of(
  bolt11: bolt11,
  amount: amount,
  network: network,
  paymentHash: paymentHash,
  expiresAt: expiresAt,
  payableUntil: payableUntil ?? expiresAt,
  now: now ?? DateTime.now(),
);

/// An obviously fake payment hash, for the tests' invoices: 64 lowercase hexadecimal characters.
@visibleForTesting
const testPaymentHash =
    'ab00000000000000000000000000000000000000000000000000000000000000';

/// A wallet's port whose answers the test writes: no wallet, no swap service, no money.
///
/// The balance of each network is the one given to the constructor, or the last given to [setBalance], at each subscription, then each value given to [setBalance]; a refusal given there ends the subscriptions open, as the port's does.
/// Each [quote] takes the next answer of [scriptQuote], in order, and each [payInvoice] the next of [scriptPayment]; either fails with a `StateError` when none is left, so that a test never gets an answer it did not write.
/// Like the real port, [payInvoice] takes a quote once (a quote presented again is `P2pWalletQuoteStale`, without taking an answer) and gives an invoice one attempt: once a payment of a payment hash was answered with a handle (or `P2pWalletBroadcastUnknown`, `P2pWalletPaymentInterrupted`), a later payment of that hash is `P2pWalletPaymentExists` with the progress last set for it (preparing when none), without taking an answer either.
/// [watchPayment] gives the last progress given to [setProgress] for that payment, then each new one; a refusal ends the stream. [findPayment] answers what [setFound] gave for the hash, `null` otherwise, or [findRefusal] while it is set.
/// Each [newLightningInvoice] takes the next answer of [scriptInvoice], each [newReceiveAddress] the next of [scriptAddress], in order, and fails with a `StateError` when none is left.
/// [bitcoinRate] answers [rate], `P2pWalletRateUnavailable` until the test sets it.
/// It records what it was asked: [balanceRequests], [quoted], [paid], [found], [invoicesAsked], [addressesAsked] and [ratesAsked].
@visibleForTesting
final class FakeP2pWalletPort implements P2pWalletPort {
  Result<Sats, P2pWalletRefusal> _balance;
  final _balances = StreamController<Result<Sats, P2pWalletRefusal>>.broadcast(
    sync: true,
  );
  final _quotes = <Result<P2pWalletQuote, P2pWalletRefusal>>[];

  /// The networks of the balances asked for, in order.
  final List<RobosatsNetwork> balanceRequests = [];

  /// The invoices quoted, in order.
  final List<CheckedBolt11Invoice> quoted = [];

  final _payments = <Result<P2pWalletPayment, P2pWalletRefusal>>[];
  final _progress =
      <P2pWalletPayment, Result<P2pWalletPaymentProgress, P2pWalletRefusal>>{};
  final _progressChanges =
      StreamController<
        (P2pWalletPayment, Result<P2pWalletPaymentProgress, P2pWalletRefusal>)
      >.broadcast(sync: true);
  final _found = <String, P2pWalletPaymentFound>{};
  final _usedQuotes = Set<P2pWalletQuote>.identity();
  final _attempts = <String, P2pWalletPayment>{};

  /// The payments asked for, in order: the invoice and the quote accepted.
  final List<(CheckedBolt11Invoice, P2pWalletQuote)> paid = [];

  /// While set, each payment asked for waits for it before it answers (#188: a payment still being sent when the order is read taken again).
  Future<void>? holdPayments;

  /// The payment hashes looked for, in order.
  final List<String> found = [];

  /// A port whose balance is [_balance] until [setBalance] changes it.
  FakeP2pWalletPort(this._balance);

  /// The balance each subscription gets first.
  Result<Sats, P2pWalletRefusal> get balance => _balance;

  /// Sets the balance and gives it to every subscription open, as a finished sync of the wallet does.
  void setBalance(Result<Sats, P2pWalletRefusal> balance) {
    _balance = balance;
    _balances.add(balance);
  }

  /// Adds the answer of a coming [quote].
  void scriptQuote(Result<P2pWalletQuote, P2pWalletRefusal> answer) =>
      _quotes.add(answer);

  /// Adds the answer of a coming [payInvoice].
  void scriptPayment(Result<P2pWalletPayment, P2pWalletRefusal> answer) =>
      _payments.add(answer);

  /// Sets where [payment] stands and gives it to every [watchPayment] of it open.
  void setProgress(
    P2pWalletPayment payment,
    Result<P2pWalletPaymentProgress, P2pWalletRefusal> progress,
  ) {
    _progress[payment] = progress;
    _progressChanges.add((payment, progress));
  }

  final _invoices = <Result<P2pWalletInvoice, P2pWalletRefusal>>[];
  final _addresses = <Result<P2pWalletAddress, P2pWalletRefusal>>[];

  /// The invoices asked, with their network, amount and payout key, in order.
  final List<(RobosatsNetwork, Sats, String)> invoicesAsked = [];

  /// The networks of the addresses asked, in order.
  final List<RobosatsNetwork> addressesAsked = [];

  /// Adds the answer of a coming [newLightningInvoice].
  void scriptInvoice(Result<P2pWalletInvoice, P2pWalletRefusal> answer) =>
      _invoices.add(answer);

  /// Adds the answer of a coming [newReceiveAddress].
  void scriptAddress(Result<P2pWalletAddress, P2pWalletRefusal> answer) =>
      _addresses.add(answer);

  @override
  Future<Result<P2pWalletInvoice, P2pWalletRefusal>> newLightningInvoice(
    RobosatsNetwork network,
    Sats amount, {
    required String payout,
  }) async {
    invoicesAsked.add((network, amount, payout));
    if (_invoices.isEmpty) throw StateError('No invoice scripted');
    return _invoices.removeAt(0);
  }

  @override
  Future<Result<P2pWalletAddress, P2pWalletRefusal>> newReceiveAddress(
    RobosatsNetwork network,
  ) async {
    addressesAsked.add(network);
    if (_addresses.isEmpty) throw StateError('No address scripted');
    return _addresses.removeAt(0);
  }

  /// Sets what [findPayment] answers for [paymentHash].
  void setFound(String paymentHash, P2pWalletPaymentFound payment) =>
      _found[paymentHash] = payment;

  /// While set, what [findPayment] answers for every hash: the wallet's records that cannot be read.
  P2pWalletRefusal? findRefusal;

  @override
  Stream<Result<Sats, P2pWalletRefusal>> instantBalance(
    RobosatsNetwork network,
  ) {
    balanceRequests.add(network);
    StreamSubscription<Result<Sats, P2pWalletRefusal>>? changes;
    late final StreamController<Result<Sats, P2pWalletRefusal>> controller;
    void give(Result<Sats, P2pWalletRefusal> balance) {
      controller.add(balance);
      if (balance is Err<Sats, P2pWalletRefusal>) {
        changes?.cancel();
        controller.close();
      }
    }

    controller = StreamController(
      onListen: () {
        changes = _balances.stream.listen(give);
        give(_balance);
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  @override
  Future<Result<P2pWalletQuote, P2pWalletRefusal>> quote(
    CheckedBolt11Invoice invoice,
  ) async {
    quoted.add(invoice);
    if (_quotes.isEmpty) throw StateError('No quote scripted');
    return _quotes.removeAt(0);
  }

  @override
  Future<Result<P2pWalletPayment, P2pWalletRefusal>> payInvoice(
    CheckedBolt11Invoice invoice, {
    required P2pWalletQuote accepted,
  }) async {
    paid.add((invoice, accepted));
    if (holdPayments case final hold?) await hold;
    if (!_usedQuotes.add(accepted)) return const Err(P2pWalletQuoteStale());
    if (_attempts[invoice.paymentHash] case final earlier?) {
      return Err(
        P2pWalletPaymentExists(
          progress: switch (_progress[earlier]) {
            Ok(:final value) => value,
            _ => const P2pWalletPaymentPreparing(),
          },
          payment: earlier,
        ),
      );
    }
    if (_payments.isEmpty) throw StateError('No payment scripted');
    final answer = _payments.removeAt(0);
    switch (answer) {
      case Ok(:final value):
        _attempts[invoice.paymentHash] = value;
      case Err(failure: P2pWalletBroadcastUnknown(:final payment)) ||
          Err(failure: P2pWalletPaymentInterrupted(:final payment)):
        _attempts[invoice.paymentHash] = payment;
      case Err():
        break;
    }
    return answer;
  }

  @override
  Stream<Result<P2pWalletPaymentProgress, P2pWalletRefusal>> watchPayment(
    P2pWalletPayment payment,
  ) {
    StreamSubscription<Object?>? changes;
    late final StreamController<
      Result<P2pWalletPaymentProgress, P2pWalletRefusal>
    >
    controller;
    void give(Result<P2pWalletPaymentProgress, P2pWalletRefusal> progress) {
      controller.add(progress);
      if (progress is Err<P2pWalletPaymentProgress, P2pWalletRefusal>) {
        changes?.cancel();
        controller.close();
      }
    }

    controller = StreamController(
      onListen: () {
        changes = _progressChanges.stream
            .where((change) => change.$1 == payment)
            .listen((change) => give(change.$2));
        if (_progress[payment] case final progress?) give(progress);
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  @override
  Future<Result<P2pWalletPaymentFound?, P2pWalletRefusal>> findPayment(
    String paymentHash,
  ) async {
    found.add(paymentHash);
    if (findRefusal case final refusal?) return Err(refusal);
    return Ok(_found[paymentHash]);
  }

  /// What [bitcoinRate] answers, whatever the currency: unavailable until a test sets it.
  P2pWalletBitcoinRate rate = const P2pWalletRateUnavailable();

  /// The prices asked, with their network and currency, in order.
  final List<(RobosatsNetwork, RobosatsCurrency)> ratesAsked = [];

  /// While set and not completed, [bitcoinRate] waits for it before answering [rate] as it is then: a read that runs, for a test of what is pressed meanwhile.
  Completer<void>? rateHeld;

  /// While set, [bitcoinRate] throws it in place of answering, once [rateHeld] is completed: a bug of the price's service, for a test of a read that ends in an `Error` (#270).
  Error? rateError;

  @override
  Future<P2pWalletBitcoinRate> bitcoinRate(
    RobosatsNetwork network,
    RobosatsCurrency currency,
  ) async {
    ratesAsked.add((network, currency));
    final held = rateHeld;
    if (held != null) await held.future;
    if (rateError case final error?) throw error;
    return rate;
  }
}

/// The transport of the app, over the embedded Tor, once the feature is registered with `P2pFeature.setup`.
///
/// For live integration tests only, which use it for what the facade leaves out on purpose: every request made for a robot, the raw answer of a coordinator, and a first contact that sends the Nostr key of the formula Troc does not use.
@visibleForTesting
CoordinatorTransport liveCoordinatorTransportForTesting(GetIt locator) =>
    locator<TorCoordinatorTransport>();

/// No relay: every publication fails at once, and nothing leaves the test.
final class _NoRelays implements NostrRelayTransport {
  const _NoRelays();

  @override
  Future<NostrRelayOutcome> publish(
    Uri relay,
    NostrRelayPublication message, {
    required RobotSessionKey robot,
  }) async => const NostrRelayFailed();
}

final class _NoAvatars implements RobotAvatarPort {
  const _NoAvatars();

  @override
  Future<Uint8List?> draw(
    String hashId,
    RobotAvatarResolution resolution,
  ) async => null;
}

final class _NoTiles implements MapTilePort {
  const _NoTiles();

  @override
  MapTileSession open() => _NoTileSession();
}

final class _NoTileSession implements MapTileSession {
  @override
  Future<MapTileOutcome> fetch(MapTile tile) async => const MapTileFailed();

  @override
  void drop(MapTile tile) {}

  @override
  void close() {}
}

final class _NoSessions implements CoordinatorSessionsPort {
  const _NoSessions();

  @override
  Future<void> closeSessions() async {}

  @override
  Future<void> closeRobotSessions(RobotSessionKey robot) async {}
}

/// A Tor that only reports states: starting it or retrying it does nothing.
final class _StatesOnlyTor implements Tor {
  @override
  final EmbeddedTor embedded;

  _StatesOnlyTor(Stream<P2pTorReport> Function() reports)
    : embedded = _StatesOnlyEmbeddedTor(reports);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _StatesOnlyEmbeddedTor implements EmbeddedTor {
  final Stream<P2pTorReport> Function() _reports;

  _StatesOnlyEmbeddedTor(this._reports);

  static final _route = TorRoute(
    source: TorSource.embedded,
    endpoint: TorProxyEndpoint(host: '127.0.0.1', port: 9050),
    evidence: TorReadinessEvidence.embeddedBootstrap,
  );

  @override
  Stream<TorConnectionState> get states => _reports().map(
    (report) => switch (report.state) {
      P2pTorState.notStarted => const TorUninitialized(),
      P2pTorState.connecting => TorConnecting(
        source: TorSource.embedded,
        progress: report.progress,
      ),
      P2pTorState.ready => TorReady(_route),
      P2pTorState.failed => const TorUnavailable(
        source: TorSource.embedded,
        failure: TorBootstrapTimeoutFailure(),
      ),
    },
  );

  @override
  Future<TorConnectionState> ensureReady() async => const TorUninitialized();

  @override
  Future<TorConnectionState> retry() async => const TorUninitialized();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
