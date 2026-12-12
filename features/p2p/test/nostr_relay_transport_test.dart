import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bull_tor/tor.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:p2p/src/data/isolate_robot_key_compute.dart';
import 'package:p2p/src/data/tor_coordinator_transport.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:socks5_proxy/enums.dart';
import 'package:socks5_proxy/exceptions.dart';
import 'package:socks5_proxy/socks_server.dart';
import 'package:test/test.dart';

import 'support/fakes.dart' show coordinator;
import 'support/held_handshake.dart';
import 'support/trade_orders.dart';

/// The publication of a chat message on a Nostr relay through the Tor transport (#94), against a relay played on the loopback by `dart:io` and, once, through a real SOCKS5 proxy with the client factory of the app.
void main() {
  late List<TorSession> opened;
  final relays = <_FakeRelay>[];
  final transports = <TorCoordinatorTransport>[];

  setUp(() => opened = []);

  tearDown(() async {
    for (final transport in transports) {
      await transport.closeSessions();
    }
    transports.clear();
    for (final relay in relays) {
      await relay.close();
    }
    relays.clear();
  });

  Future<TorSession> openSession() async {
    final session = TorSession(
      TorProxyEndpoint(host: '127.0.0.1', port: 9000 + opened.length),
      TorTransport.direct,
      () async {},
    );
    opened.add(session);
    return session;
  }

  TorCoordinatorTransport transport({
    HttpClient Function(TorProxyEndpoint endpoint)? createHttpClient,
    Duration deadline = const Duration(seconds: 5),
    Duration attemptTimeout = const Duration(seconds: 2),
    Timer Function(Duration duration, void Function() callback)?
    publicationTimer,
  }) {
    final transport = TorCoordinatorTransport.withSeams(
      openSession: openSession,
      createHttpClient: createHttpClient ?? (_) => HttpClient(),
      deadline: deadline,
      attemptTimeout: attemptTimeout,
      acceptsHost: (host) => host == '127.0.0.1',
      publicationTimer: publicationTimer,
    );
    transports.add(transport);
    return transport;
  }

  Future<_FakeRelay> relay(_RelayBehaviour behaviour) async {
    final relay = await _FakeRelay.start(behaviour);
    relays.add(relay);
    return relay;
  }

  late OutgoingNostrChatMessage message;
  late CoordinatorOrder order;
  setUpAll(() async {
    order = await readOrder(
      orderJson(
        9,
        changes: {
          'maker_nostr_pubkey': peer.nostrKeyPair().publicKeyHex,
          'taker_nostr_pubkey': us.nostrKeyPair().publicKeyHex,
        },
      ),
    );
    message = switch (OutgoingNostrChatMessage.compose(
      identity: us,
      order: order,
      coordinator: coordinator('temple'),
      network: RobosatsNetwork.mainnet,
      text: 'a text that never reaches a log',
      now: DateTime.now(),
      random: Random.secure(),
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
  });

  test(
    'sends the two events in order on /relay/, waits for their OK, and closes',
    () async {
      final fake = await relay(_RelayBehaviour.accept);
      final outcome = await transport().publish(
        fake.url,
        message,
        robot: us.sessionKey,
      );
      expect(outcome, isA<NostrRelayAccepted>());
      expect(fake.received, message.relayMessages);
      expect(fake.paths, ['/relay/']);
      await fake.closed.future.timeout(const Duration(seconds: 2));
      expect(opened, hasLength(1));
    },
  );

  test('a relay that refuses an event gives refused', () async {
    final fake = await relay(_RelayBehaviour.refuseSecond);
    expect(
      await transport().publish(fake.url, message, robot: us.sessionKey),
      isA<NostrRelayRefused>(),
    );
  });

  test(
    'a silent relay gives timed out, within the bound, and the websocket is closed',
    () async {
      final fake = await relay(_RelayBehaviour.silent);
      final watch = Stopwatch()..start();
      final outcome = await transport(
        attemptTimeout: const Duration(milliseconds: 500),
      ).publish(fake.url, message, robot: us.sessionKey);
      expect(outcome, isA<NostrRelayTimedOut>());
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      await fake.closed.future.timeout(const Duration(seconds: 2));
    },
  );

  test(
    'the overall deadline answers timed out whatever the relay does',
    () async {
      final fake = await relay(_RelayBehaviour.silent);
      final outcome = await transport(
        deadline: const Duration(milliseconds: 300),
        attemptTimeout: const Duration(seconds: 10),
      ).publish(fake.url, message, robot: us.sessionKey);
      expect(outcome, isA<NostrRelayTimedOut>());
    },
  );

  test('a relay that closes before answering gives failed', () async {
    final fake = await relay(_RelayBehaviour.closeAtOnce);
    expect(
      await transport().publish(fake.url, message, robot: us.sessionKey),
      isA<NostrRelayFailed>(),
    );
  });

  test(
    'other messages of the relay, OKs for other events and long frames are ignored',
    () async {
      final fake = await relay(_RelayBehaviour.noisy);
      expect(
        await transport().publish(fake.url, message, robot: us.sessionKey),
        isA<NostrRelayAccepted>(),
      );
    },
  );

  test(
    'a service that does not take the websocket gives unreachable, without a retry',
    () async {
      final fake = await relay(_RelayBehaviour.notWebsocket);
      expect(
        await transport().publish(fake.url, message, robot: us.sessionKey),
        isA<NostrRelayUnreachable>(),
      );
      expect(opened, hasLength(1));
    },
  );

  test(
    'a connection failure is retried once on a new session, and logged with its reason only',
    () async {
      final fake = await relay(_RelayBehaviour.accept);
      final printed = <String>[];
      final print = debugPrint;
      debugPrint = (String? line, {int? wrapWidth}) {
        if (line != null) printed.add(line);
      };
      final NostrRelayOutcome outcome;
      try {
        outcome = await transport(
          createHttpClient: (endpoint) => endpoint.port == 9000
              ? _socksRefusal(CommandReplyCode.hostUnreachable)
              : HttpClient(),
        ).publish(fake.url, message, robot: us.sessionKey);
      } finally {
        debugPrint = print;
      }
      expect(outcome, isA<NostrRelayAccepted>());
      expect(opened, hasLength(2));
      expect(
        printed.where((line) => line.contains('retrying')).single,
        matches(
          RegExp(
            r'P2P Nostr relay connection failed \(hostUnreachable\), retrying on a new Tor session(\x1B\[0m)?\s*$',
          ),
        ),
      );
      _expectNothingTelling(printed, fake, message);
    },
  );

  test(
    'two connection failures give unreachable, logged as a fixed word',
    () async {
      final fake = await relay(_RelayBehaviour.accept);
      final printed = <String>[];
      final print = debugPrint;
      debugPrint = (String? line, {int? wrapWidth}) {
        if (line != null) printed.add(line);
      };
      final NostrRelayOutcome outcome;
      try {
        outcome = await transport(
          createHttpClient: (_) =>
              _socksRefusal(CommandReplyCode.hostUnreachable),
        ).publish(fake.url, message, robot: us.sessionKey);
      } finally {
        debugPrint = print;
      }
      expect(outcome, isA<NostrRelayUnreachable>());
      expect(opened, hasLength(2));
      expect(
        printed.where((line) => line.contains('publication')).single,
        matches(
          RegExp(r'P2P Nostr chat publication: unreachable(\x1B\[0m)?\s*$'),
        ),
      );
      _expectNothingTelling(printed, fake, message);
    },
  );

  test('only a ws URL to an accepted host, on /relay/, is opened', () async {
    final tor = transport();
    for (final url in [
      'wss://127.0.0.1:1/relay/',
      'http://127.0.0.1:1/relay/',
      'ws://127.0.0.1:1/other/',
      'ws://127.0.0.1:1/relay/?token=x',
      'ws://user@127.0.0.1:1/relay/',
      'ws://example.com/relay/',
    ]) {
      expect(
        await tor.publish(Uri.parse(url), message, robot: us.sessionKey),
        isA<NostrRelayFailed>(),
        reason: url,
      );
    }
    expect(opened, isEmpty);
  });

  test(
    'closing the robot\'s sessions ends a publication in progress',
    () async {
      final fake = await relay(_RelayBehaviour.silent);
      final tor = transport(attemptTimeout: const Duration(seconds: 10));
      final publication = tor.publish(fake.url, message, robot: us.sessionKey);
      await fake.connected.future.timeout(const Duration(seconds: 2));
      await tor.closeRobotSessions(us.sessionKey);
      expect(
        await publication.timeout(const Duration(seconds: 3)),
        isNot(isA<NostrRelayAccepted>()),
      );
    },
  );

  test(
    'the deadline passing while the websocket connects, which succeeds later: timed out, nothing written, the socket closed, no error outside the future (review of #158, R1)',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverSockets = <WebSocket>[];
      final received = <Object?>[];
      final closed = Completer<void>();
      server.listen((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        final socket = await WebSocketTransformer.upgrade(request);
        serverSockets.add(socket);
        socket.listen(received.add, onDone: closed.complete);
      });
      final errors = <Object>[];
      try {
        await runZonedGuarded(() async {
          final outcome =
              await transport(
                deadline: const Duration(milliseconds: 300),
                attemptTimeout: const Duration(seconds: 5),
              ).publish(
                Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
                message,
                robot: us.sessionKey,
              );
          expect(outcome, isA<NostrRelayTimedOut>());
          await closed.future.timeout(const Duration(seconds: 3));
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }, (error, _) => errors.add(error));
      } finally {
        await server.close(force: true);
      }
      expect(errors, isEmpty);
      expect(serverSockets, hasLength(1));
      expect(received, isEmpty);
    },
  );

  group('what a relay can make this client do (security review of #158)', () {
    /// A relay whose handshake [answer] writes by hand: the request it got is kept.
    Future<(HttpServer, List<HttpRequest>)> rawRelay(
      Future<void> Function(HttpRequest request) answer,
    ) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <HttpRequest>[];
      server.listen((request) async {
        requests.add(request);
        await answer(request);
      });
      return (server, requests);
    }

    String acceptOf(HttpRequest request) => base64.encode(
      sha1
          .convert(
            ascii.encode(
              '${request.headers.value('sec-websocket-key')}258EAFA5-E914-47DA-95CA-C5AB0DC85B11',
            ),
          )
          .bytes,
    );

    test(
      'no extension is offered, and a relay that forces compression gets nothing',
      () async {
        final written = <int>[];
        final (server, requests) = await rawRelay((request) async {
          request.response
            ..statusCode = HttpStatus.switchingProtocols
            ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
            ..headers.set(HttpHeaders.upgradeHeader, 'websocket')
            ..headers.set('Sec-WebSocket-Accept', acceptOf(request))
            ..headers.set('Sec-WebSocket-Extensions', 'permessage-deflate');
          final socket = await request.response.detachSocket();
          socket.listen(written.addAll, onError: (Object _) {});
        });
        try {
          final outcome = await transport().publish(
            Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
            message,
            robot: us.sessionKey,
          );
          expect(outcome, isA<NostrRelayFailed>());
          expect(
            requests.single.headers.value('sec-websocket-extensions'),
            isNull,
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(written, isEmpty);
        } finally {
          await server.close(force: true);
        }
      },
    );

    test(
      'a relay that sends more than maxRelayBytes: failed at once, its socket destroyed, nothing more read',
      () async {
        final fake = await relay(_RelayBehaviour.silent);
        fake.onConnect = (socket) => socket.add('x' * (10 * 1024 * 1024));
        final watch = Stopwatch()..start();
        final outcome = await transport(
          attemptTimeout: const Duration(seconds: 10),
        ).publish(fake.url, message, robot: us.sessionKey);
        expect(outcome, isA<NostrRelayFailed>());
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        await fake.closed.future.timeout(const Duration(seconds: 3));
      },
    );

    test(
      'a relay that sends more than maxRelayFrames messages: failed, without waiting for the bound',
      () async {
        final fake = await relay(_RelayBehaviour.silent);
        fake.onConnect = (socket) {
          for (var i = 0; i <= maxRelayFrames; i++) {
            socket.add(jsonEncode(['NOTICE', 'n$i']));
          }
        };
        final outcome = await transport(
          attemptTimeout: const Duration(seconds: 10),
        ).publish(fake.url, message, robot: us.sessionKey);
        expect(outcome, isA<NostrRelayFailed>());
      },
    );

    /// A relay that answers the handshake with [head], written by hand, and keeps the time its connection closed.
    Future<(ServerSocket, Completer<void>, List<int>)> handRelay(
      String Function(String key) head,
    ) async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closed = Completer<void>();
      final afterHead = <int>[];
      server.listen((socket) {
        final buffer = <int>[];
        var answered = false;
        socket.listen(
          (bytes) {
            if (answered) {
              afterHead.addAll(bytes);
              return;
            }
            buffer.addAll(bytes);
            final text = latin1.decode(buffer);
            final end = text.indexOf('\r\n\r\n');
            if (end < 0) return;
            answered = true;
            final key =
                RegExp(
                  r'sec-websocket-key: *([^\r]+)',
                  caseSensitive: false,
                ).firstMatch(text)?.group(1)?.trim() ??
                '';
            socket.add(latin1.encode(head(key)));
            afterHead.addAll(buffer.skip(end + 4));
          },
          onDone: () {
            if (!closed.isCompleted) closed.complete();
            socket.destroy();
          },
          onError: (Object _) {
            if (!closed.isCompleted) closed.complete();
          },
        );
      });
      return (server, closed, afterHead);
    }

    String acceptFor(String key) => base64.encode(
      sha1
          .convert(ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'))
          .bytes,
    );

    String upgradeHead(
      String key, {
      String upgrade = 'Upgrade: websocket\r\n',
      String connection = 'Connection: Upgrade\r\n',
      String? accept,
      String extra = '',
    }) =>
        'HTTP/1.1 101 Switching Protocols\r\n$upgrade$connection'
        'Sec-WebSocket-Accept: ${accept ?? acceptFor(key)}\r\n$extra\r\n';

    for (final (name, head, expected) in [
      (
        'Upgrade given twice',
        (String key) => upgradeHead(
          key,
          upgrade: 'Upgrade: websocket\r\nUpgrade: websocket\r\n',
        ),
        isA<NostrRelayUnreachable>(),
      ),
      (
        'Sec-WebSocket-Accept given twice',
        (String key) => upgradeHead(
          key,
          extra: 'Sec-WebSocket-Accept: ${acceptFor(key)}\r\n',
        ),
        isA<NostrRelayUnreachable>(),
      ),
      (
        'a wrong accept key',
        (String key) => upgradeHead(key, accept: acceptFor('$key-not')),
        isA<NostrRelayUnreachable>(),
      ),
      (
        'an Upgrade that only contains websocket',
        (String key) => upgradeHead(key, upgrade: 'Upgrade: websocketx\r\n'),
        isA<NostrRelayUnreachable>(),
      ),
      (
        'a Connection whose token is not upgrade',
        (String key) =>
            upgradeHead(key, connection: 'Connection: keep-upgraded\r\n'),
        isA<NostrRelayUnreachable>(),
      ),
      (
        'a subprotocol never asked for',
        (String key) =>
            upgradeHead(key, extra: 'Sec-WebSocket-Protocol: nostr\r\n'),
        isA<NostrRelayFailed>(),
      ),
    ]) {
      test(
        'a handshake answered with $name: refused, nothing written, the connection closed at once (second review of #158)',
        () async {
          final (server, closed, afterHead) = await handRelay(head);
          try {
            final outcome = await transport().publish(
              Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
              message,
              robot: us.sessionKey,
            );
            expect(outcome, expected);
            await closed.future.timeout(const Duration(seconds: 2));
            expect(afterHead, isEmpty);
          } finally {
            await server.close();
          }
        },
      );
    }

    /// A relay that accepts connections and never answers the handshake; it counts the connections and the ones closed.
    Future<(ServerSocket, List<int>)> silentRelay() async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final counts = [0, 0];
      server.listen((socket) {
        counts[0]++;
        socket.listen(
          (_) {},
          onDone: () {
            counts[1]++;
            socket.destroy();
          },
          onError: (Object _) => counts[1]++,
        );
      });
      return (server, counts);
    }

    /// No connection a publication opened survives its deadline, and no new session opens after it: [connectDelay] slows the connection itself, as a cold Tor does, the client cancelling it as `TorHttpClientFactory` does.
    Future<void> expectNothingOutlivesTheDeadline({
      Duration? connectDelay,
      Timer Function(Duration duration, void Function() callback)?
      publicationTimer,
    }) async {
      final (server, counts) = await silentRelay();
      final printed = <String>[];
      final print = debugPrint;
      debugPrint = (String? line, {int? wrapWidth}) {
        if (line != null) printed.add(line);
      };
      final errors = <Object>[];
      try {
        await runZonedGuarded(() async {
          final outcome =
              await transport(
                deadline: const Duration(milliseconds: 300),
                attemptTimeout: const Duration(seconds: 10),
                publicationTimer: publicationTimer,
                createHttpClient: (_) {
                  final client = HttpClient();
                  if (connectDelay != null) {
                    client.connectionFactory =
                        (uri, proxyHost, proxyPort) async {
                          final socket = Future<void>.delayed(
                            connectDelay,
                          ).then((_) => Socket.connect(uri.host, uri.port));
                          return ConnectionTask.fromSocket(socket, () {
                            socket.then((value) => value.destroy()).ignore();
                          });
                        };
                  }
                  return client;
                },
              ).publish(
                Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
                message,
                robot: us.sessionKey,
              );
          expect(outcome, isA<NostrRelayTimedOut>());
          // Past the deadline and past the slowed connection: every connection made is closed.
          await Future<void>.delayed(
            (connectDelay ?? Duration.zero) + const Duration(milliseconds: 700),
          );
        }, (error, _) => errors.add(error));
      } finally {
        debugPrint = print;
        await server.close();
      }
      expect(errors, isEmpty);
      expect(opened, hasLength(1), reason: 'no new session after the deadline');
      expect(counts[1], counts[0], reason: 'connections closed of those made');
      expect(printed.where((line) => line.contains('retrying')), isEmpty);
    }

    test(
      'the handshake falls under the publication\'s deadline: a relay that never answers it is let go when the deadline passes, without a new session (second review of #158, K1)',
      () => expectNothingOutlivesTheDeadline(),
    );

    test(
      'the deadline is one instant: with the publication\'s timer late, nothing inside the publication retries or opens a session after the deadline (verification of 230b49ad2, V2)',
      () => expectNothingOutlivesTheDeadline(
        publicationTimer: (duration, callback) =>
            Timer(duration + const Duration(milliseconds: 500), callback),
      ),
    );

    test(
      'a connection still being made when the deadline passes is cancelled, without a new session (verification of 230b49ad2, K2)',
      () => expectNothingOutlivesTheDeadline(
        connectDelay: const Duration(milliseconds: 800),
      ),
    );

    // Each step of the handshake has its own timer: the connection itself (slowed here, as a cold Tor does), and the wait for the relay's answer (the relay silent, the connection immediate).
    // The wait for the answer is given up at the wrong instant less often than the connection: it is repeated twice as many times.
    for (final (step, connectDelay, publications) in [
      ('the connection', const Duration(milliseconds: 40), 240),
      ('the wait for the relay\'s answer', null, 480),
    ]) {
      test(
        'a step given up at the deadline is never taken for a connection to try again, $step: no retry over many short publications, whatever fraction of a millisecond the deadline falls on (#196)',
        () async {
          final (server, _) = await silentRelay();
          final printed = <String>[];
          final print = debugPrint;
          debugPrint = (String? line, {int? wrapWidth}) {
            if (line != null) printed.add(line);
          };
          try {
            final publisher = transport(
              deadline: const Duration(milliseconds: 20),
              attemptTimeout: const Duration(seconds: 10),
              createHttpClient: (_) {
                final client = HttpClient();
                if (connectDelay != null) {
                  client.connectionFactory = (uri, proxyHost, proxyPort) async {
                    final socket = Future<void>.delayed(
                      connectDelay,
                    ).then((_) => Socket.connect(uri.host, uri.port));
                    return ConnectionTask.fromSocket(socket, () {
                      socket.then((value) => value.destroy()).ignore();
                    });
                  };
                }
                return client;
              },
            );
            for (var i = 0; i < publications; i++) {
              // The work before the attempt varies, so that the deadline falls on every fraction of a millisecond of the timers' clock.
              await Future<void>.delayed(
                Duration(microseconds: 137 * (i % 23)),
              );
              final outcome = await publisher.publish(
                Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
                message,
                robot: us.sessionKey,
              );
              expect(outcome, isA<NostrRelayTimedOut>());
            }
            // Past the slowed connections.
            await Future<void>.delayed(const Duration(milliseconds: 100));
          } finally {
            debugPrint = print;
            await server.close();
          }
          expect(printed.where((line) => line.contains('retrying')), isEmpty);
        },
      );
    }

    test(
      'a session given up between a publication picking it and taking it is never used: the publication goes on another session and ends on its own deadline (independent review of #222, B1)',
      () async {
        final (server, _) = await silentRelay();
        try {
          final publisher = transport(
            deadline: const Duration(milliseconds: 20),
            attemptTimeout: const Duration(seconds: 10),
          );
          final relay = Uri.parse('ws://127.0.0.1:${server.port}/relay/');
          // One turn of the event loop for these timers, in this order: the second publication starts, then the first one's step is given up and its session retired. No microtask runs between two timers of one turn, so the second publication has picked the session and not taken it yet when it is retired and its client closed.
          // The event loop is held past the first publication's deadline, from before the second one's timer is due, so that both are due at the next turn. On a slow start the second one's timer joins the hold's own turn: the second publication then takes the session before it is retired, which is no failure either.
          Timer(const Duration(milliseconds: 2), () {
            final hold = Stopwatch()..start();
            while (hold.elapsedMilliseconds < 40) {}
          });
          final second = Completer<NostrRelayOutcome>();
          Timer(const Duration(milliseconds: 12), () {
            second.complete(
              publisher.publish(relay, message, robot: us.sessionKey),
            );
          });
          final first = publisher.publish(relay, message, robot: us.sessionKey);
          expect(await first, isA<NostrRelayTimedOut>());
          // Never an error of a closed client (`Bad state: Client is closed`), which would end the publication on an [Error].
          expect(await second.future, isA<NostrRelayTimedOut>());
        } finally {
          await server.close();
        }
      },
    );

    // The handshake's steps fall under the shorter of an attempt and what is left of the deadline: with a deadline far off, each step is bounded by the attempt's own timeout, so that a relay that never answers costs one attempt, then the retry on a new session, well before the deadline (#196, from the independent review of #222).
    test(
      'a relay that never answers the handshake is let go at the attempt\'s own timeout, and tried once more on a new session, long before the deadline (#196)',
      () async {
        final (server, counts) = await silentRelay();
        final printed = <String>[];
        final print = debugPrint;
        debugPrint = (String? line, {int? wrapWidth}) {
          if (line != null) printed.add(line);
        };
        final watch = Stopwatch()..start();
        final NostrRelayOutcome outcome;
        try {
          outcome =
              await transport(
                deadline: const Duration(seconds: 20),
                attemptTimeout: const Duration(milliseconds: 300),
              ).publish(
                Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
                message,
                robot: us.sessionKey,
              );
          watch.stop();
          // The connections given up are closed with their sessions.
          await Future<void>.delayed(const Duration(milliseconds: 300));
        } finally {
          debugPrint = print;
          await server.close();
        }
        expect(outcome, isA<NostrRelayUnreachable>());
        expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
        expect(opened, hasLength(2));
        expect(counts[0], 2);
        expect(counts[1], counts[0]);
        expect(
          printed.where((line) => line.contains('retrying')).single,
          contains('P2P Nostr relay connection failed (timeout)'),
        );
      },
    );

    // The turn of the loop taken for a session given up since it was picked is no attempt (independent review of #222, B1): the publication still has its one retry after a connection failure on the session it goes on to (#196). The race is played without timers: the first publication's connection fails while the second one has just picked the session; the failure reaches the transport, which retires the session, in the microtask that comes before the second publication takes it.
    test(
      'a session given up between a publication picking it and taking it costs no attempt: the next connection failure is still retried on a new session (#196)',
      () async {
        final fake = await relay(_RelayBehaviour.accept);
        final first = _HeldConnectionClient();
        final publisher = transport(
          createHttpClient: (endpoint) => switch (endpoint.port) {
            9000 => first,
            9001 => _socksRefusal(CommandReplyCode.hostUnreachable),
            _ => HttpClient(),
          },
        );
        final firstPublication = publisher.publish(
          fake.url,
          message,
          robot: us.sessionKey,
        );
        await first.asked().timeout(const Duration(seconds: 2));
        first.fail();
        // In the same run of code: it picks the session the failure is about to retire.
        final secondPublication = publisher.publish(
          fake.url,
          message,
          robot: us.sessionKey,
        );
        // The first publication: its connection failure, then the same on its retry.
        expect(await firstPublication, isA<NostrRelayUnreachable>());
        // The second: never on the session given up (it never asked it for a connection), then a connection failure, retried on a third session, where the relay takes its events.
        expect(await secondPublication, isA<NostrRelayAccepted>());
        expect(first.calls, 1);
        expect(opened, hasLength(3));
        expect(fake.received, message.relayMessages);
      },
    );

    // The same race for a coordinator request (`_run`), from the independent review of #222: a request that picked a session given up before it took it. Before #196 that turn was an attempt on the closed client (Dio's error read as a failed connection, `other`), nothing sent: a POST, which has no retry, failed, and a GET lost one of its two retries. A POST has no retry, a GET two, so the sessions after the one given up are set for each to show that the turn costs no attempt.
    for (final (method, path, refusing) in [
      (CoordinatorHttpMethod.post, '/api/chat/', <int>{}),
      (CoordinatorHttpMethod.get, '/api/info/', {9001, 9002}),
    ]) {
      test(
        'a ${method.name.toUpperCase()} whose session is given up between its pick and its take is never sent on it: it goes on a new session, and that turn costs no attempt (#196)',
        () async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final paths = <String>[];
          server.listen((request) async {
            paths.add(request.uri.path);
            request.response.statusCode = 200;
            await request.response.close();
          });
          final first = _HeldConnectionClient();
          final publisher = transport(
            createHttpClient: (endpoint) => endpoint.port == 9000
                ? first
                : refusing.contains(endpoint.port)
                ? _socksRefusal(CommandReplyCode.hostUnreachable)
                : HttpClient(),
          );
          var sending = 0;
          final Result<CoordinatorResponse, CoordinatorTransportFailure> result;
          try {
            final publication = publisher.publish(
              Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
              message,
              robot: us.sessionKey,
            );
            await first.asked().timeout(const Duration(seconds: 2));
            first.fail();
            // In the same run of code: a request of the same robot to the same origin picks the session the failure is about to retire.
            final request = publisher.send(
              CoordinatorRequest(
                method: method,
                url: Uri.parse('http://127.0.0.1:${server.port}$path'),
                headers: const {},
                maxResponseBytes: 1024,
                body: method == CoordinatorHttpMethod.post
                    ? utf8.encode('{}')
                    : null,
                robot: us.sessionKey,
                onSending: () => sending++,
              ),
            );
            await publication;
            result = await request;
          } finally {
            await server.close(force: true);
          }
          // Not `first.calls`: the session given up is already closed here, and Dio refuses a closed client before it asks it for a connection, so that count would be the same if the request took that session. What shows it did not is the answer, the path received once and the count of sessions.
          expect(
            result,
            isA<Ok<CoordinatorResponse, CoordinatorTransportFailure>>(),
          );
          expect(paths.where((sent) => sent == path), hasLength(1));
          // Told when a body starts to be written: the POST's, once; a GET has none.
          expect(sending, method == CoordinatorHttpMethod.post ? 1 : 0);
          // The session given up, those that refused the GET, then the one that took the request.
          expect(opened, hasLength(2 + refusing.length));
        },
      );
    }

    // The same race on a session retired while another publication still uses it (independent review of #432): retired, its client not closed yet, since the session closes only when its last user lets it go. The guard of `_run` must see the retirement itself, not only the close: on that still open client the request would ask for a connection, and a POST, which has no retry, would fail as unreachable on a session that has just failed (#433).
    test(
      'a POST whose session is retired between its pick and its take, while another publication still uses that session, is never sent on it: it goes on a new session (#433)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final paths = <String>[];
        server.listen((request) async {
          paths.add(request.uri.path);
          request.response.statusCode = 200;
          await request.response.close();
        });
        // The first session: the connections of both publications are held; a third connection would fail at once.
        final first = _HeldConnectionClient(held: 2);
        final publisher = transport(
          createHttpClient: (endpoint) =>
              endpoint.port == 9000 ? first : HttpClient(),
        );
        final relayUrl = Uri.parse('ws://127.0.0.1:${server.port}/relay/');
        var sending = 0;
        final Result<CoordinatorResponse, CoordinatorTransportFailure> result;
        try {
          // The one that keeps using the session, its connection held.
          final staying = publisher.publish(
            relayUrl,
            message,
            robot: us.sessionKey,
          );
          await first.asked().timeout(const Duration(seconds: 2));
          // The one whose connection failure retires the session.
          final failing = publisher.publish(
            relayUrl,
            message,
            robot: us.sessionKey,
          );
          await first.asked(1).timeout(const Duration(seconds: 2));
          first.fail(1);
          // In the same run of code: a request of the same robot to the same origin picks the session the failure is about to retire.
          final request = publisher.send(
            CoordinatorRequest(
              method: CoordinatorHttpMethod.post,
              url: Uri.parse('http://127.0.0.1:${server.port}/api/chat/'),
              headers: const {},
              maxResponseBytes: 1024,
              body: utf8.encode('{}'),
              robot: us.sessionKey,
              onSending: () => sending++,
            ),
          );
          result = await request;
          // Then the publication that stayed on the first session lets it go: its connection fails, and it is retried on the new session.
          first.fail();
          await (staying, failing).wait;
        } finally {
          await server.close(force: true);
        }
        expect(
          result,
          isA<Ok<CoordinatorResponse, CoordinatorTransportFailure>>(),
        );
        expect(paths.where((sent) => sent == '/api/chat/'), hasLength(1));
        expect(sending, 1);
        // Here the first session's client is still open: the request never asked it for a connection, only the two publications did.
        expect(first.calls, 2);
        // The session retired, then the one that took the request and the publications' retries.
        expect(opened, hasLength(2));
      },
    );

    test(
      'the websocket is closed when the deadline passes while it waits for the OKs, not at the end of the attempt (second review of #158)',
      () async {
        final fake = await relay(_RelayBehaviour.silent);
        final watch = Stopwatch()..start();
        final outcome = await transport(
          deadline: const Duration(milliseconds: 500),
          attemptTimeout: const Duration(seconds: 10),
        ).publish(fake.url, message, robot: us.sessionKey);
        expect(outcome, isA<NostrRelayTimedOut>());
        await fake.closed.future.timeout(const Duration(seconds: 3));
        expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      },
    );

    // The deadline passes at one of two steps of the websocket's handshake, the event loop held there by the client (#327): a moment before the transport checks it once the websocket connected, or between that check and the websocket being watched by the deadline, where only microtasks run. Both give what a deadline passed gives, its usual line in the support log, nothing sent, and never an `Error`, not even in the zone once the publication is answered.
    for (final at in HandshakeHold.values) {
      test(
        'a deadline that passes ${at.name}: timed out, nothing sent, its usual log line, never an Error (#327)',
        () async {
          final fake = await relay(_RelayBehaviour.accept);
          const deadline = Duration(milliseconds: 300);
          final client = HeldHandshakeClient(
            HttpClient(),
            at: at,
            hold: deadline + const Duration(milliseconds: 100),
          );
          final errors = <Object>[];
          final lines = <String>[];
          final print = debugPrint;
          debugPrint = (String? line, {int? wrapWidth}) {
            if (line != null) lines.add(line);
          };
          NostrRelayOutcome? outcome;
          Object? thrown;
          try {
            await runZonedGuarded(() async {
              try {
                outcome = await transport(
                  deadline: deadline,
                  attemptTimeout: const Duration(seconds: 10),
                  createHttpClient: (_) => client,
                ).publish(fake.url, message, robot: us.sessionKey);
              } on Object catch (error) {
                thrown = error;
              }
              // The websocket closed, and a moment more for a late error.
              await fake.closed.future.timeout(const Duration(seconds: 3));
              await Future<void>.delayed(const Duration(milliseconds: 300));
            }, (error, _) => errors.add(error));
          } finally {
            debugPrint = print;
          }
          expect(client.held, isTrue);
          expect(thrown, isNull);
          expect(errors, isEmpty);
          expect(outcome, isA<NostrRelayTimedOut>());
          expect(fake.received, isEmpty);
          expect(
            [
              for (final line in lines)
                if (line.contains('P2P Nostr')) line,
            ],
            [contains('P2P Nostr chat publication: timedOut')],
          );
        },
      );
    }

    for (final (name, target) in [
      ('another host', (int port) => 'http://localhost:$port/relay/'),
      (
        'another path of the same host',
        (int port) => 'http://127.0.0.1:$port/elsewhere',
      ),
    ]) {
      test(
        'a redirect to $name is never followed: failed, nothing published',
        () async {
          final elsewhere = await relay(_RelayBehaviour.accept);
          final (server, _) = await rawRelay((request) async {
            request.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                target(elsewhere.url.port),
              );
            await request.response.close();
          });
          try {
            final outcome = await transport().publish(
              Uri.parse('ws://127.0.0.1:${server.port}/relay/'),
              message,
              robot: us.sessionKey,
            );
            expect(outcome, isA<NostrRelayFailed>());
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(elsewhere.paths, isEmpty);
            expect(elsewhere.received, isEmpty);
          } finally {
            await server.close(force: true);
          }
        },
      );
    }
  });

  group('onSending of a coordinator request (#94, review of #158)', () {
    test('is called once when the request is handed to a connection', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.statusCode = 200;
        await request.response.close();
      });
      var calls = 0;
      try {
        final result = await transport().send(
          CoordinatorRequest(
            method: CoordinatorHttpMethod.post,
            url: Uri.parse('http://127.0.0.1:${server.port}/api/chat/'),
            headers: const {},
            maxResponseBytes: 1024,
            body: utf8.encode('{}'),
            robot: us.sessionKey,
            onSending: () => calls++,
          ),
        );
        expect(
          result,
          isA<Ok<CoordinatorResponse, CoordinatorTransportFailure>>(),
        );
      } finally {
        await server.close(force: true);
      }
      expect(calls, 1);
    });

    test(
      'is never called when nothing is sent: a URL the transport refuses',
      () async {
        var calls = 0;
        final result = await transport().send(
          CoordinatorRequest(
            method: CoordinatorHttpMethod.post,
            url: Uri.parse('http://example.com/api/chat/'),
            headers: const {},
            maxResponseBytes: 1024,
            robot: us.sessionKey,
            onSending: () => calls++,
          ),
        );
        expect(
          result,
          isA<Err<CoordinatorResponse, CoordinatorTransportFailure>>(),
        );
        expect(calls, 0);
        expect(opened, isEmpty);
      },
    );

    test(
      'is never called when the connection to the coordinator fails before the request is written',
      () async {
        var calls = 0;
        final result =
            await transport(
              createHttpClient: (_) =>
                  _socksRefusal(CommandReplyCode.hostUnreachable),
            ).send(
              CoordinatorRequest(
                method: CoordinatorHttpMethod.post,
                url: Uri.parse('http://127.0.0.1:1/api/chat/'),
                headers: const {},
                maxResponseBytes: 1024,
                body: utf8.encode('{}'),
                robot: us.sessionKey,
                onSending: () => calls++,
              ),
            );
        expect(
          result,
          isA<Err<CoordinatorResponse, CoordinatorTransportFailure>>(),
        );
        expect(calls, 0);
      },
    );

    test(
      'a hook that throws stops neither the request nor reaches the zone: a fixed word is logged',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final bodies = <String>[];
        server.listen((request) async {
          bodies.add(await utf8.decodeStream(request));
          request.response.statusCode = 200;
          await request.response.close();
        });
        final printed = <String>[];
        final print = debugPrint;
        debugPrint = (String? line, {int? wrapWidth}) {
          if (line != null) printed.add(line);
        };
        final errors = <Object>[];
        try {
          await runZonedGuarded(() async {
            final result = await transport().send(
              CoordinatorRequest(
                method: CoordinatorHttpMethod.post,
                url: Uri.parse('http://127.0.0.1:${server.port}/api/chat/'),
                headers: const {},
                maxResponseBytes: 1024,
                body: utf8.encode('{"a":1}'),
                robot: us.sessionKey,
                onSending: () => throw StateError('a bug in the hook'),
              ),
            );
            expect(
              result,
              isA<Ok<CoordinatorResponse, CoordinatorTransportFailure>>(),
            );
          }, (error, _) => errors.add(error));
        } finally {
          debugPrint = print;
          await server.close(force: true);
        }
        expect(errors, isEmpty);
        expect(bodies, ['{"a":1}']);
        expect(
          printed.map(_messageOf),
          contains('P2P coordinator request hook failed (StateError)'),
        );
      },
    );

    test('is never called when no session can be opened', () async {
      var calls = 0;
      final tor = TorCoordinatorTransport.withSeams(
        openSession: () async => throw const SocketException('no Tor'),
        createHttpClient: (_) => HttpClient(),
        deadline: const Duration(seconds: 2),
        attemptTimeout: const Duration(seconds: 1),
        acceptsHost: (host) => host == '127.0.0.1',
      );
      transports.add(tor);
      final result = await tor.send(
        CoordinatorRequest(
          method: CoordinatorHttpMethod.post,
          url: Uri.parse('http://127.0.0.1:1/api/chat/'),
          headers: const {},
          maxResponseBytes: 1024,
          robot: us.sessionKey,
          onSending: () => calls++,
        ),
      );
      expect(
        result,
        isA<Err<CoordinatorResponse, CoordinatorTransportFailure>>(),
      );
      expect(calls, 0);
    });
  });

  test(
    'the copy is composed in the real isolate, which gets the Nostr key pair and gives back the two wraps (second review of #158)',
    () async {
      final composed = await const IsolateRobotKeyCompute().composeNostrChat(
        us.nostrKeyPair(),
        order: order,
        coordinator: coordinator('temple'),
        network: RobosatsNetwork.mainnet,
        text: 'composed apart',
        now: DateTime.now(),
      );
      final copy = switch (composed) {
        Ok(value: Ok(:final value)) => value,
        final other => throw StateError('$other'),
      };
      expect(copy.relayMessages, hasLength(2));
      expect(copy.eventIds.toSet(), hasLength(2));
    },
  );

  test(
    'the rating of the coordinator is composed in the real isolate, which gets the Nostr key pair and gives back the signed event (#95)',
    () async {
      final token =
          HostReviewToken.parse('ab' * 64) ?? (throw StateError('no token'));
      final rating = HostRating.of(5) ?? (throw StateError('no rating'));
      final temple = coordinator('temple');
      final now = DateTime.utc(2026, 11, 16, 12, 0, 0, 750);
      final composed = await const IsolateRobotKeyCompute().composeHostRating(
        us.nostrKeyPair(),
        token: token,
        coordinator: temple,
        orderId: 42,
        rating: rating,
        now: now,
      );
      final event = switch (composed) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final json =
          (jsonDecode(event.relayMessages.single) as List<dynamic>)[1]
              as Map<String, dynamic>;
      expect(json['kind'], 31986);
      expect(json['pubkey'], us.nostrKeyPair().publicKeyHex);
      expect(json['created_at'], now.millisecondsSinceEpoch ~/ 1000);
      expect(json['tags'], [
        ['sig', token.hex],
        ['d', 'temple:42'],
        ['p', temple.nostrHexPubkey],
        ['rating', '1'],
      ]);
      expect(event.eventIds, [json['id']]);
    },
  );

  test(
    'the websocket goes through a real SOCKS5 proxy with the client factory of the Tor sessions',
    () async {
      final fake = await relay(_RelayBehaviour.accept);
      final proxy = SocksServer();
      final forwarded = <String>[];
      final subscription = proxy.connections.listen((connection) async {
        forwarded.add(
          '${connection.desiredAddress.address}:${connection.desiredPort}',
        );
        await connection.forward();
      });
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      unawaited(proxy.addServerSocket(socket));
      try {
        final outcome = await transport(
          createHttpClient: (_) => const TorHttpClientFactory().create(
            TorProxyEndpoint(host: '127.0.0.1', port: socket.port),
          ),
        ).publish(fake.url, message, robot: us.sessionKey);
        expect(outcome, isA<NostrRelayAccepted>());
        expect(fake.received, message.relayMessages);
        // The proxy was asked for the relay by name, as Tor is asked for an onion service.
        expect(forwarded, ['127.0.0.1:${fake.url.port}']);
      } finally {
        await subscription.cancel();
        await proxy.closeAll();
      }
    },
  );
}

