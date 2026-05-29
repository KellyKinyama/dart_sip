import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'wire_builder.dart';

/// Resolves a SIP Request-URI to a concrete next-hop [Endpoint].
/// Returns `null` if no usable address could be found.
typedef NextHopResolver = Future<Endpoint?> Function(SipUri target);

/// Resolves a SIP Request-URI to one OR MORE candidate next-hop
/// [Endpoint]s for parallel forking (RFC 3261 §16.7). Return an empty
/// list when no targets are reachable — the proxy will then reply
/// 502 upstream.
typedef ForkTargetResolver = Future<List<Endpoint>> Function(SipUri target);

/// Forking strategy for INVITEs handled by a [ForkTargetResolver].
///
/// * `parallel` — all resolved targets are tried at once (RFC 3261
///   §16.7 step 4 "parallel").
/// * `serial` — targets are tried one at a time; the next is started
///   only after the current one yields a non-2xx, non-6xx final
///   response. A 2xx or 6xx still commits immediately and any
///   remaining queued targets are discarded.
enum ForkingMode { parallel, serial }

/// RFC 3261 §16 stateful proxy on top of [TransactionManager].
///
/// Owns no transport directly — the caller injects a [TransactionManager]
/// whose `send` callback writes to a [SipTransport]. Use
/// [StatefulProxyRunner] for the standard glue.
///
/// Implemented (Phase 4.5 + 4.6):
///   * INVITE and non-INVITE proxying with a single upstream branch.
///   * Stateless-style next-hop resolution (Request-URI, A/AAAA lookup).
///   * Auto-relay of responses through the server transaction (Via
///     popped on each hop).
///   * Synthetic 408 on upstream timeout, 503 on transport failure,
///     483 on Max-Forwards = 0, 400 on malformed Request-URI.
///   * CANCEL forwarding per §16.10: matched CANCELs answer 200
///     immediately and propagate upstream on the same INVITE branch.
///   * RFC 3261 §16.6.4 Record-Route insertion (configurable).
///   * RFC 3261 §16.4 loose routing: pops our own Route, honours the
///     next remaining Route as next-hop.
///   * Stateless forwarding of 2xx ACKs (§17.1.1.3) via loose routing.
///   * Parallel forking on INVITE when constructed with a
///     `resolveTargets:` callback (RFC 3261 §16.7): N parallel client
///     transactions sharing one server transaction, best-response
///     aggregation, CANCEL fan-out on first 2xx, CANCEL fan-out on
///     upstream CANCEL, per-branch Timer C (§16.6 step 11).
///
/// Out of scope:
///   * Serial forking and 3xx redirect recursion.
///   * Strict routing rewrites (§16.6 step 6).
///   * Dialog state.
final class StatefulProxy {
  StatefulProxy({
    required this.localEndpoint,
    required this.transactionManager,
    int defaultMaxForwards = 70,
    String branchPrefix = 'z9hG4bK-prx-',
    bool recordRoute = false,
    NextHopResolver? resolveRequestUri,
    ForkTargetResolver? resolveTargets,
    ForkingMode forkingMode = ForkingMode.parallel,
    bool followRedirects = false,
    int maxRedirects = 5,
    Duration timerC = const Duration(minutes: 3),
    bool stampNat = false,
    void Function(String reason, InboundSipMessage message)? onDrop,
  }) : _defaultMaxForwards = defaultMaxForwards,
       _branchPrefix = branchPrefix,
       _recordRoute = recordRoute,
       _resolveRequestUri = resolveRequestUri ?? _defaultResolver,
       _resolveTargets = resolveTargets,
       _forkingMode = forkingMode,
       _followRedirects = followRedirects,
       _maxRedirects = maxRedirects,
       _timerC = timerC,
       _stampNat = stampNat,
       _onDrop = onDrop;

  /// The Via host/port the proxy advertises for outbound forwarded
  /// requests. Separately injectable so a proxy binding to 0.0.0.0 can
  /// advertise a public address.
  final Endpoint localEndpoint;
  final TransactionManager transactionManager;
  final int _defaultMaxForwards;
  final String _branchPrefix;
  final bool _recordRoute;
  final NextHopResolver _resolveRequestUri;
  final ForkTargetResolver? _resolveTargets;
  final ForkingMode _forkingMode;
  final bool _followRedirects;
  final int _maxRedirects;
  final Duration _timerC;
  final bool _stampNat;
  final void Function(String, InboundSipMessage)? _onDrop;

  final SipParser _parser = const SipParser();

  // ServerTx <- ClientTx context, keyed by client tx so the
  // FinalResponseEvent handler can find its target.
  final Map<ClientTransaction, ServerTransaction> _serverByClient =
      <ClientTransaction, ServerTransaction>{};

  // INVITE context lookup for CANCEL routing. Two indexes so we can
  // find by INVITE server-tx key (for incoming CANCEL match) and by
  // client tx (to clean up on termination).
  final Map<TransactionKey, _InviteContext> _inviteCtxByServerKey =
      <TransactionKey, _InviteContext>{};
  final Map<ClientTransaction, _InviteContext> _inviteCtxByClient =
      <ClientTransaction, _InviteContext>{};

  // Forking context lookup: parallel client transactions sharing one
  // server tx (the upstream INVITE we accepted).
  final Map<TransactionKey, _ForkContext> _forkCtxByServerKey =
      <TransactionKey, _ForkContext>{};
  final Map<ClientTransaction, _ForkContext> _forkCtxByClient =
      <ClientTransaction, _ForkContext>{};

