import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Where [HeldHandshakeClient] holds the event loop in the transport's own websocket handshake to a relay (`_upgradeRelay` of `TorCoordinatorTransport`).
enum HandshakeHold {
  /// While the relay's answer is taken off the client, before the transport checks its deadline once the websocket connected: the deadline passes a moment before that check.
  beforeDeadlineCheck,

  /// When the transport wraps the socket of the websocket, after that check and before the read or the publication watches the websocket (`_Deadline.watchSocket`), with no event in between (#327): the deadline passes in that window.
  afterDeadlineCheck,
}

/// An [HttpClient] in front of [_inner] that holds the event loop for [hold], once, at [at] of the handshake of a relay's websocket: a deadline shorter than [hold], started before, has passed when the transport goes on, at the step the test chooses, whatever the speed of the machine.
///
/// Only the members the transport uses on a relay's client, request, response and socket are passed on; any other fails the test.
final class HeldHandshakeClient implements HttpClient {
  final HttpClient _inner;
  final HandshakeHold at;
  final Duration hold;

  /// Whether the event loop was held.
  bool held = false;

  HeldHandshakeClient(this._inner, {required this.at, required this.hold});

  void _hold() {
    if (held) return;
    held = true;
    final waited = Stopwatch()..start();
    while (waited.elapsed < hold) {}
  }

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _HeldRequest(await _inner.openUrl(method, url), this);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HeldRequest implements HttpClientRequest {
  final HttpClientRequest _inner;
  final HeldHandshakeClient _client;

  _HeldRequest(this._inner, this._client);

  @override
  bool get followRedirects => _inner.followRedirects;

  @override
  set followRedirects(bool value) => _inner.followRedirects = value;

  @override
  int get maxRedirects => _inner.maxRedirects;

  @override
  set maxRedirects(int value) => _inner.maxRedirects = value;

  @override
  bool get persistentConnection => _inner.persistentConnection;

  @override
  set persistentConnection(bool value) => _inner.persistentConnection = value;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  Future<HttpClientResponse> close() async =>
      _HeldResponse(await _inner.close(), _client);

  @override
  void abort([Object? exception, StackTrace? stackTrace]) =>
      _inner.abort(exception, stackTrace);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HeldResponse extends StreamView<List<int>>
    implements HttpClientResponse {
  final HttpClientResponse _inner;
  final HeldHandshakeClient _client;

  _HeldResponse(this._inner, this._client) : super(_inner);

  @override
  int get statusCode => _inner.statusCode;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  Future<Socket> detachSocket() async {
    final socket = await _inner.detachSocket();
    switch (_client.at) {
      case HandshakeHold.beforeDeadlineCheck:
        _client._hold();
        return socket;
      case HandshakeHold.afterDeadlineCheck:
        return _HeldSocket(socket, _client);
    }
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The websocket's socket: the transport wraps it (its byte cap) at once after its deadline check, which is where the event loop is held.
final class _HeldSocket extends StreamView<Uint8List> implements Socket {
  final Socket _inner;
  final HeldHandshakeClient _client;

  _HeldSocket(this._inner, this._client) : super(_inner);

  @override
  Stream<S> transform<S>(StreamTransformer<Uint8List, S> transformer) {
    _client._hold();
    return super.transform(transformer);
  }

  @override
  Encoding get encoding => _inner.encoding;

  @override
  set encoding(Encoding value) => _inner.encoding = value;

  @override
  void add(List<int> data) => _inner.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(stream);

  @override
  Future<void> close() => _inner.close();

  @override
  Future<void> get done => _inner.done;

  @override
  Future<void> flush() => _inner.flush();

  @override
  void destroy() => _inner.destroy();

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
