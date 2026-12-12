import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' as q;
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
/// * **Keep-alive.** The side that opened a connection sends a QUIC PING
///   every [keepAliveInterval], which keeps the QUIC idle timer and NAT
///   bindings alive.
/// * **Connection migration** (RFC 9000 §9). Packets are matched to
///   connections by connection ID, not address, so a client whose
///   address changes (NAT rebinding, Wi-Fi to mobile data) keeps its
///   connection: when an authenticated packet newer than any before comes
///   from a new address, the connection moves there and validates it
///   with a PATH_CHALLENGE, sending at most three times what it received
///   from it until it answers; a path that doesn't answer within
///   [pathValidationTimeout] is dropped for the last validated one. The
///   SIP layer may keep sending to the peer's old address: it still
///   leads to the connection. [pathChanges] reports moves. A client
///   rebinds its socket when the network changes ([rebind],
///   [networkCheckInterval]).
///
/// One UDP socket serves both roles: with a [certificate] it accepts
/// connections (it is the TLS server); it dials peers it has no
/// connection with, verifying their certificate as [verifyPeer],
/// [trustStore] and [serverNameFor] say. Endpoints carry
/// [TransportProtocol.quic].
final class QuicSipTransport implements SipTransport {
  QuicSipTransport({
    required this.bindAddress,
    this.port = 443,
    this.certificate,
    this.serverNameFor,
    this.verifyPeer = true,
    this.trustStore,
    this.useSystemTrustStore = true,
    this.idleTimeout = const Duration(minutes: 5),
    this.keepAliveInterval = const Duration(seconds: 25),
    this.handshakeTimeout = const Duration(seconds: 10),
    this.pathValidationTimeout = const Duration(seconds: 3),
    this.networkCheckInterval = const Duration(seconds: 5),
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

  /// Trust anchors for chain validation of dialled peers; `null`: the
  /// operating system's roots when [useSystemTrustStore] (where they can
  /// be read; not on iOS).
  final q.TrustStore? trustStore;

  /// Validate dialled peers' chains against the OS roots when no
  /// [trustStore] is given (and [verifyPeer] is on).
  final bool useSystemTrustStore;

  /// QUIC `max_idle_timeout`: a connection without packets this long is
  /// dropped.
  final Duration idleTimeout;
  final Duration keepAliveInterval;
  final Duration handshakeTimeout;

  /// How long a peer's new address has to answer its PATH_CHALLENGE.
  final Duration pathValidationTimeout;

  /// How often a transport with connections it dialled checks the
  /// host's network interfaces, rebinding its socket when they change
  /// (`null`: never; call [rebind] on a platform's network events).
  final Duration? networkCheckInterval;
  final int maxMessageBytes;

  static const SipParser _parser = SipParser();

  RawDatagramSocket? _socket;
  _SendQueue? _out;
  Endpoint? _local;
  StreamController<InboundSipMessage>? _incoming;
  StreamController<TransportEvent>? _events;
  final StreamController<QuicPathChange> _pathChanges =
      StreamController<QuicPathChange>.broadcast();

  /// Every live connection.
  final Set<_Conn> _all = {};

  /// Our connection IDs (and a client's original destination ID, for
  /// its Initial packets) → their connection.
  final Map<String, _Conn> _byCid = {};

  /// Every address a connection's peer has had → the connection.
  final Map<String, _Conn> _byAddr = {};
  final Random _rng = Random.secure();
  Timer? _netTimer;
  String? _netSnapshot;
  var _checkingNet = false;
  Future<void>? _rebinding;
  var _started = false;
  var _closed = false;

  /// The address the transport started on. It stays the same across
  /// [rebind]: it is what SIP advertises (Via, Contact), and over QUIC
  /// the connection, not that address, carries messages back, so a stable
  /// Contact keeps one registrar binding per phone through network
  /// changes. [boundEndpoint] is the socket's address now.
  @override
  Endpoint get localEndpoint =>
      _local ?? (throw StateError('transport not started'));

  /// The UDP socket's current address (changes with [rebind]).
  Endpoint get boundEndpoint {
    final s = _socket ?? (throw StateError('transport not started'));
    return Endpoint(
      address: s.address,
      port: s.port,
      protocol: TransportProtocol.quic,
    );
  }

  @override
  Stream<InboundSipMessage> get incoming =>
      (_incoming ?? (throw StateError('transport not started'))).stream;

  @override
  Stream<TransportEvent> get events =>
      (_events ?? (throw StateError('transport not started'))).stream;

  /// Moves of peers' addresses (connection migration).
  Stream<QuicPathChange> get pathChanges => _pathChanges.stream;

  /// Live connection count (test / introspection helper).
  int get activeConnections => _all.length;

  /// Streams open on the connection with [peer] (test helper).
  int streamsWith(Endpoint peer) => _byAddr[_key(peer)]?.streams.length ?? 0;

  /// The current address of the peer of the connection [peer] led to
  /// (it moves with migration); `null` without a connection.
  Endpoint? currentAddressOf(Endpoint peer) => _byAddr[_key(peer)]?.remote;

  @override
  Future<void> start() async {
    if (_started) throw StateError('transport already started');
    if (_closed) throw StateError('transport was closed');
    _started = true;
    _incoming = StreamController<InboundSipMessage>.broadcast();
    _events = StreamController<TransportEvent>.broadcast();
    _attach(await RawDatagramSocket.bind(bindAddress, port));
    final every = networkCheckInterval;
    if (every != null) {
      _netTimer = Timer.periodic(every, (_) => _checkNetwork());
    }
  }

  void _attach(RawDatagramSocket socket) {
    _socket = socket;
    _out = _SendQueue(socket);
    _local ??= Endpoint(
      address: socket.address,
      port: socket.port,
      protocol: TransportProtocol.quic,
    );
    void lost([Object? _]) {
      // The socket died under us (the network went away): a new one.
      if (identical(_socket, socket) && !_closed) unawaited(_safeRebind());
    }

    socket.listen(
      (e) {
        if (e == RawSocketEvent.write) return _out?.flush();
        if (e == RawSocketEvent.closed) return lost();
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          _onDatagram(d!);
        }
      },
      onError: lost,
      onDone: lost,
    );
  }

  /// Moves the transport to a new UDP socket, as a client does when its
  /// network changes: its connections carry on from the new socket (the
  /// peer sees a new address and migrates them, RFC 9000 §9), each
  /// announced with a PING. A transport on port 0 gets a new port
  /// ([boundEndpoint]; [localEndpoint] stays); one on a fixed port binds
  /// it again.
  Future<void> rebind() {
    if (!_started || _closed) throw StateError('transport not started');
    return _rebinding ??= _rebind().whenComplete(() => _rebinding = null);
  }

  Future<void> _rebind() async {
    final old = _socket!;
    final oldOut = _out;
    final samePort = port != 0;
    if (samePort) {
      _socket = null;
      oldOut?.dispose();
      old.close();
    }
    final socket = await RawDatagramSocket.bind(bindAddress, port);
    if (_closed) {
      socket.close();
      return;
    }
    _attach(socket);
    if (!samePort) {
      oldOut?.dispose();
      old.close();
    }
    for (final c in _all.toList(growable: false)) {
      if (c.client == null || !c.established) continue;
      // A connection ID the old address never used (RFC 9000 §9.5).
      c.conn.switchPeerConnectionId();
      c.conn.resetCongestionForNewPath();
      c.conn.ping();
      _flush(c);
      _arm(c);
    }
  }

  Future<void> _safeRebind() async {
    try {
      await rebind();
    } on Object catch (e) {
      _event(_local!, e, 0);
    }
  }

  /// Rebinds when the host's addresses change while it has connections
  /// it dialled (only clients migrate).
  Future<void> _checkNetwork() async {
    if (_checkingNet || _closed) return;
    if (!_all.any((c) => c.client != null)) {
      _netSnapshot = null;
      return;
    }
    _checkingNet = true;
    try {
      final interfaces = await NetworkInterface.list();
      final now = [
        for (final i in interfaces)
          for (final a in i.addresses) '${i.name}/${a.address}',
      ]..sort();
      final snapshot = now.join(',');
      final before = _netSnapshot;
      _netSnapshot = snapshot;
      if (before != null && before != snapshot && !_closed) {
        await _safeRebind();
      }
    } on Object {
      // Interfaces unreadable this time.
    } finally {
      _checkingNet = false;
    }
  }

  /// Drops the connection with [dest] (next [send] dials a new one).
  bool dropConnection(Endpoint dest) {
    final c = _byAddr[_key(dest)];
    if (c == null) return false;
    _close(c, reason: 'dropped');
    return true;
  }

  // ---------------------------------------------------------------- in

  void _onDatagram(Datagram d) {
    if (_closed) return;
    final from = _endpoint(d.address, d.port);
    final cid = _dcidOf(d.data);
    var c = cid == null ? null : _byCid[cid];
    if (c == null || c.closed) {
      c = _accept(d, from);
      if (c == null) return;
    }
    final List<q.ConnectionRecvInfo> got;
    try {
      got = c.conn.recvDatagram(d.data);
    } on Object catch (e) {
      _event(from, e, d.data.length);
      return _drive(c);
    }
    _onPath(c, from, got, d.data.length);
    _drive(c);
  }

  /// The destination connection ID of a QUIC packet, as a map key: from
  /// a long header its length byte; in a short header ours are
  /// [_cidLength] bytes.
  static String? _dcidOf(Uint8List b) {
    if (b.isEmpty) return null;
    if ((b[0] & 0x80) != 0) {
      if (b.length < 6) return null;
      final n = b[5];
      if (n > 20 || b.length < 6 + n) return null;
      return _hex(Uint8List.sublistView(b, 6, 6 + n));
    }
    if (b.length < 1 + _cidLength) return null;
    return _hex(Uint8List.sublistView(b, 1, 1 + _cidLength));
  }

  /// Follows a peer whose address changed (RFC 9000 §9.3): only a
  /// client moves, only once the handshake is done, and only on an
  /// authenticated 1-RTT packet newer than every packet before it (an
  /// old packet replayed or delayed from elsewhere moves nothing).
  void _onPath(
    _Conn c,
    Endpoint from,
    List<q.ConnectionRecvInfo> got,
    int bytes,
  ) {
    var newest = -1;
    for (final i in got) {
      if (i.epoch == q.Epoch.application && i.pktNum > newest) {
        newest = i.pktNum;
      }
    }
    final newer = newest > c.largestPn;
    if (newer) c.largestPn = newest;
    if (_same(from, c.remote)) {
      // More from a path being validated: more may be sent to it.
      final check = c.check;
      if (check != null) {
        check.budget += 3 * bytes;
        _release(c);
      }
      return;
    }
    if (!newer || c.server == null || !c.established) return;
    _migrate(c, from, bytes);
  }

  void _migrate(_Conn c, Endpoint to, int bytes) {
    final from = c.remote;
    final pending = c.check;
    pending?.timer.cancel();
    c.check = null;
    c.remote = to;
    _alias(c, to);
    // Toward a new address, a connection ID of the client's not used on
    // the old one (RFC 9000 §9.5).
    c.conn.switchPeerConnectionId();
    // A port-only change is a NAT rebinding on the same path (§9.4).
    if (from.address != to.address) c.conn.resetCongestionForNewPath();
    if (c.validated.contains(_key(to))) {
      _release(c);
      _pathChanges.add(QuicPathChange._(from, to, QuicPathState.validated));
      return;
    }
    final challenge = Uint8List.fromList(
      List.generate(8, (_) => _rng.nextInt(256)),
    );
    c.conn.sendPathChallenge(challenge);
    c.check = _PathCheck(
      challenge: challenge,
      // The last validated path, should this one not answer.
      fallback: pending?.fallback ?? from,
      // RFC 9000 §8.2.1/§9.3: three times what came from it.
      budget: 3 * bytes,
      timer: Timer(pathValidationTimeout, () => _pathFailed(c)),
    );
    _pathChanges.add(QuicPathChange._(from, to, QuicPathState.validating));
  }

  void _pathFailed(_Conn c) {
    final check = c.check;
    if (check == null || c.closed) return;
    c.check = null;
    final failed = c.remote;
    // Its alias stays: SIP may answer a message that came that way, and
    // that should reach the connection, not dial the address.
    c.remote = check.fallback;
    _pathChanges.add(QuicPathChange._(failed, c.remote, QuicPathState.failed));
    _release(c);
    _drive(c);
  }

  /// A new connection from [d]'s source, when it is a QUIC v1 Initial
  /// and the transport has a certificate.
  _Conn? _accept(Datagram d, Endpoint from) {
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
      final hdr = q.Header.fromBytes(q.Octets.withSlice(d.data), _cidLength);
      if (hdr.ty != q.PacketType.initial) return null;
      final odcid = hdr.dcid.bytes;
      final localCid = _cid();
      final conn = q.Connection(
        localCid: localCid,
        isServer: true,
        peerCid: hdr.scid.bytes,
      )..spaces.installInitialKeys(
          cid: odcid,
          version: q.protocolVersionV1,
          isServer: true,
        );
      conn.setLocalMaxIdleTimeout(idleTimeout.inMilliseconds);
      final c = _Conn(
        remote: from,
        conn: conn,
        server: q.TlsServerDriver(
          conn: conn,
          serverCert: cert,
          originalDcid: odcid,
          alpn: sipQuicAlpn,
        ),
        firstStream: 1,
      );
      _register(c, [localCid, odcid]);
      return c;
    } on Object catch (e) {
      _event(from, e, d.data.length);
      return null;
    }
  }

