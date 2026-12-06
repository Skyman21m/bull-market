import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:p2p/src/domain/coordinator_sessions_port.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/robot_key_compute_port.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

/// What the fake coordinators do with one robot request.
enum RobotReply {
  /// As the reference coordinator: a first contact creates the robot with its pair and its Nostr key unless it knows it, every request is answered with what it kept, and a short header for an unknown robot is error 7001.
  keep,

  /// The transport had no place for the request: nothing reaches the coordinator.
  busy,

  /// The coordinator could not be reached.
  unreachable,

  /// Error 7004: the nickname is taken.
  nicknameTaken,

  /// Error 7001, whatever the header: the robot is unknown.
  unknown,

  /// Error 7002 with the key error 1056: the key is too recent for the coordinator's clock.
  keyTooRecent,

  /// Error 7002 with no key error this client knows.
  keysRefused,

  /// A page that is not JSON.
  notJson,

  /// The robot of another hash id.
  otherRobot,
}

/// Coordinators behind one fake transport, which answer the robot requests of the robots the test names: each request gets the next reply of [script], or [RobotReply.keep] once it is empty.
///
/// Tests only: every robot, pair and token is made from fixed test bytes.
final class FakeRobotCoordinators implements CoordinatorTransport {
  final Map<RobotSessionKey, RobotIdentity> _robots;

  /// Every request received, in order.
  final List<CoordinatorRequest> requests = [];

  /// The replies to the next requests, in order.
  final List<RobotReply> script = [];

  /// What each coordinator, by onion host, keeps of each robot: its two key blocks, its Nostr key and any other field.
  final Map<(String, RobotSessionKey), Map<String, Object?>> kept = {};

  /// Fields every answer about a robot carries, by robot: order ids, rewards, a Nostr key.
  final Map<RobotSessionKey, Map<String, Object?>> fields = {};

  /// When set, every request waits for it before it is answered.
  Completer<void>? hold;

  /// The replies to the next requests to one coordinator, by onion host, before [script] (#349: two coordinators read at once, each with its own answer).
  final Map<String, List<RobotReply>> scriptByHost = {};

  /// When set for an onion host, the requests to that coordinator wait for it before they are answered: a coordinator that stays silent while the other answers.
  final Map<String, Completer<void>> holdByHost = {};

  /// Runs as each request arrives, before it is answered.
  void Function(CoordinatorRequest request)? onSend;

  /// The answer of each read of an order (`GET /api/order/`), by onion host and order number: a status code and a body; an order not given is error 404 « Invalid Order Id » (#365).
  final Map<(String, int), (int, Object)> orders = {};

  /// The replies to the next reads of an order, before [orders]: only [RobotReply.unreachable] and [RobotReply.busy] mean anything there, any other reply answers from [orders].
  final List<RobotReply> orderScript = [];

  /// When set, every read of an order waits for it before it is answered: an app closed between the read of a robot and the read of its last order never gets the answer.
  Completer<void>? holdOrders;

  /// The reads of an order received, in order.
  List<CoordinatorRequest> get orderReads => [
    for (final request in requests)
      if (request.url.path == '/api/order/') request,
  ];

  /// The reads of a robot received, in order.
  List<CoordinatorRequest> get robotReads => [
    for (final request in requests)
      if (request.url.path != '/api/order/') request,
  ];

  FakeRobotCoordinators(Iterable<RobotIdentity> robots)
    : _robots = {for (final robot in robots) robot.sessionKey: robot};

  /// The requests that were first contacts: they carry a key pair.
  List<CoordinatorRequest> get firstContacts => [
    for (final request in requests)
      if (_parts(request).length == 4) request,
  ];

  /// The onion host of [alias] on [network].
  static String hostOf(String alias, RobosatsNetwork network) => Uri.parse(
    Federation.robosats.byAlias(alias)?.origins(network).onion ?? '',
  ).host;

