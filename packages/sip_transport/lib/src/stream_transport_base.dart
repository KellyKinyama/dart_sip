import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'endpoint.dart';
import 'inbound.dart';
import 'stream_framer.dart';
import 'transport.dart';
import 'transport_error.dart';

/// Default idle time after which a pooled outbound stream connection
/// (TCP or TLS) is closed. RFC 3261 §18 recommends keeping connections
/// open long enough to absorb in-flight retransmissions and responses;
/// a few minutes is typical for a SIP proxy.
const Duration streamDefaultIdleTimeout = Duration(minutes: 2);

/// Hard cap on a single SIP message on a stream transport (header block
/// + body). Anything larger is rejected and the connection torn down.
const int streamDefaultMaxMessageBytes = 1 << 20; // 1 MiB

/// Result of [StreamSipTransportBase.bindServer] — encapsulates the
/// listening socket so the base class can drive accept + close uniformly
/// regardless of whether the subclass bound a plain or TLS server.
class StreamServerHandle {
  StreamServerHandle({
    required this.address,
    required this.port,
    required this.connections,
    required this.close,
  });

  final InternetAddress address;
  final int port;
  final Stream<Socket> connections;
  final Future<void> Function() close;
}

/// Shared connection-pooled stream transport scaffolding for SIP over
/// TCP / TLS (RFC 3261 §18). Subclasses provide:
///   * [protocol] — the [TransportProtocol] tag stamped on emitted
///     endpoints (and validated on outbound sends).
///   * [bindServer] — how to open a listening server.
///   * [connectOutbound] — how to dial a peer for outbound traffic.
///
/// Everything else (framing, parse-error events, idle close, lifecycle)
/// is shared.
abstract base class StreamSipTransportBase implements SipTransport {
  StreamSipTransportBase({
    required this.idleTimeout,
    required this.maxMessageBytes,
  });

  final Duration idleTimeout;
  final int maxMessageBytes;

  static const SipParser _parser = SipParser();

  TransportProtocol get protocol;
  Future<StreamServerHandle> bindServer();
  Future<Socket> connectOutbound(InternetAddress address, int port);

  StreamServerHandle? _server;
  Endpoint? _local;
  StreamSubscription<Socket>? _serverSub;
  StreamController<InboundSipMessage>? _incoming;
  StreamController<TransportEvent>? _events;
  final Map<String, _StreamConn> _conns = <String, _StreamConn>{};
  var _started = false;
  var _closed = false;

  @override
  Endpoint get localEndpoint {
    final l = _local;
    if (l == null) throw StateError('transport not started');
    return l;
  }

  @override
  Stream<InboundSipMessage> get incoming {
    final c = _incoming;
    if (c == null) throw StateError('transport not started');
    return c.stream;
  }

  @override
  Stream<TransportEvent> get events {
    final c = _events;
    if (c == null) throw StateError('transport not started');
    return c.stream;
  }

  /// Live connection count (test / introspection helper).
  int get activeConnections => _conns.length;

  /// Tear down the pooled outbound connection (if any) to [dest]. The next
  /// [send] to that endpoint will dial a fresh socket. Intended for
  /// keep-alive driven flow recovery (RFC 5626 §4.4.1) when the existing
  /// connection is presumed dead but the OS has not yet noticed.
  ///
  /// Returns true if a pooled entry was actually dropped.
  bool dropConnection(Endpoint dest) {
    final key = _key(dest);
    final conn = _conns.remove(key);
    if (conn == null) return false;
    conn.dispose();
    return true;
  }

  @override
  Future<void> start() async {
    if (_started) throw StateError('transport already started');
    if (_closed) throw StateError('transport was closed');
    _started = true;
    _incoming = StreamController<InboundSipMessage>.broadcast();
    _events = StreamController<TransportEvent>.broadcast();
    final server = await bindServer();
    _server = server;
    _local = Endpoint(
      address: server.address,
      port: server.port,
      protocol: protocol,
    );
    _serverSub = server.connections.listen(
      _onAccept,
      onError: (Object e, StackTrace st) {
        // Inbound connection failed before we ever got a Socket
        // (typical: aborted TLS handshake). Surface as a transport
        // event keyed to our own local endpoint and keep listening.
        _events?.add(
          TransportParseError(source: _local!, error: e, bytesReceived: 0),
        );
      },
    );
  }

  void _onAccept(Socket socket) {
    final Endpoint remote;
    try {
      remote = Endpoint(
        address: socket.remoteAddress,
        port: socket.remotePort,
        protocol: protocol,
      );
    } on SocketException {
      // The peer hung up while being accepted (scanners do): its address
      // can no longer be read. Uncaught, this would end the process.
      try {
        socket.destroy();
      } on Object {
        // Already gone.
      }
      return;
    }
    _attachSocket(remote, socket);
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    if (!_started) throw StateError('transport not started');
    if (destination.protocol != protocol) {
      throw TransportError(
        '$runtimeType cannot send to ${destination.protocol.token}',
      );
    }
    final conn = await _connectionFor(destination);
    conn.touch();
    try {
      conn.socket.add(bytes);
    } on StateError catch (e) {
      // The socket was closed meanwhile.
      _dropConnection(conn);
      throw TransportError('connection to $destination closed: $e');
    }
  }

  Future<_StreamConn> _connectionFor(Endpoint dest) async {
    final key = _key(dest);
    final existing = _conns[key];
    if (existing != null && !existing.closed) return existing;
    final socket = await connectOutbound(dest.address, dest.port);
    return _attachSocket(dest, socket);
  }

  _StreamConn _attachSocket(Endpoint remote, Socket socket) {
    final key = _key(remote);
    final existing = _conns[key];
    if (existing != null) {
      // Last-writer-wins on key collision (peer reconnected before we
      // noticed close on the old socket). Drop the stale entry.
      existing.dispose();
    }
    final conn = _StreamConn(
      socket: socket,
      remote: remote,
      maxMessageBytes: maxMessageBytes,
    );
    _conns[key] = conn;

    // Write errors (a peer that reset the connection after we sent) are
    // reported only here; uncaught, they would end the process.
    unawaited(
      socket.done.then<void>(
        (_) {},
        onError: (Object e, StackTrace st) {
          if (!conn.closed) {
            _events?.add(
              TransportParseError(
                source: conn.remote,
                error: e,
                bytesReceived: 0,
              ),
            );
          }
          _dropConnection(conn);
        },
      ),
    );
    conn.subscription = socket.listen(
      (chunk) => _onChunk(conn, chunk),
      onError: (Object e, StackTrace st) {
        _events?.add(
          TransportParseError(source: conn.remote, error: e, bytesReceived: 0),
        );
        _dropConnection(conn);
      },
      onDone: () => _dropConnection(conn),
      cancelOnError: true,
    );
    _scheduleIdleClose(conn);
    return conn;
  }

  void _onChunk(_StreamConn conn, Uint8List chunk) {
    conn.touch();
    final Iterable<Uint8List> completed;
    try {
      completed = conn.framer.add(chunk).toList(growable: false);
    } on FormatException catch (e) {
      _events?.add(
        TransportParseError(
          source: conn.remote,
          error: e,
          bytesReceived: chunk.length,
        ),
      );
      _dropConnection(conn);
      return;
    }
    for (final msgBytes in completed) {
      final SipMessage parsed;
      try {
        parsed = _parser.parse(msgBytes);
      } on SipParseError catch (e) {
        _events?.add(
          TransportParseError(
            source: conn.remote,
            error: e,
            bytesReceived: msgBytes.length,
          ),
        );
        _dropConnection(conn);
        return;
      }
      _incoming?.add(
        InboundSipMessage(
          message: parsed,
          source: conn.remote,
          local: _local!,
          receivedAt: DateTime.now(),
        ),
      );
    }
  }

  void _scheduleIdleClose(_StreamConn conn) {
    conn.idleTimer?.cancel();
    conn.idleTimer = Timer(idleTimeout, () {
      if (conn.closed) return;
      final since = DateTime.now().difference(conn.lastActivity);
      if (since >= idleTimeout) {
        _dropConnection(conn);
      } else {
        _scheduleIdleClose(conn);
      }
    });
  }

  void _dropConnection(_StreamConn conn) {
    final key = _key(conn.remote);
    if (identical(_conns[key], conn)) _conns.remove(key);
    conn.dispose();
  }

  static String _key(Endpoint e) {
    final host = e.isIPv6 ? '[${e.address.address}]' : e.address.address;
    return '$host:${e.port}';
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _serverSub?.cancel();
    _serverSub = null;
    await _server?.close();
    _server = null;
    for (final c in _conns.values.toList(growable: false)) {
      c.dispose();
    }
    _conns.clear();
    await _incoming?.close();
    await _events?.close();
    _incoming = null;
    _events = null;
  }
}

class _StreamConn {
  _StreamConn({
    required this.socket,
    required this.remote,
    required int maxMessageBytes,
  })  : framer = SipStreamFramer(maxMessageBytes: maxMessageBytes),
        lastActivity = DateTime.now();

  final Socket socket;
  final Endpoint remote;
  final SipStreamFramer framer;
  StreamSubscription<Uint8List>? subscription;
  Timer? idleTimer;
  DateTime lastActivity;
  var closed = false;

  void touch() {
    lastActivity = DateTime.now();
  }

  void dispose() {
    if (closed) return;
    closed = true;
    idleTimer?.cancel();
    idleTimer = null;
    subscription?.cancel();
    subscription = null;
    socket.destroy();
  }
}
