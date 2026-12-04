// Ways to reach a robot request, a robot credential, a raw network client, a binding or the work on a robot's key pair that a check reading method-call names alone misses, for `test/robot_bindings_architecture_test.dart`: each one must be found, in the declaration it is in.
// The placements of the reviews of #60 are among them: a tear-off, an extension, a raw request with the token hash, and a call through an explicit `as dynamic` cast, which `avoid_dynamic_calls` lets through (it refuses a call on an implicitly dynamic value only).
// Never imported by the feature; the analyzer resolves it in that test only.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:p2p/src/domain/coordinator_sessions_port.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_key_compute_port.dart';
import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/acknowledge_garage_key_history_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/look_up_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/trade/trade_keyring.dart';
import 'package:p2p/src/domain/usecases/trade/trade_reader.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' as robosats;
import 'package:robosats/robosats.dart';

/// The tear-off of the review of #60: a request that no binding precedes, called through a variable.
Object fetchByTearOff(CoordinatorClient client) => client.fetchKnownRobot;

/// A first contact in a cascade.
Object fetchInCascade(
  CoordinatorClient client,
  Coordinator coordinator,
  NetworkRobot robot,
  RobotPgpKey pgpKey,
) => client
  ..fetchRobot(
    coordinator,
    robot.network,
    identity: robot.identity,
    pgpKey: pgpKey,
  );

/// The credential of a robot, torn off through a prefixed type.
Object headerByTearOff(robosats.RobotIdentity identity) =>
    identity.authorizationHeader;

/// The credential of a first contact, torn off.
Object firstContactByTearOff(RobotIdentity identity) =>
    identity.firstContactAuthorizationHeader;

/// A robot request in an extension of the client.
extension ReviewPeek on CoordinatorClient {
  Future<Result<UnprovenCoordinatorRobot, CoordinatorFailure>> reviewPeek(
    Coordinator coordinator,
    NetworkRobot robot,
  ) => fetchKnownRobot(coordinator, robot.network, identity: robot.identity);
}

/// The token hash sent over a raw HTTP client, with no member of the coordinator client.
Future<Object?> rawRequest(NetworkRobot robot, String onion) =>
    Dio().get<Object?>(
      '$onion/api/robot/',
      options: Options(
        headers: {'Authorization': 'Token ${robot.identity.tokenSha256Base91}'},
      ),
    );

/// The other credentials of a robot, read.
List<Object> credentials(RobotIdentity identity) => [
  identity.token,
  identity.tokenSha256Hex,
  identity.token.reveal(),
];

/// The call of the second review of #60, through an explicit `as dynamic` cast: no member is resolved, and the lint lets it through.
Future<Object?> dynamicCall(
  Object client,
  Coordinator coordinator,
  NetworkRobot robot,
) async => await (client as dynamic).fetchKnownRobot(
  coordinator,
  robot.network,
  identity: robot.identity,
);

/// The HTTP client of `dart:io`, declared in `dart:_http` (third review of #60).
Future<void> rawHttpClient(String onion) async {
  final client = HttpClient();
  await (await client.getUrl(Uri.parse('$onion/api/robot/'))).close();
}

/// The websocket of `dart:io`, declared in `dart:_http`: the route of the chat to come.
Future<Object> rawWebSocket(String onion) =>
    WebSocket.connect('$onion/ws/chat/');

/// A socket of `dart:io`.
Future<Object> rawSocket(String host) => Socket.connect(host, 80);

/// A process that could send the request itself.
Future<Object> rawProcess(String url) => Process.run('curl', [url]);

/// Flutter's image from the network (security review of #246).
Object networkImage(String url) => NetworkImage(url);

/// The same, through `Image`'s constructor.
Widget imageNetwork(String url) => Image.network(url);

/// The fading images that fetch theirs, torn off.
List<Object> fadeInNetwork() => [
  FadeInImage.assetNetwork,
  FadeInImage.memoryNetwork,
];

/// A bundle read over the network.
Object networkBundle(String url) => NetworkAssetBundle(Uri.parse(url));

/// A name resolved by the device's resolver.
Future<Object> lookUp(String host) => InternetAddress.lookup(host);

/// A socket that blocks.
Object rawSynchronousSocket(String host) =>
    RawSynchronousSocket.connectSync(host, 443);

/// A raw request to a coordinator, which could carry either header.
Object sendRaw(CoordinatorTransport transport, CoordinatorRequest request) =>
    transport.send(request);

/// A binding, torn off.
Object bindByTearOff(RobotBindingRepository bindings) => bindings.bind;