  /// [robot] as [alias] on [network] keeps it with [pair], as after a first contact made elsewhere.
  void keepFor(
    RobotIdentity robot,
    String alias,
    RobosatsNetwork network,
    RobotPgpKey pair,
  ) => kept[(hostOf(alias, network), robot.sessionKey)] = {
    'public_key': pair.publicKey.armored,
    'encrypted_private_key': pair.encryptedPrivateKeyArmored,
    'nostr_pubkey': robot.nostrKeyPair().publicKeyHex,
  };

  static List<String> _parts(CoordinatorRequest request) =>
      (request.headers['Authorization'] ?? '').split(' | ');

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    requests.add(request);
    onSend?.call(request);
    if (hold case final hold?) await hold.future;
    if (holdByHost[request.url.host] case final held?) await held.future;
    final byHost = scriptByHost[request.url.host];
    final reply = byHost != null && byHost.isNotEmpty
        ? byHost.removeAt(0)
        : script.isEmpty
        ? RobotReply.keep
        : script.removeAt(0);
    if (request.url.path == '/api/order/') return _order(request);
    final key = request.robot;
    final identity = key == null ? null : _robots[key];
    if (key == null || identity == null) {
      throw StateError('a request for no robot of the test');
    }
    final place = (request.url.host, key);
    final parts = _parts(request);
    switch (reply) {
      case RobotReply.busy:
        return const Err(CoordinatorTransportBusy());
      case RobotReply.unreachable:
        return const Err(CoordinatorUnreachable());
      case RobotReply.nicknameTaken:
        return Ok(_json(409, {'error_code': 7004, 'bad_request': 'taken'}));
      case RobotReply.unknown:
        return Ok(_json(400, {'error_code': 7001, 'bad_request': 'unknown'}));
      case RobotReply.keyTooRecent:
        return Ok(
          _json(400, {
            'error_code': 7002,
            'bad_request': "{'error_code': 1056}",
          }),
        );
      case RobotReply.keysRefused:
        return Ok(_json(400, {'error_code': 7002, 'bad_request': 'no'}));
      case RobotReply.notJson:
        return Ok(
          CoordinatorResponse(
            statusCode: 200,
            headers: const {'content-type': 'text/html'},
            body: utf8.encode('<html></html>'),
          ),
        );
      case RobotReply.otherRobot:
      case RobotReply.keep:
        if (parts.length == 4) {
          kept.putIfAbsent(
            place,
            () => {
              'public_key': pgpArmorFromWire(
                parts[1].substring('Public '.length),
              ),
              'encrypted_private_key': pgpArmorFromWire(
                parts[2].substring('Private '.length),
              ),
              'nostr_pubkey': parts[3].substring('Nostr '.length),
            },
          );
        }
        final robot = kept[place];
        if (robot == null) {
          return Ok(_json(400, {'error_code': 7001, 'bad_request': 'unknown'}));
        }
        // Another robot of the test, as a coordinator that mixed up its robots would answer.
        final shown = reply == RobotReply.otherRobot
            ? _robots.values.firstWhere((robot) => robot.sessionKey != key)
            : identity;
        return Ok(
          _json(200, {
            'nickname': shown.nickname,
            'hash_id': shown.hashId.hex,
            ...robot,
            ...?fields[key],
          }),
        );
    }
  }

  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> _order(
    CoordinatorRequest request,
  ) async {
    if (holdOrders case final hold?) await hold.future;
    final reply = orderScript.isEmpty
        ? RobotReply.keep
        : orderScript.removeAt(0);
    switch (reply) {
      case RobotReply.unreachable:
        return const Err(CoordinatorUnreachable());
      case RobotReply.busy:
        return const Err(CoordinatorTransportBusy());
      case _:
        final id = int.parse(request.url.queryParameters['order_id'] ?? '0');
        final (status, body) =
            orders[(request.url.host, id)] ??
            (404, {'error_code': 1042, 'bad_request': 'Invalid Order Id'});
        return Ok(_json(status, body));
    }
  }

  static CoordinatorResponse _json(int status, Object body) =>
      CoordinatorResponse(
        statusCode: status,
        headers: const {'content-type': 'application/json'},
        body: utf8.encode(jsonEncode(body)),
      );
}