  /// Inbound handler called by [StatefulProxyRunner] for every parsed
  /// message arriving on the transport.
  Future<void> handleInbound(InboundSipMessage inbound) async {
    final msg = inbound.message;
    if (msg is SipResponse) {
      // Client transactions own all matching. Unmatched responses are
      // dropped silently (could be a late retransmission).
      transactionManager.handle(inbound);
      return;
    }
    final req = msg as SipRequest;
    // Existing server tx: retransmissions of the original request and
    // ACKs for INVITE non-2xx finals are absorbed in-FSM.
    if (transactionManager.handle(inbound)) return;
    await _onNewRequest(req, inbound);
  }

  // ---------------- new request ----------------

  Future<void> _onNewRequest(SipRequest req, InboundSipMessage inbound) async {
    if (req.parseVias().isEmpty) {
      _onDrop?.call('request without Via', inbound);
      return;
    }

    // 2xx ACK (non-2xx ACK is absorbed by an INVITE server tx earlier)
    // is end-to-end and never gets a server tx of its own. Forward it
    // statelessly per §17.1.1.3, honouring any loose-routed Route set
    // we put there via Record-Route.
    if (req.method == 'ACK') {
      await _forwardStateless(req, inbound);
      return;
    }

    // CANCEL: try to match an in-flight INVITE first (§16.10). Matched
    // CANCELs do not flow through the normal forwarding path.
    if (req.method == 'CANCEL') {
      final handled = await _handleCancel(req, inbound);
      if (handled) return;
      // No matching INVITE — fall through and forward as an ordinary
      // non-INVITE request.
    }

    // Loose routing (§16.4): if we Record-Routed earlier, the in-dialog
    // request comes back with our Route on top — pop it and possibly
    // use the next Route as the destination override.
    final lr = await _applyLooseRouting(req);
    final effective = lr.req;
    final vias = effective.parseVias();

    // Max-Forwards (§16.6.3).
    final mfHeader = effective.firstHeader('max-forwards');
    int mf;
    if (mfHeader == null) {
      mf = _defaultMaxForwards;
    } else {
      final parsed = int.tryParse(mfHeader.value().trim());
      if (parsed == null || parsed < 0) {
        _replyDirect(inbound, effective, 400, 'Bad Max-Forwards');
        return;
      }
      mf = parsed;
    }
    if (mf == 0) {
      _serverReply(effective, inbound, 483, 'Too Many Hops');
      return;
    }

    // INVITE forking (§16.7) when a ForkTargetResolver was provided.
    // Loose-routed in-dialog INVITEs (`routeOverride != null`) skip
    // forking — they're already committed to a dialog peer.
    if (effective.method == 'INVITE' &&
        _resolveTargets != null &&
        lr.routeOverride == null) {
      await _startInviteFork(effective, inbound, mf);
      return;
    }

    // Next hop: Route override (loose routing) or resolve Request-URI.
    Endpoint? destination = lr.routeOverride;
    if (destination == null) {
      final SipUri target;
      try {
        target = SipUri.parse(effective.requestUri);
      } on SipParseError catch (e) {
        _serverReply(effective, inbound, 400, 'Bad Request-URI: ${e.message}');
        return;
      }
      try {
        destination = await _resolveRequestUri(target);
      } on Exception catch (e) {
        _serverReply(effective, inbound, 502, 'DNS failure: $e');
        return;
      }
    }
    if (destination == null) {
      _serverReply(effective, inbound, 502, 'Unresolvable next hop');
      return;
    }

    // Server tx absorbs retransmissions of this request from here on.
    final serverTx = transactionManager.createServerTransaction(
      effective,
      inbound.source,
    );

    // Build the forwarded request: prepend our Via, decrement MF,
    // optionally insert Record-Route.
    final branch = _computeBranch(effective, vias.first);
    final builder = SipWireBuilder.from(effective)
      ..prependHeader('via', _viaLine(branch))
      ..replaceFirstHeader('max-forwards', (mf - 1).toString());
    _maybeStampNat(builder, effective, inbound.source);
    if (_recordRoute && _shouldRecordRoute(effective.method)) {
      // Record-Route stacks just like Via — top entry is the most
      // recently added proxy.
      builder.prependHeader('record-route', _recordRouteValue());
    }
    final outBytes = builder.build();
    final SipRequest outReq;
    try {
      outReq = _parser.parse(outBytes) as SipRequest;
    } on SipParseError catch (e) {
      _replyOnTx(serverTx, effective, 500, 'Internal: ${e.message}');
      return;
    }

    // Create client tx, subscribe BEFORE start so we observe any
    // synchronous TransportFailureEvent from the first send.
    final ClientTransaction clientTx = effective.method == 'INVITE'
        ? transactionManager.createInviteClient(
            request: outReq,
            requestBytes: outBytes,
            destination: destination,
          )
        : transactionManager.createNonInviteClient(
            request: outReq,
            requestBytes: outBytes,
            destination: destination,
          );
    _serverByClient[clientTx] = serverTx;
    if (effective.method == 'INVITE') {
      final ctx = _InviteContext(
        serverTx: serverTx,
        clientTx: clientTx,
        outboundInvite: outReq,
        upstreamDest: destination,
      );
      _inviteCtxByServerKey[serverTx.key] = ctx;
      _inviteCtxByClient[clientTx] = ctx;
    }

    _subscribeClient(clientTx, serverTx, effective);
    if (clientTx is InviteClientTransaction) {
      clientTx.start();
    } else if (clientTx is NonInviteClientTransaction) {
      clientTx.start();
    }
  }

  // ---------------- CANCEL (§16.10) ----------------

