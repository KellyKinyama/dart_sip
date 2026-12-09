import 'dart:async';
import 'dart:io';

/// Binds an [HttpServer] (over TLS when [context] is given) that survives
/// clients that disconnect while being accepted.
///
/// `HttpServer` calls `setOption(tcpNoDelay)` on every accepted socket
/// with no error handling. A socket the client already closed (common
/// with scanners, which drop the connection right after the TLS
/// handshake) throws `SocketException: Socket has been closed` there,
/// and that error is uncaught and ends the process. This server probes
/// each socket with the same call first and drops the ones that fail.
/// The probe and `HttpServer`'s own call run in the same synchronous
/// turn, so a socket that passes the probe can't be closed before the
/// second call.
///
/// Closing the returned server also closes its listening socket.
Future<HttpServer> bindGuardedHttpServer(
  InternetAddress address,
  int port, {
  SecurityContext? context,
}) async {
  final guarded = context == null
      ? GuardedServerSocket.plain(await ServerSocket.bind(address, port))
      : GuardedServerSocket.secure(
          await SecureServerSocket.bind(address, port, context),
        );
  return _GuardedHttpServer(HttpServer.listenOn(guarded), guarded);
}

/// [inner] without the sockets that are already closed when accepted
/// (see [bindGuardedHttpServer]).
final class GuardedServerSocket extends Stream<Socket> implements ServerSocket {
  GuardedServerSocket.plain(ServerSocket socket)
      : _sockets = socket,
        address = socket.address,
        port = socket.port,
        _close = socket.close;

  GuardedServerSocket.secure(SecureServerSocket socket)
      : _sockets = socket,
        address = socket.address,
        port = socket.port,
        _close = socket.close;

  final Stream<Socket> _sockets;
  final Future<Object?> Function() _close;

  @override
  final InternetAddress address;

  @override
  final int port;

  /// Sockets dropped because the client had already gone.
  int dropped = 0;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _sockets.where(_usable).listen(
            onData,
            onError: onError,
            onDone: onDone,
            cancelOnError: cancelOnError,
          );

  bool _usable(Socket socket) {
    try {
      if (socket.address.type != InternetAddressType.unix) {
        socket.setOption(SocketOption.tcpNoDelay, true);
      }
      return true;
    } on SocketException {
      dropped++;
      try {
        socket.destroy();
      } on Object {
        // Already gone.
      }
      return false;
    }
  }

  @override
  Future<ServerSocket> close() async {
    await _close();
    return this;
  }
}

/// An [HttpServer] from [HttpServer.listenOn] that also closes [_socket],
/// which `listenOn` servers leave open.
final class _GuardedHttpServer extends StreamView<HttpRequest>
    implements HttpServer {
  _GuardedHttpServer(this._inner, this._socket) : super(_inner);

  final HttpServer _inner;
  final GuardedServerSocket _socket;

  @override
  Future<void> close({bool force = false}) async {
    await _socket.close();
    await _inner.close(force: force);
  }

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  bool get autoCompress => _inner.autoCompress;
  @override
  set autoCompress(bool value) => _inner.autoCompress = value;

  @override
  Duration? get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration? value) => _inner.idleTimeout = value;

  @override
  String? get serverHeader => _inner.serverHeader;
  @override
  set serverHeader(String? value) => _inner.serverHeader = value;

  @override
  set sessionTimeout(int value) => _inner.sessionTimeout = value;

  @override
  HttpHeaders get defaultResponseHeaders => _inner.defaultResponseHeaders;

  @override
  HttpConnectionsInfo connectionsInfo() => _inner.connectionsInfo();
}
