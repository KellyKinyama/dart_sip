import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' as q;
// installInitialKeys: dart_quiche doesn't export it (its own echo server
// imports it the same way).
// ignore: implementation_imports
import 'package:dart_quiche/src/handshake_keys.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// The ALPN token of SIP over QUIC.
const sipQuicAlpn = 'sip';

/// SIP over QUIC (RFC 9000, TLS 1.3 per RFC 9001), ALPN [sipQuicAlpn].
///
/// There is no RFC for SIP over QUIC yet; this is dart_sip's mapping:
///
/// * **One bidirectional stream per transaction.** A request opens a
///   new stream from its sender; every response to it comes back on that
///   stream. Unrelated transactions never wait for each other (no
///   head-of-line blocking, unlike TCP or TLS).
/// * Messages on a stream are framed like SIP over TCP (RFC 3261 §18.3,
///   `Content-Length`).
/// * **Stream ends.** A non-INVITE request is sent with FIN. An INVITE's
///   sender keeps its side open until the final response: after a 2xx it
///   ends it (the ACK for a 2xx is its own transaction, on a new stream);
///   after a non-2xx it sends the ACK on the INVITE's stream, then FIN.
///   The responder ends its side with the final response. An ACK opens a
///   stream it ends at once; the receiver ends its side when it arrives.
///   A final response repeated after that (2xx retransmission) is dropped:
///   QUIC is reliable.
/// * **Keep-alive.** The side that opened a connection sends a stream of
///   just CRLF every [keepAliveInterval] (RFC 5626 §4.4.1 style), which
///   keeps the QUIC idle timer and NAT bindings alive.
///
/// One UDP socket serves both roles: with a [certificate] it accepts
/// connections (it is the TLS server); it dials peers it has no
/// connection with, verifying their certificate as [verifyPeer] and
/// [serverNameFor] say. Endpoints carry [TransportProtocol.quic].
final class QuicSipTransport implements SipTransport {
  QuicSipTransport({
    required this.bindAddress,
    this.port = 443,
    this.certificate,
    this.serverNameFor,
    this.verifyPeer = true,
    this.trustStore,
    this.idleTimeout = const Duration(minutes: 5),
    this.keepAliveInterval = const Duration(seconds: 25),
    this.handshakeTimeout = const Duration(seconds: 10),
    this.maxMessageBytes = streamDefaultMaxMessageBytes,
  });

  final InternetAddress bindAddress;
  final int port;

  /// The server certificate; `null` for a client-only transport (it
  /// accepts no connections).
  final q.EcdsaCert? certificate;

  /// The host name to verify a peer's certificate against when dialling
  /// it (`null`: no host-name check).
  final String? Function(Endpoint peer)? serverNameFor;

  /// Check certificates of peers the transport dials (validity, and the
  /// host name when [serverNameFor] gives one). Off for tests with
  /// self-signed peers.
  final bool verifyPeer;

  /// Trust anchors for full chain validation of dialled peers.
  final q.TrustStore? trustStore;

  /// QUIC `max_idle_timeout`: a connection without packets this long is
  /// dropped.
  final Duration idleTimeout;
  final Duration keepAliveInterval;
  final Duration handshakeTimeout;
  final int maxMessageBytes;

  static const SipParser _parser = SipParser();

  RawDatagramSocket? _socket;
  _SendQueue? _out;
  Endpoint? _local;
  StreamController<InboundSipMessage>? _incoming;
  StreamController<TransportEvent>? _events;
  final Map<String, _Conn> _conns = {};
  final Random _rng = Random.secure();
  var _started = false;
  var _closed = false;

  @override
  Endpoint get localEndpoint =>
      _local ?? (throw StateError('transport not started'));

  @override
  Stream<InboundSipMessage> get incoming =>
      (_incoming ?? (throw StateError('transport not started'))).stream;

  @override
  Stream<TransportEvent> get events =>
      (_events ?? (throw StateError('transport not started'))).stream;

  /// Live connection count (test / introspection helper).
  int get activeConnections => _conns.length;

  /// Streams open on the connection with [peer] (test helper).
  int streamsWith(Endpoint peer) => _conns[_key(peer)]?.streams.length ?? 0;