/// The message of a line of the app's log, without its time, its level or the console's colour codes: `<time>\t<level>\t<message>\t…`, so that nothing is ever looked for in the time (a test once failed on « 42 » in its microseconds).
String _messageOf(String line) {
  final plain = line.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');
  final fields = plain.split('\t');
  return (fields.length >= 3 ? fields[2] : plain).trim();
}

/// Every line printed is one of the transport's fixed lines, with a fixed word where a word varies, and holds nothing of the relay, the message, the robot or the order.
void _expectNothingTelling(
  List<String> printed,
  _FakeRelay relay,
  OutgoingNostrChatMessage message,
) {
  for (final line in printed) {
    final text = _messageOf(line);
    expect(
      text,
      matches(
        RegExp(
          r'^P2P Nostr (chat publication: [A-Za-z]+|relay connection failed \([A-Za-z]+\), retrying on a new Tor session)$',
        ),
      ),
    );
    for (final secret in [
      '127.0.0.1',
      'ws://',
      '/relay/',
      'a text that never reaches a log',
      ...message.eventIds,
      us.nostrKeyPair().publicKeyHex,
      us.hashId.hex,
      'temple/$tradeOrderId',
      'RobotSessionKey',
    ]) {
      expect(text, isNot(contains(secret)), reason: secret);
    }
    // The relay's port and the order's number, as whole numbers in the message only.
    for (final number in [relay.url.port, tradeOrderId]) {
      expect(text, isNot(matches(RegExp('\\b$number\\b'))), reason: '$number');
    }
  }
}