/// The acknowledgement of a key's unknown history, torn off.
Object acknowledgeByTearOff(RobotBindingRepository bindings) =>
    bindings.recordAcknowledgedKey;

/// The user's acknowledgement recorded elsewhere than from the robot panel, through its use case torn off (#29, step 6).
Object acknowledgeUseCaseByTearOff(
  AcknowledgeGarageKeyHistoryUsecase usecase,
) => usecase.execute;

/// A robot proven on the calling isolate, torn off.
Object proveByTearOff(UnprovenCoordinatorRobot robot) => robot.prove;

/// A pair made on the calling isolate, torn off.
Object generateByTearOff() => RobotPgpKey.generate;

/// The robot request of the feature, torn off: it binds and checks, but goes around the places and the retries of the robot use cases.
Object fetchByUseCaseTearOff(FetchRobotUsecase usecase) => usecase.execute;

/// The read of a robot without a binding (#349), torn off elsewhere than in its one caller.
Object readUnboundByTearOff(FetchRobotUsecase usecase) =>
    usecase.readWithoutBinding;

/// The lookup of a robot on every coordinator (#360), torn off elsewhere than in its one caller.
Object lookUpByTearOff(FetchRobotUsecase usecase) => usecase.lookUp;

/// A binding written for a robot a lookup found, torn off elsewhere than in the lookup (#360).
Object bindFoundByTearOff(RobotBindingRepository bindings) =>
    bindings.bindFound;

/// The lookup of a robot, torn off elsewhere than in the robot panel's cubit and the tab's opening lookup (#360).
Object lookUpUseCaseByTearOff(LookUpRobotUsecase usecase) => usecase.execute;

/// The sessions of a robot closed through the port itself, not after its requests have ended (review of step 3).
Future<void> closeByPort(
  CoordinatorSessionsPort sessions,
  RobotSessionKey robot,
) => sessions.closeRobotSessions(robot);

/// A first contact made elsewhere than in the use case that puts a robot.
Object firstContactOutsidePut(NetworkRobot robot) =>
    RobotContact.firstContact(robot);

/// The acknowledgement of the robot panel's cubit wrapped in an extension, which any file could call (security review of step 6).
extension AcknowledgeWrapper on RobotCoordinatorCubit {
  Future<void> wrapped() => acknowledge();
}

/// The same, in a top-level variable.
final acknowledgeInVariable = [
  (RobotCoordinatorCubit cubit) => cubit.acknowledge(),
];

/// A robot reserved for a new trade elsewhere than in the robot layer, torn off (#85).
Object reserveByTearOff(TradeRecordRepository records) =>
    records.reserveForNewTrade;

/// A binding written again from a link of the note of the words elsewhere than in `WordsNoteBindings`, torn off (#81).
Object restoreByTearOff(WordsNoteRepository notes) => notes.restoreBinding;

/// A pending take, of origin `takenHere`, written through a local function elsewhere than in the take use case.
Object pendingTakeInClosure(
  TradeRecordRepository records,
  TradeReservation reservation,
) {
  Object write() =>
      records.recordPendingTake(reservation, orderId: 1, role: TradeRole.buyer);
  return write;
}

/// A recovered trade written from a top-level variable, elsewhere than in the recovery.
final recoveredTradeInVariable = [
  (TradeRecordRepository records, RobotSlot robot, CoordinatorIdentity at) =>
      records.recordRecoveredTrade(
        robot,
        at,
        orderId: 1,
        role: TradeRole.seller,
      ),
];

/// A trail kept, and a record closed, through the trade use cases' shared reader, from outside them (review of #117).
Object readerKeepByTearOff(TradeReader reader) => reader.keep;

/// An acknowledgement of a bond lost built elsewhere than in the cancel confirmation (review of #117).
Object acknowledgedByTearOff() => BondLossAcknowledged.fromConfirmationDialog;

/// A robot's key unlocked elsewhere than in the keyring of the trades, torn off (#90).
Object unlockByTearOff(RobotKeyComputePort keys) => keys.unlock;

/// A payout signed elsewhere than in the payout's use case, in a cascade (#90).
Object signInCascade(UnlockedRobotPgpKey key) =>
    key..signPayoutInvoice('lntb1', RobosatsNetwork.testnet);

/// A lease of a trade's key taken elsewhere than in the payout's use case, through a variable (#90).
Object leaseInVariable(TradeKeyring keyring) {
  final lease = keyring.lease;
  return lease;
}