  @override
  Future<void> start() async {
    if (_started) throw StateError('transport already started');
    if (_closed) throw StateError('transport was closed');
    _started = true;
    _incoming = StreamController<InboundSipMessage>.broadcast();
    _events = StreamController<TransportEvent>.broadcast();
    final socket = await RawDatagramSocket.bind(bindAddress, port);
    _socket = socket;
    _out = _SendQueue(socket);
    _local = Endpoint(
      address: socket.address,
      port: socket.port,
      protocol: TransportProtocol.quic,
    );
    socket.listen((e) {
      if (e == RawSocketEvent.write) return _out?.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        _onDatagram(d!);
      }
    });
  }

  /// Drops the connection with [dest] (next [send] dials a new one).
  bool dropConnection(Endpoint dest) {
    final c = _conns[_key(dest)];
    if (c == null) return false;
    _close(c, reason: 'dropped');
    return true;
  }

  // ---------------------------------------------------------------- in

  void _onDatagram(Datagram d) {
    if (_closed) return;
    var c = _conns[_key2(d.address, d.port)];
    if (c == null) {
      c = _accept(d);
      if (c == null) return;
    }
    try {
      c.conn.recvDatagram(d.data);
    } on Object catch (e) {
      _event(c.remote, e, d.data.length);
    }
    _drive(c);
  }

  /// A new connection from [d]'s source, when it is a QUIC v1 Initial
  /// and the transport has a certificate.
  _Conn? _accept(Datagram d) {
    final cert = certificate;
    if (cert == null || d.data.isEmpty || (d.data[0] & 0x80) == 0) {
      return null;
    }
    try {
      if (q.Connection.unsupportedInitialVersion(d.data) != null) {
        final hdr = q.Header.fromBytes(q.Octets.withSlice(d.data), 0);
        _out!.send(
          q.Connection.versionNegotiationPacket(
            clientDcid: hdr.dcid.bytes,
            clientScid: hdr.scid.bytes,
            rng: _rng,
          ),
          d.address,
          d.port,
        );
        return null;
      }
      final hdr = q.Header.fromBytes(q.Octets.withSlice(d.data), 8);
      if (hdr.ty != q.PacketType.initial) return null;
      final odcid = hdr.dcid.bytes;
      final conn = q.Connection(
        localCid: _cid(),
        isServer: true,
        peerCid: hdr.scid.bytes,
      )..spaces.installInitialKeys(
          cid: odcid,
          version: q.protocolVersionV1,
          isServer: true,
        );
      conn.setLocalMaxIdleTimeout(idleTimeout.inMilliseconds);
      final c = _Conn(
        remote: Endpoint(
          address: d.address,
          port: d.port,
          protocol: TransportProtocol.quic,
        ),
        conn: conn,
        server: q.TlsServerDriver(
          conn: conn,
          serverCert: cert,
          originalDcid: odcid,
          alpn: sipQuicAlpn,
        ),
        firstStream: 1,
      );
      _conns[_key(c.remote)] = c;
      return c;
    } on Object catch (e) {
      _event(
        Endpoint(
          address: d.address,
          port: d.port,
          protocol: TransportProtocol.quic,
        ),
        e,
        d.data.length,
      );
      return null;
    }
  }

  /// Runs TLS, reads streams, sends what is due and re-arms the timer.
  void _drive(_Conn c) {
    if (c.closed) return;
    try {
      while (c.server?.poll() ?? c.client!.poll()) {}
    } on Object catch (e) {
      _event(c.remote, e, 0);
      return _close(c, reason: 'handshake failed');
    }
    if (!c.ready.isCompleted && c.established) {
      final alpn = c.client?.negotiatedAlpn;
      if (c.client != null && alpn != sipQuicAlpn) {
        c.ready.completeError(TransportError(
            'QUIC peer ${c.remote} speaks ALPN "$alpn", not "$sipQuicAlpn"'));
        return _close(c, reason: 'alpn mismatch', app: true);
      }
      c.ready.complete();
      if (c.client != null) _startKeepAlive(c);
    }
    if (c.established) _read(c);
    _flush(c);
    if (c.conn.isDraining) return _forget(c);
    _arm(c);
  }

  void _read(_Conn c) {
    final live = c.conn.streamIds.toList(growable: false);
    // Streams QUIC has freed needn't be remembered as retired.
    c.retired.retainAll(live);
    for (final id in live) {
      // Done with: only the peer's FIN may still come.
      if (c.retired.contains(id)) continue;
      final s = c.streams[id] ??= _Stream(id, maxMessageBytes);
      while (c.conn.streamReadable(id)) {
        final (n, fin) = c.conn.streamRecv(id, c.scratch);
        if (n > 0) _receive(c, s, Uint8List.sublistView(c.scratch, 0, n));
        if (fin) s.finReceived = true;
        if (n == 0) break;
      }
      // A peer stream that carried no request (a keep-alive): nothing
      // will be answered on it.
      if (s.finReceived && !s.local && s.method == null) {
        _finish(c, s);
        _retire(c, s);
      }
    }
  }

  void _receive(_Conn c, _Stream s, Uint8List chunk) {
    final Iterable<Uint8List> messages;
    try {
      messages = s.framer.add(chunk).toList(growable: false);
    } on FormatException catch (e) {
      _event(c.remote, e, chunk.length);
      c.conn.streamReset(s.id, 0);
      return;
    }
    for (final bytes in messages) {
      final SipMessage msg;
      try {
        msg = _parser.parse(bytes);
      } on SipParseError catch (e) {
        _event(c.remote, e, bytes.length);
        continue;
      }
      switch (msg) {
        case SipRequest(:final method):
          final key = _requestKey(msg);
          if (key != null) {
            c.byTransaction[key] = s.id;
            s.keys.add(key);
          }
          if (method == 'ACK') {
            // Answered by nothing: its stream (its own, or the INVITE's
            // after a non-2xx) is done.
            _finish(c, s);
            _retire(c, s);
          } else {
            s.method ??= method;
          }
        case SipResponse(:final statusCode):
          if (statusCode >= 200 && s.local) {
            if (!s.invite) {
              _retire(c, s);
            } else if (statusCode < 300) {
              // The ACK of a 2xx is a transaction of its own.
              _finish(c, s);
              _retire(c, s);
            }
            // After a non-2xx the ACK comes here; [send] retires it.
          }
      }
      _incoming?.add(
        InboundSipMessage(
          message: msg,
          source: c.remote,
          local: _local!,
          receivedAt: DateTime.now(),
        ),
      );
    }
  }

  // --------------------------------------------------------------- out

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    if (!_started || _closed) throw StateError('transport not started');
    if (destination.protocol != TransportProtocol.quic) {
      throw TransportError(
          '$runtimeType cannot send to ${destination.protocol.token}');
    }
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final SipMessage msg;
    try {
      msg = _parser.parse(data);
    } on SipParseError catch (e) {
      throw TransportError('not a SIP message: $e');
    }
    final c = await _connectionFor(destination);
    try {
      await c.ready.future.timeout(handshakeTimeout);
    } on TimeoutException {
      _close(c, reason: 'handshake timeout');
      throw TransportError('QUIC handshake with $destination timed out');
    }
    if (c.closed) throw TransportError('connection to $destination closed');

    switch (msg) {
      case SipRequest(:final method):
        final key = _requestKey(msg);
        final existing = key == null ? null : c.byTransaction[key];
        final s =
            (existing == null ? null : c.streams[existing]) ?? _open(c, key);
        if (method == 'INVITE') s.invite = true;
        // Only an INVITE waits on its stream (for the ACK of a non-2xx).
        _write(c, s, data, fin: method != 'INVITE');
        if (method == 'ACK') _retire(c, s);
      case SipResponse(:final statusCode):
        final key = _responseKey(msg);
        final id = key == null ? null : c.byTransaction[key];
        // A final response repeated after its transaction ended (a 2xx
        // retransmission): QUIC already delivered the first.
        if (id == null && key != null && c.finished.containsKey(key)) {
          return;
        }
        final s = (id == null ? null : c.streams[id]) ?? _open(c, null);
        final last = statusCode >= 200;
        _write(c, s, data, fin: last);
        // After a non-2xx final to an INVITE its ACK still comes here.
        if (last && (s.method != 'INVITE' || statusCode < 300)) {
          _retire(c, s);
        }
    }
    _flush(c);
    _arm(c);
  }

  Future<_Conn> _connectionFor(Endpoint dest) async {
    final existing = _conns[_key(dest)];
    if (existing != null && !existing.closed) return existing;
    if (_out == null) throw StateError('transport not started');
    final dcid = _cid();
    final conn = q.Connection(localCid: _cid(), isServer: false, peerCid: dcid)
      ..spaces.installInitialKeys(
        cid: dcid,
        version: q.protocolVersionV1,
        isServer: false,
      );
    conn.setLocalMaxIdleTimeout(idleTimeout.inMilliseconds);
    final name = serverNameFor?.call(dest);
    final client = q.TlsClientDriver(
      conn: conn,
      hostname: name ?? dest.address.address,
      verifyHostname: verifyPeer && name != null,
      verifyValidity: verifyPeer,
      trustStore: trustStore,
      alpns: const [sipQuicAlpn],
    );
    final c = _Conn(remote: dest, conn: conn, client: client, firstStream: 0);
    _conns[_key(dest)] = c;
    client.start();
    _flush(c);
    _arm(c);
    return c;
  }

  /// A new stream of ours on [c] (client-initiated ids are 0, 4, 8, ...;
  /// server-initiated 1, 5, 9, ...: RFC 9000 §2.1).
  _Stream _open(_Conn c, String? key) {
    final s = _Stream(c.nextStream, maxMessageBytes)..local = true;
    c.nextStream += 4;
    c.streams[s.id] = s;
    if (key != null) {
      c.byTransaction[key] = s.id;
      s.keys.add(key);
    }
    return s;
  }

  void _write(_Conn c, _Stream s, Uint8List data, {required bool fin}) {
    // A final response repeated after the stream ended (a 2xx
    // retransmission): QUIC already delivered the first.
    if (s.finSent) return;
    try {
      c.conn.streamSend(s.id, data, fin: fin);
    } on Object catch (e) {
      throw TransportError('QUIC stream ${s.id} to ${c.remote}: $e');
    }
    if (fin) s.finSent = true;
    s.touch();
  }

  /// Ends our side of [s] (an empty STREAM frame with FIN).
  void _finish(_Conn c, _Stream s) {
    if (s.finSent) return;
    try {
      c.conn.streamSend(s.id, Uint8List(0), fin: true);
    } on Object {
      // The stream is gone (reset by the peer).
    }
    s.finSent = true;
  }

  /// Forgets [s]: its transaction is over. QUIC frees the stream itself
  /// once both sides' FIN are in and acknowledged.
  void _retire(_Conn c, _Stream s) {
    c.streams.remove(s.id);
    c.retired.add(s.id);
    final now = DateTime.now();
    c.finished.removeWhere((_, at) => now.difference(at) > _finishedFor);
    for (final k in s.keys) {
      c.finished[k] = now;
    }
    for (final k in s.keys) {
      if (c.byTransaction[k] == s.id) c.byTransaction.remove(k);
    }
  }

  void _startKeepAlive(_Conn c) {
    c.keepAlive?.cancel();
    c.keepAlive = Timer.periodic(keepAliveInterval, (_) {
      if (c.closed) return;
      final s = _open(c, null);
      _write(c, s, _crlfCrlf, fin: true);
      _retire(c, s);
      _flush(c);
      _arm(c);
    });
  }

  static final _crlfCrlf = Uint8List.fromList('\r\n\r\n'.codeUnits);

  /// How long a finished transaction is remembered, so late repeats of
  /// its final response are dropped: 64*T1, as long as a UAS repeats a
  /// 2xx (RFC 3261 §13.3.1.4).
  static const _finishedFor = Duration(seconds: 32);

  void _flush(_Conn c) {
    final out = _out;
    if (out == null) return;
    while (true) {
      final Uint8List? d;
      try {
        d = c.conn.sendNext();
      } on Object catch (e) {
        _event(c.remote, e, 0);
        return;
      }
      if (d == null) return;
      out.send(d, c.remote.address, c.remote.port);
    }
  }

  /// Wakes [c] for loss recovery or its idle timeout, whichever is first.
  void _arm(_Conn c) {
    c.timer?.cancel();
    final times = [
      c.conn.recovery.lossDetectionTimer,
      c.conn.idleTimeoutDeadline(),
    ].whereType<DateTime>();
    if (times.isEmpty) return;
    final at = times.reduce((a, b) => a.isBefore(b) ? a : b);
    var wait = at.difference(DateTime.now());
    if (wait.isNegative) wait = Duration.zero;
    c.timer = Timer(wait, () {
      if (c.closed) return;
      c.conn.onTimeout(DateTime.now());
      _drive(c);
    });
  }

  void _close(_Conn c, {required String reason, bool app = false}) {
    if (c.closed) return;
    try {
      c.conn.closeApplication(appErrorCode: app ? 0x10 : 0, reason: reason);
      _flush(c);
    } on Object {
      // Already closing.
    }
    _forget(c);
  }

  void _forget(_Conn c) {
    c.dispose();
    if (identical(_conns[_key(c.remote)], c)) _conns.remove(_key(c.remote));
    if (!c.ready.isCompleted) {
      c.ready.completeError(TransportError('connection to ${c.remote} closed'));
      // Nobody may be waiting.
      c.ready.future.ignore();
    }
  }

  void _event(Endpoint source, Object error, int bytes) => _events?.add(
        TransportParseError(source: source, error: error, bytesReceived: bytes),
      );

  /// A request's transaction on a connection: its branch, and the method
  /// (an ACK belongs to its INVITE: for a non-2xx it shares the branch).
  static String? _requestKey(SipRequest r) {
    final branch = r.parseVias().firstOrNull?.branch;
    if (branch == null) return null;
    return '$branch ${r.method == 'ACK' ? 'INVITE' : r.method}';
  }

  static String? _responseKey(SipResponse r) {
    final branch = r.parseVias().firstOrNull?.branch;
    if (branch == null) return null;
    try {
      return '$branch ${r.parseCSeq().method}';
    } on SipParseError {
      return null;
    }
  }

  Uint8List _cid() =>
      Uint8List.fromList(List.generate(8, (_) => _rng.nextInt(256)));

  static String _key(Endpoint e) => _key2(e.address, e.port);
  static String _key2(InternetAddress a, int port) => '${a.address}:$port';

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final c in _conns.values.toList(growable: false)) {
      _close(c, reason: 'shutdown');
    }
    _conns.clear();
    // Let the CONNECTION_CLOSE packets leave.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _out?.dispose();
    _socket?.close();
    _socket = null;
    await _incoming?.close();
    await _events?.close();
  }
}