  /// Keeps the peer supplied with spare connection IDs of ours (routed to
  /// [c]), and forgets the ones it retired.
  void _topUpCids(_Conn c) {
    for (final id in c.conn.takeRetiredLocalConnectionIds()) {
      final k = _hex(id);
      c.cids.remove(k);
      if (identical(_byCid[k], c)) _byCid.remove(k);
    }
    for (final id in c.conn.issueSpareConnectionIds(_cid)) {
      final k = _hex(id);
      c.cids.add(k);
      _byCid[k] = c;
    }
  }

  void _register(_Conn c, List<Uint8List> cids) {
    _all.add(c);
    for (final id in cids) {
      final k = _hex(id);
      c.cids.add(k);
      _byCid[k] = c;
    }
    _alias(c, c.remote);
    // The handshake validated the address it ran on.
    c.validated.add(_key(c.remote));
  }

  void _alias(_Conn c, Endpoint e) {
    final k = _key(e);
    final other = _byAddr[k];
    if (other != null && !identical(other, c)) other.aliases.remove(k);
    _byAddr[k] = c;
    c.aliases
      ..remove(k)
      ..add(k);
    if (c.aliases.length > _maxAliases) {
      // The oldest, but never the first: that is where the peer
      // registered from.
      final first = _key(c.origin);
      final oldest = c.aliases.firstWhere((a) => a != first);
      c.aliases.remove(oldest);
      if (identical(_byAddr[oldest], c)) _byAddr.remove(oldest);
    }
  }