/// The client of the first session opened: its first [held] connections wait until [fail] is called for them, then fail as a connection the proxy refuses does; a connection asked for after them fails at once, the same way.
final class _HeldConnectionClient implements HttpClient {
  _HeldConnectionClient({int held = 1})
    : _asked = List.generate(held, (_) => Completer<void>()),
      _connections = List.generate(held, (_) => Completer<HttpClientRequest>());

  final List<Completer<void>> _asked;
  final List<Completer<HttpClientRequest>> _connections;

  /// The connections asked for.
  int calls = 0;

  /// Completes when held connection [index] (the first is 0) is asked for.
  Future<void> asked([int index = 0]) => _asked[index].future;

  /// Fails held connection [index].
  void fail([int index = 0]) => _connections[index].completeError(
    SocksClientConnectionCommandFailedException(
      CommandReplyCode.hostUnreachable,
    ),
  );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    final index = calls++;
    if (index < _connections.length) {
      _asked[index].complete();
      return _connections[index].future;
    }
    return Future.error(
      SocksClientConnectionCommandFailedException(
        CommandReplyCode.hostUnreachable,
      ),
    );
  }

  @override
  String? userAgent;

  @override
  bool autoUncompress = true;

  // Set by Dio's adapter before it asks for a connection.
  @override
  Duration? connectionTimeout;

  @override
  void close({bool force = false}) {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

HttpClient _socksRefusal(CommandReplyCode code) =>
    HttpClient()
      ..connectionFactory = (uri, proxyHost, proxyPort) async =>
          throw SocksClientConnectionCommandFailedException(code);

enum _RelayBehaviour {
  accept,
  refuseSecond,
  silent,
  closeAtOnce,
  noisy,
  notWebsocket,
}

/// A Nostr relay on the loopback, as strfry answers: `["OK", id, true, ""]` to each `["EVENT", event]`.
final class _FakeRelay {
  final HttpServer _server;
  final _RelayBehaviour _behaviour;
  final List<String> received = [];
  final List<String> paths = [];
  final Completer<void> connected = Completer<void>();
  final Completer<void> closed = Completer<void>();

  /// What the relay sends as soon as the websocket is open, when set.
  void Function(WebSocket socket)? onConnect;

  _FakeRelay._(this._server, this._behaviour) {
    _server.listen(_serve);
  }

  static Future<_FakeRelay> start(_RelayBehaviour behaviour) async =>
      _FakeRelay._(
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        behaviour,
      );

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/relay/');

  Future<void> _serve(HttpRequest request) async {
    paths.add(request.uri.path);
    if (_behaviour == _RelayBehaviour.notWebsocket ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    if (!connected.isCompleted) connected.complete();
    onConnect?.call(socket);
    if (_behaviour == _RelayBehaviour.closeAtOnce) {
      await socket.close();
      return;
    }
    var count = 0;
    socket.listen(
      (Object? frame) {
        final text = frame as String;
        received.add(text);
        final event =
            (jsonDecode(text) as List<dynamic>)[1] as Map<String, dynamic>;
        final id = event['id'] as String;
        count++;
        switch (_behaviour) {
          case _RelayBehaviour.accept:
            socket.add(jsonEncode(['OK', id, true, '']));
          case _RelayBehaviour.refuseSecond:
            socket.add(
              jsonEncode([
                'OK',
                id,
                count == 1,
                count == 1 ? '' : 'blocked: no',
              ]),
            );
          case _RelayBehaviour.noisy:
            socket
              ..add(jsonEncode(['NOTICE', 'hello']))
              ..add(jsonEncode(['OK', 'f' * 64, false, 'not yours']))
              ..add('x' * (maxRelayFrameLength + 1))
              ..add([1, 2, 3])
              ..add('not json')
              ..add(
                jsonEncode([
                  'OK',
                  id,
                  true,
                  'duplicate: already have this event',
                ]),
              );
          case _RelayBehaviour.silent ||
              _RelayBehaviour.closeAtOnce ||
              _RelayBehaviour.notWebsocket:
            break;
        }
      },
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
    );
  }

  Future<void> close() => _server.close(force: true);
}