final class _Conn {
  _Conn({
    required this.remote,
    required this.conn,
    required int firstStream,
    this.server,
    this.client,
  }) : nextStream = firstStream;

  final Endpoint remote;
  final q.Connection conn;
  final q.TlsServerDriver? server;
  final q.TlsClientDriver? client;
  final Map<int, _Stream> streams = {};

  /// Streams whose transaction is over but QUIC still tracks.
  final Set<int> retired = {};

  /// Keys of finished transactions, and when they finished.
  final Map<String, DateTime> finished = {};

  /// Transaction key → the stream it runs on.
  final Map<String, int> byTransaction = {};
  int nextStream;
  final Completer<void> ready = Completer<void>();
  final Uint8List scratch = Uint8List(16384);
  Timer? timer;
  Timer? keepAlive;
  var closed = false;

  bool get established =>
      server?.handshakeComplete ?? client!.handshakeComplete;

  void dispose() {
    closed = true;
    timer?.cancel();
    keepAlive?.cancel();
  }
}

final class _Stream {
  _Stream(this.id, int maxMessageBytes)
      : framer = SipStreamFramer(maxMessageBytes: maxMessageBytes);

  final int id;
  final SipStreamFramer framer;
  final List<String> keys = [];

  /// We opened it (we sent the request).
  var local = false;