  Future<bool> _handleCancel(
    SipRequest cancel,
    InboundSipMessage inbound,
  ) async {
    final vias = cancel.parseVias();
    if (vias.isEmpty) return false;
    final top = vias.first;
    final branch = top.branch;
    if (branch == null) return false;

    final inviteKey = TransactionKey(
      branch: branch,
      sentByHost: top.host,
      sentByPort: top.port ?? inbound.source.port,
      method: 'INVITE',
    );
    final inviteServerTx = transactionManager[inviteKey];
    if (inviteServerTx == null) return false;

    // Reply 200 OK to the CANCEL on its own server tx so retransmits
    // are absorbed via Timer J.
    final cancelServer = transactionManager.createServerTransaction(
      cancel,
      inbound.source,
    );
    _replyOnTx(cancelServer, cancel, 200, 'OK');

    // Fork context (parallel branches): fan CANCEL out to every
    // pending branch.
    final fork = _forkCtxByServerKey[inviteKey];
    if (fork != null) {
      if (!fork.cancelledFromUpstream) {
        fork.cancelledFromUpstream = true;
        _fanoutCancel(fork);
      }
      return true;
    }

    // Single-branch context: propagate upstream once.
    final ctx = _inviteCtxByServerKey[inviteKey];
    if (ctx == null || ctx.cancelSent) return true;
    ctx.cancelSent = true;

    final upstreamBytes = _buildUpstreamCancel(ctx.outboundInvite);
    final SipRequest upstreamCancel;
    try {
      upstreamCancel = _parser.parse(upstreamBytes) as SipRequest;
    } on SipParseError {
      return true;
    }
    // Fire-and-forget non-INVITE client tx: any 200 OK upstream is
    // consumed silently (we already answered the downstream CANCEL),
    // and the eventual 487 to the original INVITE flows through the
    // existing INVITE client tx.
    transactionManager.startNonInviteClient(
      request: upstreamCancel,
      requestBytes: upstreamBytes,
      destination: ctx.upstreamDest,
    );
    return true;
  }

