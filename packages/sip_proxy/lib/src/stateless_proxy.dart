import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'router.dart';
import 'routing_action.dart';
import 'wire_builder.dart';

/// RFC 3261 §16.11 stateless proxy. Decides routing on each message
/// independently, with no transaction state.
///
/// Limitations (Phase 3 first cut):
/// - No Route header / loose-routing handling (uses Request-URI directly).
/// - No DNS NAPTR/SRV; resolves host to A/AAAA via `InternetAddress.lookup`.
/// - UDP only on outbound.
/// - No Record-Route insertion (stateless proxies should typically not
///   record-route anyway).
/// - Loop detection skipped (allowed for stateless per §16.11).
final class StatelessProxy implements Router {
  StatelessProxy({
    required this.localEndpoint,
    int defaultMaxForwards = 70,
    String branchPrefix = 'z9hG4bK-prx-',
  }) : _defaultMaxForwards = defaultMaxForwards,
       _branchPrefix = branchPrefix;

  /// The address our outbound Via should advertise. Usually the same as
  /// the transport's local endpoint, but separately injectable so the
  /// proxy can announce a public address while binding to 0.0.0.0.
  final Endpoint localEndpoint;
  final int _defaultMaxForwards;
  final String _branchPrefix;

  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    final msg = message.message;
    return switch (msg) {
      SipRequest() => _routeRequest(message, msg),
      SipResponse() => _routeResponse(message, msg),
    };
  }

  // ---------------- requests ----------------

  Future<List<RoutingAction>> _routeRequest(
    InboundSipMessage inbound,
    SipRequest req,
  ) async {
    // RFC 3261 §16.3 - basic validity. Missing top Via is fatal; the
    // request can't be answered or forwarded sensibly.
    final vias = req.parseVias();
    if (vias.isEmpty) {
      return [const DropAction('request without Via')];
    }

    // Max-Forwards check (§16.6.3). Absent = treat as default.
    final mfHeader = req.firstHeader('max-forwards');
    int mf;
    if (mfHeader == null) {
      mf = _defaultMaxForwards;
    } else {
      final parsed = int.tryParse(mfHeader.value().trim());
      if (parsed == null || parsed < 0) {
        return [const DropAction('malformed Max-Forwards')];
      }
      mf = parsed;
    }
    if (mf == 0) {
      return [_reply(inbound, req, 483, 'Too Many Hops')];
    }

    // Determine next hop. First cut: parse Request-URI literally.
    final SipUri target;
    try {
      target = SipUri.parse(req.requestUri);
    } on SipParseError catch (e) {
      return [_reply(inbound, req, 400, 'Bad Request-URI: ${e.message}')];
    }

    final Endpoint? destination;
    try {
      destination = await _resolve(target);
    } on SocketException catch (e) {
      return [_reply(inbound, req, 502, 'DNS failure: ${e.message}')];
    }
    if (destination == null) {
      return [_reply(inbound, req, 502, 'Unresolvable next hop')];
    }

    // Build outbound wire: prepend new Via, decrement Max-Forwards.
    final branch = _computeBranch(req, vias.first);
    final builder = SipWireBuilder.from(req)
      ..prependHeader('via', _viaLine(branch))
      ..replaceFirstHeader('max-forwards', (mf - 1).toString());
    final bytes = builder.build();

    return [ForwardAction(bytes: bytes, destination: destination)];
  }

  // ---------------- responses ----------------

  Future<List<RoutingAction>> _routeResponse(
    InboundSipMessage inbound,
    SipResponse resp,
  ) async {
    final vias = resp.parseVias();
    if (vias.length < 2) {
      // Either no Via (malformed) or just our own — response is for us.
      return [const DropAction('response with insufficient Via headers')];
    }

    // Pop the top Via (ours) and re-emit.
    final builder = SipWireBuilder.from(resp)..removeFirstHeader('via');
    final bytes = builder.build();

    // Next-hop is derived from the (now top) second Via per §18.2.2 with
    // RFC 3581 preference for `received` / `rport`.
    final next = vias[1];
    final Endpoint dest;
    try {
      dest = await _endpointFromVia(next);
    } on SocketException catch (e) {
      return [DropAction('cannot resolve next Via: ${e.message}')];
    }
    return [ForwardAction(bytes: bytes, destination: dest)];
  }

  // ---------------- helpers ----------------

  String _viaLine(String branch) {
    final hostPart = localEndpoint.isIPv6
        ? '[${localEndpoint.address.address}]'
        : localEndpoint.address.address;
    return 'SIP/2.0/${localEndpoint.protocol.token} '
        '$hostPart:${localEndpoint.port};branch=$branch;rport';
  }

  /// RFC 3261 §16.11 requires the branch to be deterministic in incoming
  /// fields so retransmissions hash to the same outgoing branch. If the
  /// incoming top Via is already RFC 3261 compliant (its branch begins
  /// with `z9hG4bK`), we reuse the unique tail; otherwise we hash the
  /// canonical key tuple.
  String _computeBranch(SipRequest req, ViaHeader topVia) {
    final topBranch = topVia.branch;
    if (topBranch != null && topBranch.startsWith('z9hG4bK')) {
      return '$_branchPrefix${topBranch.substring(7)}';
    }
    final cseq = req.firstHeader('cseq')?.value() ?? '';
    final from = req.firstHeader('from')?.value() ?? '';
    final to = req.firstHeader('to')?.value() ?? '';
    final callId = req.callId ?? '';
    final key = [
      req.requestUri,
      topVia.host,
      topVia.port?.toString() ?? '',
      topBranch ?? '',
      callId,
      cseq,
      from,
      to,
    ];
    final hash = Object.hashAll(
      key,
    ).toUnsigned(32).toRadixString(16).padLeft(8, '0');
    return '$_branchPrefix$hash';
  }

  Future<Endpoint?> _resolve(SipUri uri) async {
    final port = uri.port ?? TransportProtocol.udp.defaultPort;
    final host = uri.host;
    // Literal IP fast path.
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

  Future<Endpoint> _endpointFromVia(ViaHeader via) async {
    // RFC 3581: prefer `received` over sent-by host.
    final hostStr = via.received ?? via.host;
    // RFC 3581: prefer `rport` if it carries a value.
    final port = via.rport ?? via.port ?? TransportProtocol.udp.defaultPort;
    final literal = _tryParseLiteral(hostStr);
    final addr = literal ?? (await InternetAddress.lookup(hostStr)).first;
    return Endpoint(
      address: addr,
      port: port,
      protocol: _transportFromVia(via),
    );
  }

  static TransportProtocol _transportFromVia(ViaHeader via) =>
      switch (via.transport.toUpperCase()) {
        'UDP' => TransportProtocol.udp,
        'TCP' => TransportProtocol.tcp,
        'TLS' => TransportProtocol.tls,
        'WS' => TransportProtocol.ws,
        'WSS' => TransportProtocol.wss,
        'QUIC' => TransportProtocol.quic,
        _ => TransportProtocol.udp,
      };

  static InternetAddress? _tryParseLiteral(String host) {
    if (host.isEmpty) return null;
    try {
      return InternetAddress(host);
    } on ArgumentError {
      return null;
    }
  }

  ReplyAction _reply(
    InboundSipMessage inbound,
    SipRequest req,
    int code,
    String reason,
  ) {
    // Build a minimal RFC 3261 §8.2.6 response by copying the request's
    // Via, From, To, Call-ID, CSeq (no Contact, no body).
    final viaValues = <String>[for (final h in req.headersOf('via')) h.value()];
    final from = req.firstHeader('from')?.value() ?? '';
    final to = req.firstHeader('to')?.value() ?? '';
    final callId = req.callId ?? '';
    final cseq = req.firstHeader('cseq')?.value() ?? '';
    final buf = StringBuffer()
      ..write('SIP/2.0 ')
      ..write(code)
      ..write(' ')
      ..write(reason)
      ..write('\r\n');
    for (final v in viaValues) {
      buf
        ..write('Via: ')
        ..write(v)
        ..write('\r\n');
    }
    buf
      ..write('From: ')
      ..write(from)
      ..write('\r\n')
      ..write('To: ')
      ..write(to)
      ..write('\r\n')
      ..write('Call-ID: ')
      ..write(callId)
      ..write('\r\n')
      ..write('CSeq: ')
      ..write(cseq)
      ..write('\r\n')
      ..write('Content-Length: 0\r\n')
      ..write('\r\n');
    final bytes = Uint8List.fromList(utf8.encode(buf.toString()));
    return ReplyAction(
      bytes: bytes,
      destination: inbound.source,
      statusCode: code,
    );
  }
}
