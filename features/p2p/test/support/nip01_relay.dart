import 'dart:convert';
import 'dart:io';

/// A relay on the loopback that answers as the coordinators' relay of the reference does (strfry, `docker/strfry/strfry.conf`, RoboSats commit babf62e): each `REQ` with the stored events its filter matches (`kinds`, `#p`, `until`, `limit`), the newest first, the lowest id first on a tie (NIP-01), at most [bound] of them (`maxFilterLimit`, 500, whatever the filter's `limit` asks beyond), then its `EOSE`; a `CLOSE` ends nothing else (#310).
final class Nip01Relay {
  final HttpServer _server;

  /// The events the relay holds, as decoded JSON objects.
  final List<Map<String, Object?>> stored = [];

  /// Every message received, in order.
  final List<String> received = [];

  /// The most events given for one request.
  final int bound;

  Nip01Relay._(this._server, this.bound) {
    _server.listen(_serve);
  }

  static Future<Nip01Relay> start({int bound = 500}) async => Nip01Relay._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    bound,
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
                (until == null || (event['created_at'] as int) <= until))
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

/// An event of kind 1059 addressed to [identity], dated [createdAt], that is no note: what a third party who floods the identity sends (#310). Its `id` is [n] in hexadecimal on 64 characters; it has no `pubkey`, so a reader drops it before any key agreement.
Map<String, Object?> floodEvent(String identity, int n, int createdAt) => {
  'id': n.toRadixString(16).padLeft(64, '0'),
  'kind': 1059,
  'created_at': createdAt,
  'tags': [
    ['p', identity],
  ],
  'content': 'not a note',
};