  Uint8List _buildUpstreamCancel(SipRequest outboundInvite) {
    final via = outboundInvite.firstHeader('via')!.value();
    final from = outboundInvite.firstHeader('from')!.value();
    final to = outboundInvite.firstHeader('to')!.value();
    final callId = outboundInvite.callId ?? '';
    final cseqValue = outboundInvite.firstHeader('cseq')!.value();
    // CSeq number is the first whitespace-separated token.
    final cseqNum = cseqValue.trimLeft().split(RegExp(r'\s+')).first;
    final routes = <String>[
      for (final h in outboundInvite.headersOf('route')) h.value(),
    ];
    final buf = StringBuffer()
      ..write('CANCEL ${outboundInvite.requestUri} SIP/2.0\r\n')
      ..write('Via: $via\r\n')
      ..write('Max-Forwards: 70\r\n');
    for (final r in routes) {
      buf.write('Route: $r\r\n');
    }
    buf
      ..write('From: $from\r\n')
      ..write('To: $to\r\n')
      ..write('Call-ID: $callId\r\n')
      ..write('CSeq: $cseqNum CANCEL\r\n')
      ..write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(buf.toString()));
  }

  // ---------------- stateless forward (2xx ACK) ----------------

  Future<void> _forwardStateless(
    SipRequest req,
    InboundSipMessage inbound,
  ) async {
    final lr = await _applyLooseRouting(req);
    final effective = lr.req;
    final vias = effective.parseVias();
    if (vias.isEmpty) {
      _onDrop?.call('stateless forward: no Via', inbound);
      return;
    }
    final mfHeader = effective.firstHeader('max-forwards');
    final mf = mfHeader == null
        ? _defaultMaxForwards
        : int.tryParse(mfHeader.value().trim()) ?? _defaultMaxForwards;
    if (mf <= 0) {
      _onDrop?.call('stateless forward: Max-Forwards 0', inbound);
      return;
    }
    Endpoint? destination = lr.routeOverride;
    if (destination == null) {
      try {
        destination = await _resolveRequestUri(
          SipUri.parse(effective.requestUri),
        );
      } on Exception {
        _onDrop?.call('stateless forward: unresolvable Request-URI', inbound);
        return;
      }
    }
    if (destination == null) {
      _onDrop?.call('stateless forward: no next hop', inbound);
      return;
    }
    final branch = _computeBranch(effective, vias.first);
    final statelessBuilder = SipWireBuilder.from(effective)
      ..prependHeader('via', _viaLine(branch))
      ..replaceFirstHeader('max-forwards', (mf - 1).toString());
    _maybeStampNat(statelessBuilder, effective, inbound.source);
    final outBytes = statelessBuilder.build();
    transactionManager.send(outBytes, destination);
  }

  // ---------------- loose routing (§16.4) ----------------

  Future<_LooseRoutingResult> _applyLooseRouting(SipRequest req) async {
    final routes = req.headersOf('route').toList();
    if (routes.isEmpty) return _LooseRoutingResult(req, null);
    final List<NameAddr> topValues;
    try {
      topValues = NameAddr.parseAll(routes.first.value());
    } on SipParseError {
      return _LooseRoutingResult(req, null);
    }
    if (topValues.isEmpty) return _LooseRoutingResult(req, null);
    final topUri = topValues.first.uri;
    if (!_isOurUri(topUri) || !topUri.isLooseRoute) {
      return _LooseRoutingResult(req, null);
    }

    final builder = SipWireBuilder.from(req);
    if (topValues.length == 1) {
      builder.removeFirstHeader('route');
    } else {
      final remaining = topValues.skip(1).map((n) => n.toString()).join(', ');
      builder.replaceFirstHeader('route', remaining);
    }
    final newBytes = builder.build();
    final SipRequest newReq;
    try {
      newReq = _parser.parse(newBytes) as SipRequest;
    } on SipParseError {
      return _LooseRoutingResult(req, null);
    }

    Endpoint? override;
    final remainingRoutes = newReq.headersOf('route').toList();
    if (remainingRoutes.isNotEmpty) {
      final next = NameAddr.parseAll(remainingRoutes.first.value());
      if (next.isNotEmpty) {
        try {
          override = await _resolveRequestUri(next.first.uri);
        } on Exception {
          override = null;
        }
      }
    }
    return _LooseRoutingResult(newReq, override);
  }

  bool _isOurUri(SipUri uri) {
    final myHost = localEndpoint.address.address.toLowerCase();
    if (uri.host.toLowerCase() != myHost) return false;
    final theirPort = uri.port ?? TransportProtocol.udp.defaultPort;
    return theirPort == localEndpoint.port;
  }

  // ---------------- Record-Route ----------------

  /// Per RFC 3261 §16.6.4 a proxy SHOULD insert Record-Route only on
  /// dialog-creating requests. We approximate that with the methods
  /// that establish (or refresh) a dialog in standard usage.
  bool _shouldRecordRoute(String method) =>
      method == 'INVITE' || method == 'SUBSCRIBE' || method == 'REFER';

  String _recordRouteValue() {
    final hostPart = localEndpoint.isIPv6
        ? '[${localEndpoint.address.address}]'
        : localEndpoint.address.address;
    return '<sip:$hostPart:${localEndpoint.port};lr>';
  }

  void _subscribeClient(
    ClientTransaction clientTx,
    ServerTransaction serverTx,
    SipRequest originalReq,
  ) {
    clientTx.events.listen((event) {
      switch (event) {
        case ProvisionalResponseEvent(:final response):
          _relayResponse(serverTx, response);
        case FinalResponseEvent(:final response):
          _relayResponse(serverTx, response);
        case TransactionTimeoutEvent():
          _replyOnTx(serverTx, originalReq, 408, 'Request Timeout');
        case TransportFailureEvent():
          _replyOnTx(serverTx, originalReq, 503, 'Service Unavailable');
        case TransactionTerminatedEvent():
          _serverByClient.remove(clientTx);
          final ctx = _inviteCtxByClient.remove(clientTx);
          if (ctx != null) _inviteCtxByServerKey.remove(ctx.serverTx.key);
        case AckReceivedEvent():
        case RequestRetransmissionEvent():
          break;
      }
    });
  }

  // ---------------- response relay ----------------

  void _relayResponse(ServerTransaction serverTx, SipResponse response) {
    if (serverTx.isTerminated) return;
    final bytes = (SipWireBuilder.from(
      response,
    )..removeFirstHeader('via')).build();
    final SipResponse relayed;
    try {
      relayed = _parser.parse(bytes) as SipResponse;
    } on SipParseError {
      // Pathological — give up on this response.
      return;
    }
    serverTx.sendResponse(relayed, bytes);
  }

  /// RFC 3261 §16.7 step 7: when the forwarded response is a 401 or
  /// 407, merge every WWW-Authenticate and Proxy-Authenticate header
  /// from all 401/407 responses received in this context.
  void _relayAggregatedAuth(
    ServerTransaction serverTx,
    SipResponse best,
    Iterable<SipResponse> allResponses,
  ) {
    if (serverTx.isTerminated) return;
    final wwwAuths = <String>[];
    final proxyAuths = <String>[];
    for (final r in allResponses) {
      if (r.statusCode != 401 && r.statusCode != 407) continue;
      for (final h in r.headersOf('www-authenticate')) {
        wwwAuths.add(h.value());
      }
      for (final h in r.headersOf('proxy-authenticate')) {
        proxyAuths.add(h.value());
      }
    }
    final builder = SipWireBuilder.from(best)..removeFirstHeader('via');
    while (builder.removeFirstHeader('www-authenticate')) {}
    while (builder.removeFirstHeader('proxy-authenticate')) {}
    for (final v in wwwAuths) {
      builder.appendHeader('www-authenticate', v);
    }
    for (final v in proxyAuths) {
      builder.appendHeader('proxy-authenticate', v);
    }
    final bytes = builder.build();
    final SipResponse relayed;
    try {
      relayed = _parser.parse(bytes) as SipResponse;
    } on SipParseError {
      return;
    }
    serverTx.sendResponse(relayed, bytes);
  }

  // ---------------- locally-generated responses ----------------

  /// Generate a response on the server tx (so retransmissions are
  /// handled and Timer J/H absorb downstream ACK noise).
  void _serverReply(
    SipRequest req,
    InboundSipMessage inbound,
    int code,
    String reason,
  ) {
    final serverTx = transactionManager.createServerTransaction(
      req,
      inbound.source,
    );
    _replyOnTx(serverTx, req, code, reason);
  }

  void _replyOnTx(
    ServerTransaction serverTx,
    SipRequest req,
    int code,
    String reason,
  ) {
    if (serverTx.isTerminated) return;
    final bytes = _buildLocalResponse(req, code, reason);
    final SipResponse resp;
    try {
      resp = _parser.parse(bytes) as SipResponse;
    } on SipParseError {
      return;
    }
    serverTx.sendResponse(resp, bytes);
  }

  /// Used only when we can't make a server tx (malformed request with
  /// no usable key). Sends directly via the manager's send hook.
  void _replyDirect(
    InboundSipMessage inbound,
    SipRequest req,
    int code,
    String reason,
  ) {
    final bytes = _buildLocalResponse(req, code, reason);
    transactionManager.send(bytes, inbound.source);
  }

  // ---------------- byte helpers ----------------

  String _viaLine(String branch) {
    final hostPart = localEndpoint.isIPv6
        ? '[${localEndpoint.address.address}]'
        : localEndpoint.address.address;
    return 'SIP/2.0/${localEndpoint.protocol.token} '
        '$hostPart:${localEndpoint.port};branch=$branch;rport';
  }

  /// RFC 3581 stamping. When [_stampNat] is on, mutate the request's
  /// top Via in place to carry `received=<src>` and (where applicable)
  /// `rport=<srcPort>` before we prepend our own Via. Quietly no-op
  /// when the first Via header line cannot be parsed, when the top
  /// Via already matches the source verbatim, or when the first Via
  /// header line contains multiple comma-separated values (we leave
  /// the rare multi-value-first-line case to the upstream proxy that
  /// actually needs it).
  void _maybeStampNat(SipWireBuilder builder, SipRequest req, Endpoint source) {
    if (!_stampNat) return;
    final firstHeader = req.firstHeader('via');
    if (firstHeader == null) return;
    final List<ViaHeader> vias;
    try {
      vias = ViaHeader.parseAll(firstHeader.value());
    } on SipParseError {
      return;
    }
    if (vias.length != 1) return;
    final stamped = NatRewriter.applyRportReceived(
      vias.single,
      sourceHost: source.address.address,
      sourcePort: source.port,
    );
    if (identical(stamped, vias.single)) return;
    builder.replaceFirstHeader('via', stamped.toString());
  }

  /// RFC 3261 §16.11 deterministic branch: if the top incoming Via is
  /// already RFC-compliant we reuse its unique tail so retransmissions
  /// hash to the same outgoing branch.
  String _computeBranch(SipRequest req, ViaHeader topVia) {
    final topBranch = topVia.branch;
    if (topBranch != null && topBranch.startsWith('z9hG4bK')) {
      return '$_branchPrefix${topBranch.substring(7)}';
    }
    final key = [
      req.requestUri,
      topVia.host,
      topVia.port?.toString() ?? '',
      topBranch ?? '',
      req.callId ?? '',
      req.firstHeader('cseq')?.value() ?? '',
      req.firstHeader('from')?.value() ?? '',
      req.firstHeader('to')?.value() ?? '',
    ];
    final hash = Object.hashAll(
      key,
    ).toUnsigned(32).toRadixString(16).padLeft(8, '0');
    return '$_branchPrefix$hash';
  }

  Uint8List _buildLocalResponse(SipRequest req, int code, String reason) {
    final buf = StringBuffer()
      ..write('SIP/2.0 ')
      ..write(code)
      ..write(' ')
      ..write(reason)
      ..write('\r\n');
    for (final h in req.headersOf('via')) {
      buf
        ..write('Via: ')
        ..write(h.value())
        ..write('\r\n');
    }
    buf
      ..write('From: ')
      ..write(req.firstHeader('from')?.value() ?? '')
      ..write('\r\n')
      ..write('To: ')
      ..write(req.firstHeader('to')?.value() ?? '')
      ..write('\r\n')
      ..write('Call-ID: ')
      ..write(req.callId ?? '')
      ..write('\r\n')
      ..write('CSeq: ')
      ..write(req.firstHeader('cseq')?.value() ?? '')
      ..write('\r\n')
      ..write('Content-Length: 0\r\n')
      ..write('\r\n');
    return Uint8List.fromList(utf8.encode(buf.toString()));
  }

  // ---------------- default resolver ----------------

  static Future<Endpoint?> _defaultResolver(SipUri uri) async {
    final port = uri.port ?? TransportProtocol.udp.defaultPort;
    final host = uri.host;
    final literal = _tryParseLiteral(host);
    if (literal != null) {
      return Endpoint(
        address: literal,
        port: port,
        protocol: TransportProtocol.udp,
      );
    }
    final lookup = await InternetAddress.lookup(host);
    if (lookup.isEmpty) return null;
    return Endpoint(
      address: lookup.first,
      port: port,
      protocol: TransportProtocol.udp,
    );
  }

  static InternetAddress? _tryParseLiteral(String host) {
    if (host.isEmpty) return null;
    try {
      return InternetAddress(host);
    } on ArgumentError {
      return null;
    }
  }

  // ---------------- forking (§16.7) ----------------

  Future<void> _startInviteFork(
    SipRequest effective,
    InboundSipMessage inbound,
    int mf,
  ) async {
    final SipUri target;
    try {
      target = SipUri.parse(effective.requestUri);
    } on SipParseError catch (e) {
      _serverReply(effective, inbound, 400, 'Bad Request-URI: ${e.message}');
      return;
    }
    final List<Endpoint> destinations;
    try {
      destinations = await _resolveTargets!(target);
    } on Exception catch (e) {
      _serverReply(effective, inbound, 502, 'DNS failure: $e');
      return;
    }
    if (destinations.isEmpty) {
      _serverReply(effective, inbound, 502, 'Unresolvable next hop');
      return;
    }

    final serverTx = transactionManager.createServerTransaction(
      effective,
      inbound.source,
    );
    final topVia = effective.parseVias().first;
    final baseBranch = _computeBranch(effective, topVia);
    final branchMf = mf - 1;
    final ctx = _ForkContext(
      serverTx: serverTx,
      upstreamRequest: effective,
      mode: _forkingMode,
      baseBranch: baseBranch,
      baseMaxForwards: branchMf,
      followRedirects: _followRedirects,
      maxRedirects: _maxRedirects,
    );
    _forkCtxByServerKey[serverTx.key] = ctx;

    // Build wire form for every destination up-front so per-branch
    // parse failures are surfaced before we start any client tx.
    final prepared = <_PendingBranch>[];
    for (var i = 0; i < destinations.length; i++) {
      final dest = destinations[i];
      final perBranch = destinations.length == 1
          ? baseBranch
          : '$baseBranch.f$i';
      final p = _buildBranch(
        sourceReq: effective,
        destination: dest,
        branchTag: perBranch,
        maxForwards: branchMf,
        sourceForNat: inbound.source,
      );
      if (p != null) prepared.add(p);
    }

    if (prepared.isEmpty) {
      _forkCtxByServerKey.remove(serverTx.key);
      _replyOnTx(serverTx, effective, 500, 'Internal: no usable branch');
      return;
    }

    if (ctx.mode == ForkingMode.serial) {
      // Launch only the first; queue the rest.
      _launchBranch(ctx, prepared.removeAt(0));
      ctx.pending.addAll(prepared);
    } else {
      for (final p in prepared) {
        _launchBranch(ctx, p);
      }
    }
  }

  ClientTransaction _launchBranch(_ForkContext ctx, _PendingBranch p) {
    final clientTx = transactionManager.createInviteClient(
      request: p.outboundInvite,
      requestBytes: p.outBytes,
      destination: p.destination,
    );
    final bs = _BranchState(
      destination: p.destination,
      outboundInvite: p.outboundInvite,
    );
    ctx.branches[clientTx] = bs;
    _forkCtxByClient[clientTx] = ctx;
    _subscribeBranch(clientTx, ctx, bs);
    // Timer C — RFC 3261 §16.6 step 11. Started when we send the
    // INVITE; reset on receipt of any 1xx > 100.
    bs.timerC = transactionManager.scheduler.schedule(
      _timerC,
      () => _onTimerC(ctx, clientTx, bs),
    );
    clientTx.start();
    return clientTx;
  }

  /// Construct an outbound INVITE branch (Via prepended, Max-Forwards
  /// rewritten, optional Record-Route, optional Request-URI override
  /// for 3xx redirect recursion). Returns `null` if the resulting
  /// bytes don't reparse.
  _PendingBranch? _buildBranch({
    required SipRequest sourceReq,
    required Endpoint destination,
    required String branchTag,
    required int maxForwards,
    String? requestUriOverride,
    Endpoint? sourceForNat,
  }) {
    final builder = SipWireBuilder.from(sourceReq);
    if (requestUriOverride != null) {
      builder.setStartLine('${sourceReq.method} $requestUriOverride SIP/2.0');
    }
    builder
      ..prependHeader('via', _viaLine(branchTag))
      ..replaceFirstHeader('max-forwards', maxForwards.toString());
    if (sourceForNat != null) {
      _maybeStampNat(builder, sourceReq, sourceForNat);
    }
    if (_recordRoute && _shouldRecordRoute(sourceReq.method)) {
      builder.prependHeader('record-route', _recordRouteValue());
    }
    final outBytes = builder.build();
    final SipRequest outReq;
    try {
      outReq = _parser.parse(outBytes) as SipRequest;
    } on SipParseError {
      return null;
    }
    return _PendingBranch(
      destination: destination,
      outboundInvite: outReq,
      outBytes: outBytes,
    );
  }

  void _subscribeBranch(
    ClientTransaction clientTx,
    _ForkContext ctx,
    _BranchState bs,
  ) {
    clientTx.events.listen((event) {
      switch (event) {
        case ProvisionalResponseEvent(:final response):
          if (response.statusCode > 100 && response.statusCode < 200) {
            bs.timerC?.cancel();
            bs.timerC = transactionManager.scheduler.schedule(
              _timerC,
              () => _onTimerC(ctx, clientTx, bs),
            );
          }
          if (!ctx.committed) {
            _relayResponse(ctx.serverTx, response);
          }
        case FinalResponseEvent(:final response):
          bs.timerC?.cancel();
          bs.finalized = true;
          _onBranchFinal(ctx, clientTx, bs, _ResponseVerdict(response));
        case TransactionTimeoutEvent():
          bs.timerC?.cancel();
          bs.finalized = true;
          _onBranchFinal(
            ctx,
            clientTx,
            bs,
            const _LocalVerdict(408, 'Request Timeout'),
          );
        case TransportFailureEvent():
          bs.timerC?.cancel();
          bs.finalized = true;
          _onBranchFinal(
            ctx,
            clientTx,
            bs,
            const _LocalVerdict(503, 'Service Unavailable'),
          );
        case TransactionTerminatedEvent():
          bs.timerC?.cancel();
          _forkCtxByClient.remove(clientTx);
          ctx.branches.remove(clientTx);
          if (ctx.branches.isEmpty) {
            _forkCtxByServerKey.remove(ctx.serverTx.key);
          }
        case AckReceivedEvent():
        case RequestRetransmissionEvent():
          break;
      }
    });
  }

  void _onBranchFinal(
    _ForkContext ctx,
    ClientTransaction clientTx,
    _BranchState bs,
    _Verdict verdict,
  ) {
    if (verdict is _ResponseVerdict) {
      final r = verdict.response;
      if (r.statusCode >= 200 && r.statusCode < 300) {
        if (!ctx.committed) {
          ctx.committed = true;
          _relayResponse(ctx.serverTx, r);
          _fanoutCancel(ctx, exceptTx: clientTx);
        } else {
          // Multiple 2xx from forking (§16.7 #5) — also forward.
          _relayResponse(ctx.serverTx, r);
        }
        return;
      }
      if (r.statusCode >= 600) {
        if (!ctx.committed) {
          ctx.committed = true;
          _relayResponse(ctx.serverTx, r);
          _fanoutCancel(ctx, exceptTx: clientTx);
        }
        return;
      }
      // 3xx redirect — try to recurse against Contact targets.
      if (r.statusCode >= 300 &&
          r.statusCode < 400 &&
          ctx.followRedirects &&
          !ctx.committed &&
          !ctx.cancelledFromUpstream) {
        unawaited(_handleRedirectOrFallback(ctx, verdict));
        return;
      }
    }
    _accumulateAndMaybeAdvance(ctx, verdict);
  }

  void _accumulateAndMaybeAdvance(_ForkContext ctx, _Verdict verdict) {
    // 3xx-5xx (real) or 408/503 (synthetic) — accumulate for best-of.
    ctx.verdicts.add(verdict);
    // Serial forking: advance to the next queued target rather than
    // committing on this branch's failure.
    if (ctx.mode == ForkingMode.serial &&
        !ctx.cancelledFromUpstream &&
        !ctx.committed &&
        ctx.pending.isNotEmpty &&
        _allBranchesFinalized(ctx)) {
      _launchBranch(ctx, ctx.pending.removeAt(0));
      return;
    }
    if (!ctx.committed && _allBranchesFinalized(ctx)) {
      _commitBest(ctx);
    }
  }

  Future<void> _handleRedirectOrFallback(
    _ForkContext ctx,
    _ResponseVerdict verdict,
  ) async {
    final added = await _expandRedirect(ctx, verdict.response);
    if (added) return;
    _accumulateAndMaybeAdvance(ctx, verdict);
  }

  Future<bool> _expandRedirect(_ForkContext ctx, SipResponse r) async {
    if (ctx.redirectHops >= ctx.maxRedirects) return false;
    final nextMf = ctx.baseMaxForwards - ctx.redirectHops - 1;
    if (nextMf <= 0) return false;

    final contacts = <_ContactCandidate>[];
    for (final h in r.headersOf('contact')) {
      contacts.addAll(_parseContactHeader(h.value()));
    }
    if (contacts.isEmpty) return false;
    contacts.sort((a, b) => b.q.compareTo(a.q));

    ctx.redirectHops += 1;
    final hop = ctx.redirectHops;

    final newBranches = <_PendingBranch>[];
    for (var i = 0; i < contacts.length; i++) {
      final c = contacts[i];
      final List<Endpoint> dests;
      try {
        dests = await _resolveTargets!(c.uri);
      } on Exception {
        continue;
      }
      if (dests.isEmpty) continue;
      for (var j = 0; j < dests.length; j++) {
        final tag = '${ctx.baseBranch}.r$hop.c$i.d$j';
        final pending = _buildBranch(
          sourceReq: ctx.upstreamRequest,
          destination: dests[j],
          branchTag: tag,
          maxForwards: nextMf,
          requestUriOverride: c.rawUri,
        );
        if (pending != null) newBranches.add(pending);
      }
    }
    if (newBranches.isEmpty) return false;
    if (ctx.committed || ctx.cancelledFromUpstream) return false;

    if (ctx.mode == ForkingMode.parallel) {
      for (final p in newBranches) {
        _launchBranch(ctx, p);
      }
    } else {
      // Serial: redirect targets jump to the head of the queue.
      ctx.pending.insertAll(0, newBranches);
      // The branch we recursed on already finalised; if nothing else
      // is in flight, start the next one immediately.
      if (_allBranchesFinalized(ctx) && ctx.pending.isNotEmpty) {
        _launchBranch(ctx, ctx.pending.removeAt(0));
      }
    }
    return true;
  }

  // ---------------- Contact parsing (§20.10) ----------------

  List<_ContactCandidate> _parseContactHeader(String raw) {
    final out = <_ContactCandidate>[];
    for (final segment in _splitTopLevelCommas(raw)) {
      final c = _parseSingleContact(segment.trim());
      if (c != null) out.add(c);
    }
    return out;
  }

  _ContactCandidate? _parseSingleContact(String s) {
    if (s.isEmpty) return null;
    String uri;
    String rest;
    final lt = s.indexOf('<');
    if (lt >= 0) {
      final gt = s.indexOf('>', lt + 1);
      if (gt < 0) return null;
      uri = s.substring(lt + 1, gt);
      rest = s.substring(gt + 1);
    } else {
      final semi = s.indexOf(';');
      uri = (semi >= 0 ? s.substring(0, semi) : s).trim();
      rest = semi >= 0 ? s.substring(semi) : '';
    }
    if (!(uri.startsWith('sip:') || uri.startsWith('sips:'))) return null;
    final SipUri parsed;
    try {
      parsed = SipUri.parse(uri);
    } on SipParseError {
      return null;
    }
    var q = 1.0;
    for (final p in rest.split(';')) {
      final eq = p.indexOf('=');
      if (eq < 0) continue;
      final name = p.substring(0, eq).trim().toLowerCase();
      final value = p.substring(eq + 1).trim();
      if (name == 'q') {
        q = double.tryParse(value) ?? 1.0;
      }
    }
    return _ContactCandidate(uri: parsed, rawUri: uri, q: q);
  }

  Iterable<String> _splitTopLevelCommas(String s) sync* {
    var depth = 0;
    var inQuote = false;
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == '"' && (i == 0 || s[i - 1] != r'\')) {
        inQuote = !inQuote;
      }
      if (inQuote) continue;
      if (ch == '<') depth++;
      if (ch == '>') depth--;
      if (ch == ',' && depth == 0) {
        yield s.substring(start, i);
        start = i + 1;
      }
    }
    yield s.substring(start);
  }

  bool _allBranchesFinalized(_ForkContext ctx) =>
      ctx.branches.values.every((bs) => bs.finalized);

  void _commitBest(_ForkContext ctx) {
    if (ctx.verdicts.isEmpty || ctx.committed) return;
    ctx.committed = true;
    final responses = ctx.verdicts.whereType<_ResponseVerdict>().toList();
    final synth = ctx.verdicts.whereType<_LocalVerdict>().toList();
    if (responses.isNotEmpty) {
      // §16.7 step 6: lowest class wins. 503 is deprioritised unless
      // it is the only response.
      final totalCount = ctx.verdicts.length;
      responses.sort((a, b) {
        int priority(int code) =>
            code == 503 && totalCount > 1 ? 99 : (code ~/ 100);
        final priA = priority(a.response.statusCode);
        final priB = priority(b.response.statusCode);
        if (priA != priB) return priA.compareTo(priB);
        return a.response.statusCode.compareTo(b.response.statusCode);
      });
      final best = responses.first.response;
      if (best.statusCode == 401 || best.statusCode == 407) {
        // §16.7 step 7: aggregate WWW-Authenticate / Proxy-Authenticate
        // from every 401/407 response in this context.
        _relayAggregatedAuth(
          ctx.serverTx,
          best,
          responses.map((v) => v.response),
        );
      } else {
        _relayResponse(ctx.serverTx, best);
      }
      return;
    }
    // Only synthetic verdicts — pick lowest code (408 beats 503).
    synth.sort((a, b) => a.code.compareTo(b.code));
    final pick = synth.first;
    _replyOnTx(ctx.serverTx, ctx.upstreamRequest, pick.code, pick.reason);
  }

  void _fanoutCancel(_ForkContext ctx, {ClientTransaction? exceptTx}) {
    // Drop any queued (not-yet-started) serial-mode targets so they
    // don't auto-start on the cancelled branch's 487.
    ctx.pending.clear();
    for (final entry in ctx.branches.entries) {
      final tx = entry.key;
      final bs = entry.value;
      if (identical(tx, exceptTx)) continue;
      if (bs.finalized || bs.cancelSent) continue;
      bs.cancelSent = true;
      final bytes = _buildUpstreamCancel(bs.outboundInvite);
      final SipRequest cancel;
      try {
        cancel = _parser.parse(bytes) as SipRequest;
      } on SipParseError {
        continue;
      }
      transactionManager.startNonInviteClient(
        request: cancel,
        requestBytes: bytes,
        destination: bs.destination,
      );
    }
  }

  void _onTimerC(
    _ForkContext ctx,
    ClientTransaction clientTx,
    _BranchState bs,
  ) {
    if (bs.finalized || bs.cancelSent) return;
    bs.cancelSent = true;
    final bytes = _buildUpstreamCancel(bs.outboundInvite);
    try {
      final cancel = _parser.parse(bytes) as SipRequest;
      transactionManager.startNonInviteClient(
        request: cancel,
        requestBytes: bytes,
        destination: bs.destination,
      );
    } on SipParseError {
      // give up
    }
  }
}

