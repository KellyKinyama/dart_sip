import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'endpoint.dart';
import 'inbound.dart';
import 'transport.dart';
import 'transport_error.dart';

/// IANA-registered WebSocket subprotocol token for SIP (RFC 7118 §6).
const String sipWebSocketSubprotocol = 'sip';

/// Hard cap on a single SIP message carried in a WebSocket frame.
const int wsDefaultMaxMessageBytes = 1 << 20; // 1 MiB

/// Shared scaffolding for SIP-over-WebSocket (RFC 7118).
///
/// Frame boundaries are message boundaries — there is no stream framer
/// here. Inbound frames may be binary (preferred per RFC 7118 §5) or
/// text (must be UTF-8). The text-frame keep-alive sequences `CRLF` and
/// `CRLFCRLF` from RFC 7118 §5 are silently dropped. Outbound sends
/// always use binary frames.
abstract base class WebSocketSipTransportBase implements SipTransport {
  WebSocketSipTransportBase({this.maxMessageBytes = wsDefaultMaxMessageBytes});

  final int maxMessageBytes;

  static const SipParser _parser = SipParser();

  TransportProtocol get protocol;

  /// URL scheme used to build outbound connect URIs (`ws` or `wss`).
  String get urlScheme;

  /// Bind the listening HTTP server. WS binds plain; WSS binds with a
  /// `SecurityContext`.
  Future<HttpServer> bindServer();

  /// Dial an outbound WebSocket to [dest]. Subclasses can override to
  /// inject a custom `HttpClient` (e.g. to trust self-signed certs).
  Future<WebSocket> connectClient(Endpoint dest) {
    final host = dest.isIPv6
        ? '[${dest.address.address}]'
        : dest.address.address;
    return WebSocket.connect(
      '$urlScheme://$host:${dest.port}',
      protocols: const [sipWebSocketSubprotocol],
    );
  }

  HttpServer? _server;
  Endpoint? _local;
  StreamSubscription<HttpRequest>? _serverSub;
  StreamController<InboundSipMessage>? _incoming;
  StreamController<TransportEvent>? _events;
  final Map<String, _WsConn> _conns = <String, _WsConn>{};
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

  int get activeConnections => _conns.length;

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
    _serverSub = server.listen(
      _onRequest,
      onError: (Object e, StackTrace st) {
        _events?.add(
          TransportParseError(source: _local!, error: e, bytesReceived: 0),
        );
      },
    );
  }

  Future<void> _onRequest(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response
        ..statusCode = HttpStatus.upgradeRequired
        ..headers.add('Upgrade', sipWebSocketSubprotocol);
      await request.response.close();
      return;
    }
    final WebSocket ws;
    try {
      ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: _selectSubprotocol,
      );
    } on Object catch (e) {
      _events?.add(
        TransportParseError(source: _local!, error: e, bytesReceived: 0),
      );
      return;
    }
    final info = request.connectionInfo;
    if (info == null) {
      await ws.close();
      return;
    }
    final remote = Endpoint(
      address: info.remoteAddress,
      port: info.remotePort,
      protocol: protocol,
    );
    _attachSocket(remote, ws);
  }

  static String _selectSubprotocol(List<String> protocols) {
    if (protocols.contains(sipWebSocketSubprotocol)) {
      return sipWebSocketSubprotocol;
    }
    throw const WebSocketException('SIP subprotocol "sip" required');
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
    // Force binary frame (RFC 7118 §5): pass Uint8List so dart:io's
    // WebSocket sink chooses opcode 0x2.
    conn.socket.add(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
  }

  Future<_WsConn> _connectionFor(Endpoint dest) async {
    final key = _key(dest);
    final existing = _conns[key];
    if (existing != null && !existing.closed) return existing;
    final ws = await connectClient(dest);
    return _attachSocket(dest, ws);
  }

  _WsConn _attachSocket(Endpoint remote, WebSocket ws) {
    final key = _key(remote);
    final existing = _conns[key];
    if (existing != null) existing.dispose();
    final conn = _WsConn(socket: ws, remote: remote);
    _conns[key] = conn;
    conn.subscription = ws.listen(
      (Object? data) => _onMessage(conn, data),
      onError: (Object e, StackTrace st) {
        _events?.add(
          TransportParseError(source: remote, error: e, bytesReceived: 0),
        );
        _dropConnection(conn);
      },
      onDone: () => _dropConnection(conn),
      cancelOnError: true,
    );
    return conn;
  }

  void _onMessage(_WsConn conn, Object? data) {
    final Uint8List bytes;
    if (data is String) {
      if (_isKeepAliveText(data)) return;
      bytes = Uint8List.fromList(utf8.encode(data));
    } else if (data is List<int>) {
      if (_isKeepAliveBytes(data)) return;
      bytes = data is Uint8List ? data : Uint8List.fromList(data);
    } else {
      _events?.add(
        TransportParseError(
          source: conn.remote,
          error: 'unsupported WebSocket frame type: ${data.runtimeType}',
          bytesReceived: 0,
        ),
      );
      return;
    }
    if (bytes.length > maxMessageBytes) {
      _events?.add(
        TransportParseError(
          source: conn.remote,
          error: FormatException('SIP message exceeds $maxMessageBytes bytes'),
          bytesReceived: bytes.length,
        ),
      );
      _dropConnection(conn);
      return;
    }
    final SipMessage parsed;
    try {
      parsed = _parser.parse(bytes);
    } on SipParseError catch (e) {
      _events?.add(
        TransportParseError(
          source: conn.remote,
          error: e,
          bytesReceived: bytes.length,
        ),
      );
      // RFC 7118 frames are self-delimited; a single bad frame does
      // NOT desync the rest of the connection. Keep it open.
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

  static bool _isKeepAliveText(String s) => s == '\r\n' || s == '\r\n\r\n';

  static bool _isKeepAliveBytes(List<int> b) {
    if (b.length == 2) return b[0] == 0x0D && b[1] == 0x0A;
    if (b.length == 4) {
      return b[0] == 0x0D && b[1] == 0x0A && b[2] == 0x0D && b[3] == 0x0A;
    }
    return false;
  }

  void _dropConnection(_WsConn conn) {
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
    await _server?.close(force: true);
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

class _WsConn {
  _WsConn({required this.socket, required this.remote});

  final WebSocket socket;
  final Endpoint remote;
  StreamSubscription<dynamic>? subscription;
  var closed = false;

  void dispose() {
    if (closed) return;
    closed = true;
    subscription?.cancel();
    subscription = null;
    socket.close().ignore();
  }
}