  /// Addresses remembered per connection (each move adds one).
  static const _maxAliases = 16;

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
    if (c.established) {
      _read(c);
      _topUpCids(c);
    }
    final check = c.check;
    if (check != null && c.conn.isPathChallengeAnswered(check.challenge)) {
      check.timer.cancel();
      c.check = null;
      c.validated.add(_key(c.remote));
      _pathChanges.add(
        QuicPathChange._(check.fallback, c.remote, QuicPathState.validated),
      );
      _release(c);
    }
    _flush(c);
    if (c.conn.isDraining) return _forget(c);
    _arm(c);
  }

  void _read(_Conn c) {
    if (c.retired.length > 256) {
      // Streams QUIC has freed needn't be remembered as retired.
      c.retired.retainAll(c.conn.streamIds.toSet());
    }
    for (final id in c.conn.readableStreamIds.toList(growable: false)) {
      if (c.retired.contains(id)) {
        // Done with: only the peer's FIN may still come.
        _drain(c, id);
        continue;
      }
      final s = c.streams[id] ??= _Stream(id, maxMessageBytes);
      try {
        while (c.conn.streamReadable(id)) {
          final (n, fin) = c.conn.streamRecv(id, c.scratch);
          if (n > 0) _receive(c, s, Uint8List.sublistView(c.scratch, 0, n));
          if (fin) s.finReceived = true;
          if (n == 0) break;
        }
      } on Object {
        // Reset by the peer: its transaction is abandoned.
        _retire(c, s);
        continue;
      }
      // A peer stream that carried no request (a keep-alive): nothing
      // will be answered on it.
      if (s.finReceived && !s.local && s.method == null) {
        _finish(c, s);
        _retire(c, s);
      }
    }
  }

  void _drain(_Conn c, int id) {
    try {
      while (c.conn.streamReadable(id)) {
        final (n, _) = c.conn.streamRecv(id, c.scratch);
        if (n == 0) break;
      }
    } on Object {
      // Reset: nothing to read.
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
    final existing = _byAddr[_key(dest)];
    if (existing != null && !existing.closed) return existing;
    var trust = trustStore;
    if (trust == null && verifyPeer && useSystemTrustStore) {
      trust = await q.loadSystemTrustStoreAsync();
      final raced = _byAddr[_key(dest)];
      if (raced != null && !raced.closed) return raced;
    }
    if (_out == null || _closed) throw StateError('transport not started');
    final dcid = _cid();
    final localCid = _cid();
    final conn =
        q.Connection(localCid: localCid, isServer: false, peerCid: dcid)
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
      trustStore: trust,
      alpns: const [sipQuicAlpn],
    );
    final c = _Conn(remote: dest, conn: conn, client: client, firstStream: 0);
    _register(c, [localCid]);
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
      c.conn.ping();
      _flush(c);
      _arm(c);
    });
  }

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
      _emit(c, d);
    }
  }

  /// Sends [d] on [c]'s path; to a path not yet validated, only within
  /// its anti-amplification budget (the rest waits for its answer).
  void _emit(_Conn c, Uint8List d) {
    final check = c.check;
    if (check != null) {
      if (c.held.isNotEmpty || d.length > check.budget) {
        c.held.add(d);
        // QUIC retransmits what is lost; don't hoard.
        if (c.held.length > 64) c.held.removeFirst();
        return;
      }
      check.budget -= d.length;
    }
    _out?.send(d, c.remote.address, c.remote.port);
  }

  void _release(_Conn c) {
    if (c.held.isEmpty) return;
    final held = c.held.toList(growable: false);
    c.held.clear();
    for (final d in held) {
      _emit(c, d);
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
    _all.remove(c);
    for (final k in c.aliases) {
      if (identical(_byAddr[k], c)) _byAddr.remove(k);
    }
    for (final k in c.cids) {
      if (identical(_byCid[k], c)) _byCid.remove(k);
    }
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

  /// Length of our connection IDs (short headers carry no length).
  static const _cidLength = 8;

  Uint8List _cid() => Uint8List.fromList(
        List.generate(_cidLength, (_) => _rng.nextInt(256)),
      );

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static Endpoint _endpoint(InternetAddress a, int port) =>
      Endpoint(address: a, port: port, protocol: TransportProtocol.quic);

  static bool _same(Endpoint a, Endpoint b) =>
      a.port == b.port && a.address.address == b.address.address;

  static String _key(Endpoint e) => '${e.address.address}:${e.port}';

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _netTimer?.cancel();
    for (final c in _all.toList(growable: false)) {
      _close(c, reason: 'shutdown');
    }
    _all.clear();
    _byAddr.clear();
    _byCid.clear();
    // Let the CONNECTION_CLOSE packets leave.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _out?.dispose();
    _socket?.close();
    _socket = null;
    await _incoming?.close();
    await _events?.close();
    await _pathChanges.close();
  }
}