/// The key work of the robots on the test's own isolate: each robot gets the pair the test made for it, and the proofs are the package's.
final class PairsByRobot implements RobotKeyComputePort {
  @override
  Future<Result<OutgoingHostRating, RobotKeyComputeFailure>> composeHostRating(
    NostrKeyPair sender, {
    required HostReviewToken token,
    required Coordinator coordinator,
    required int orderId,
    required HostRating rating,
    required DateTime now,
  }) async => Ok(
    OutgoingHostRating.compose(
      sender,
      token: token,
      coordinator: coordinator,
      orderId: orderId,
      rating: rating,
      now: now,
      random: Random.secure(),
    ),
  );

  @override
  Future<
    Result<
      Result<OutgoingNostrChatMessage, NostrChatFailure>,
      RobotKeyComputeFailure
    >
  >
  composeNostrChat(
    NostrKeyPair sender, {
    required CoordinatorOrder order,
    required Coordinator coordinator,
    required RobosatsNetwork network,
    required String text,
    required DateTime now,
  }) async => Ok(
    OutgoingNostrChatMessage.composeFor(
      sender,
      order: order,
      coordinator: coordinator,
      network: network,
      text: text,
      now: now,
      random: Random.secure(),
    ),
  );

  @override
  Future<
    Result<
      List<Result<DecryptedChatMessage, PgpFailure>>,
      RobotKeyComputeFailure
    >
  >
  decryptChat(
    UnlockedRobotPgpKey key,
    List<ChatDecryptJob> jobs, {
    required DateTime now,
  }) async => Ok([
    for (final job in jobs)
      key.decryptChatMessage(job.armored, sender: job.sender, now: now),
  ]);

  final Map<RobotHashId, RobotPgpKey> _pairs;
  final List<RobotHashId> generated = [];
  final List<RobotHashId> proved = [];

  /// What every pair asked for gives instead, when it is set.
  RobotKeyComputeFailure? generateFailure;

  /// What every proof asked for gives instead, when it is set: the work could not run, after the coordinator answered.
  RobotKeyComputeFailure? proveFailure;

  PairsByRobot(this._pairs);

  @override
  Future<Result<RobotPgpKey, RobotKeyComputeFailure>> generate(
    RobotIdentity identity,
  ) async {
    generated.add(identity.hashId);
    if (generateFailure case final failure?) return Err(failure);
    final pair = _pairs[identity.hashId];
    if (pair == null) throw StateError('no pair made for this robot');
    return Ok(pair);
  }

  @override
  Future<
    Result<
      Result<CoordinatorRobot, RobotPgpKeyNotProven>,
      RobotKeyComputeFailure
    >
  >
  prove(UnprovenCoordinatorRobot robot) async {
    proved.add(robot.hashId);
    if (proveFailure case final failure?) return Err(failure);
    return Ok(robot.prove());
  }

  @override
  Future<
    Result<Result<UnlockedRobotPgpKey, PgpFailure>, RobotKeyComputeFailure>
  >
  unlock(RobotPgpKey key, RobotIdentity identity) async =>
      Ok(key.unlock(identity));
}

/// The Tor sessions of the robots, whose closes are kept.
final class RecordingSessions implements CoordinatorSessionsPort {
  final List<RobotSessionKey> closed = [];

  @override
  Future<void> closeSessions() async {}

  @override
  Future<void> closeRobotSessions(RobotSessionKey robot) async =>
      closed.add(robot);
}

/// The pair of [robot], locked by its token: one S2K of 32 MiB, so a test makes each once.
RobotPgpKey pairOf(RobotIdentity robot) =>
    switch (RobotPgpKey.generate(robot)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
