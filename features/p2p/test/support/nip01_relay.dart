import 'dart:convert';
import 'dart:io';

/// A relay on the loopback that answers each `REQ` with the stored events its filter matches (`kinds`, `#p`, `until` inclusive, `limit`), the newest first, the lowest id first on a tie as NIP-01 orders them, at most [bound] of them (500, the `maxFilterLimit` of the coordinators' relay of the reference, `docker/strfry/strfry.conf`, RoboSats commit babf62e, whatever the filter's `limit` asks beyond), then its `EOSE`; a `CLOSE` ends nothing else (#310). The reference's relay (strfry) orders a tie otherwise, the event it received last first; what the read relies on is only that the order is the same from one request to the next.
///
/// [untilExclusive] reads `until` as exclusive, and [emptyAfterFirstPage] answers every request with `until` with its `EOSE` alone: relays that do not read a page as the reference's does.
final class Nip01Relay {
  final HttpServer _server;

  /// The events the relay holds, as decoded JSON objects.
  final List<Map<String, Object?>> stored = [];

  /// Every message received, in order.
  final List<String> received = [];

  /// The most events given for one request.
  final int bound;

  final bool untilExclusive;
  final bool emptyAfterFirstPage;

  Nip01Relay._(
    this._server,
    this.bound, {
    required this.untilExclusive,
    required this.emptyAfterFirstPage,
  }) {
    _server.listen(_serve);
  }

  static Future<Nip01Relay> start({
    int bound = 500,
    bool untilExclusive = false,
    bool emptyAfterFirstPage = false,
  }) async => Nip01Relay._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    bound,
    untilExclusive: untilExclusive,
    emptyAfterFirstPage: emptyAfterFirstPage,
  );

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/relay/');

  /// The filters of the `REQ`s received, in order, as decoded JSON objects.
  List<Map<String, Object?>> get requests => [
    for (final text in received)
      if (jsonDecode(text) case ['REQ', _, final Map<String, Object?> filter])
        filter,
  ];

  Future<void> _serve(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((Object? frame) {
      final text = frame as String;
      received.add(text);
      if (jsonDecode(text) case [
        'REQ',
        final String id,
        final Map<String, Object?> filter,
      ]) {
        if (emptyAfterFirstPage && filter.containsKey('until')) {
          socket.add(jsonEncode(['EOSE', id]));
          return;
        }
        for (final event in _matching(filter)) {
          socket.add(jsonEncode(['EVENT', id, event]));
        }
        socket.add(jsonEncode(['EOSE', id]));
      }
    });
  }

  List<Map<String, Object?>> _matching(Map<String, Object?> filter) {
    final kinds = (filter['kinds'] as List<Object?>?)?.cast<int>();
    final addressees = (filter['#p'] as List<Object?>?)?.cast<String>();
    final until = filter['until'] as int?;
    final limit = filter['limit'] as int?;
    final chosen =
        [
          for (final event in stored)
            if ((kinds == null || kinds.contains(event['kind'])) &&
                (addressees == null ||
                    (event['tags'] as List<Object?>).any(
                      (tag) =>
                          tag is List<Object?> &&
                          tag.length >= 2 &&
                          tag[0] == 'p' &&
                          addressees.contains(tag[1]),
                    )) &&
                (until == null ||
                    (untilExclusive
                        ? (event['created_at'] as int) < until
                        : (event['created_at'] as int) <= until)))
              event,
        ]..sort((a, b) {
          final byDate = (b['created_at'] as int).compareTo(
            a['created_at'] as int,
          );
          return byDate != 0
              ? byDate
              : (a['id'] as String).compareTo(b['id'] as String);
        });
    final most = limit == null || limit > bound ? bound : limit;
    return chosen.take(most).toList();
  }

  Future<void> close() => _server.close(force: true);
}

/// An event of kind 1059 addressed to [identity], dated [createdAt], that is no note: what a third party who floods the identity sends (#310). Its `id` is [n] in hexadecimal on 64 characters.
///
/// Without [pubkey] it is a cheap flood: no `pubkey`, so a reader drops it before any key agreement. With [pubkey], a key of a curve point, and a content of the size and version of a NIP-44 payload whose MAC is wrong, it is what a third party really sends (a throwaway key, NIP-59): a reader pays a key agreement and an HMAC for it before dropping it.
Map<String, Object?> floodEvent(
  String identity,
  int n,
  int createdAt, {
  String? pubkey,
}) => {
  'id': n.toRadixString(16).padLeft(64, '0'),
  'pubkey': ?pubkey,
  'kind': 1059,
  'created_at': createdAt,
  'tags': [
    ['p', identity],
  ],
  'content': pubkey == null ? 'not a note' : _falsePayload,
};

/// Version 2, a zero nonce, 34 bytes of ciphertext and a wrong MAC: 99 bytes, the shortest payload NIP-44 reads.
final String _falsePayload = base64.encode([2, ...List.filled(98, 0)]);