/// How a peer's address change went ([QuicSipTransport.pathChanges]).
enum QuicPathState {
  /// The connection moved to [QuicPathChange.to] and is checking it.
  validating,

  /// [QuicPathChange.to] answered (or had before): the connection is
  /// there.
  validated,

  /// [QuicPathChange.from] didn't answer: the connection is back on
  /// [QuicPathChange.to], its last validated path.
  failed,
}

/// A peer's address change on a QUIC connection (RFC 9000 §9).
final class QuicPathChange {
  const QuicPathChange._(this.from, this.to, this.state);

  final Endpoint from;
  final Endpoint to;
  final QuicPathState state;

  @override
  String toString() => 'QuicPathChange($from -> $to, ${state.name})';
}

final class _PathCheck {
  _PathCheck({
    required this.challenge,
    required this.fallback,
    required this.budget,
    required this.timer,
  });

  final Uint8List challenge;
  final Endpoint fallback;
  int budget;
  final Timer timer;
}

final class _Conn {
  _Conn({
    required this.remote,
    required this.conn,
    required int firstStream,
    this.server,
    this.client,
  })  : origin = remote,
        nextStream = firstStream;

  /// The peer's current address.
  Endpoint remote;

  /// Its address when the connection was made.
  final Endpoint origin;
  final q.Connection conn;
  final q.TlsServerDriver? server;
  final q.TlsClientDriver? client;
  final Map<int, _Stream> streams = {};

  /// Keys of every address of the peer, and of our connection IDs.
  final Set<String> aliases = {};
  final Set<String> cids = {};

  /// Addresses of the peer known to be its (validated).
  final Set<String> validated = {};

  /// The newest 1-RTT packet number received.
  int largestPn = -1;

  /// Validation of the peer's new address, while it runs.
  _PathCheck? check;

  /// Datagrams waiting for [check] (over its amplification budget).
  final Queue<Uint8List> held = Queue();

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
    check?.timer.cancel();
    held.clear();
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