class _LooseRoutingResult {
  _LooseRoutingResult(this.req, this.routeOverride);
  final SipRequest req;
  final Endpoint? routeOverride;
}

class _InviteContext {
  _InviteContext({
    required this.serverTx,
    required this.clientTx,
    required this.outboundInvite,
    required this.upstreamDest,
  });
  final ServerTransaction serverTx;
  final ClientTransaction clientTx;
  final SipRequest outboundInvite;
  final Endpoint upstreamDest;
  bool cancelSent = false;
}

class _ForkContext {
  _ForkContext({
    required this.serverTx,
    required this.upstreamRequest,
    required this.mode,
    required this.baseBranch,
    required this.baseMaxForwards,
    required this.followRedirects,
    required this.maxRedirects,
  });

  final ServerTransaction serverTx;
  final SipRequest upstreamRequest;
  final ForkingMode mode;
  final String baseBranch;
  final int baseMaxForwards;
  final bool followRedirects;
  final int maxRedirects;
  final Map<ClientTransaction, _BranchState> branches =
      <ClientTransaction, _BranchState>{};
  final List<_PendingBranch> pending = <_PendingBranch>[];
  final List<_Verdict> verdicts = <_Verdict>[];
  bool committed = false;
  bool cancelledFromUpstream = false;
  int redirectHops = 0;
}

class _PendingBranch {
  _PendingBranch({
    required this.destination,
    required this.outboundInvite,
    required this.outBytes,
  });

  final Endpoint destination;
  final SipRequest outboundInvite;
  final Uint8List outBytes;
}

class _BranchState {
  _BranchState({required this.destination, required this.outboundInvite});

  final Endpoint destination;
  final SipRequest outboundInvite;
  ScheduledTask? timerC;
  bool finalized = false;
  bool cancelSent = false;
}

sealed class _Verdict {
  const _Verdict();
}

final class _ResponseVerdict extends _Verdict {
  const _ResponseVerdict(this.response);
  final SipResponse response;
}

final class _LocalVerdict extends _Verdict {
  const _LocalVerdict(this.code, this.reason);
  final int code;
  final String reason;
}

class _ContactCandidate {
  _ContactCandidate({required this.uri, required this.rawUri, required this.q});
  final SipUri uri;
  final String rawUri;
  final double q;
}