  /// Our INVITE on it awaits its final response.
  var invite = false;

  /// The method of the peer's request on it.
  String? method;
  var finSent = false;
  var finReceived = false;
  DateTime lastActivity = DateTime.now();

  void touch() => lastActivity = DateTime.now();
}

/// Datagrams in order, waiting when the socket refuses one (Windows does
/// for back-to-back sends), retried on write events and on a short timer.
final class _SendQueue {
  _SendQueue(this.socket);

  final RawDatagramSocket socket;
  final Queue<(Uint8List, InternetAddress, int)> _queue = Queue();
  Timer? _retry;

  void send(Uint8List data, InternetAddress address, int port) {
    _queue.add((data, address, port));
    if (_queue.length == 1) flush();
  }

  void flush() {
    while (_queue.isNotEmpty) {
      final (data, address, port) = _queue.first;
      final int n;
      try {
        n = socket.send(data, address, port);
      } on SocketException {
        _queue.removeFirst();
        continue;
      }
      if (n == 0) {
        socket.writeEventsEnabled = true;
        _retry ??= Timer(const Duration(milliseconds: 2), () {
          _retry = null;
          flush();
        });
        return;
      }
      _queue.removeFirst();
    }
  }

  void dispose() {
    _retry?.cancel();
    _queue.clear();
  }
}
