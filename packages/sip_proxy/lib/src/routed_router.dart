import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart' as rt;
import 'package:sip_transport/sip_transport.dart';

import 'local_reply.dart';
import 'router.dart';
import 'routing_action.dart';
import 'wire_builder.dart';

/// Adapts a `sip_route.Engine` to the proxy [Router] interface so
/// declarative rules can drive a live transport. Responses (and
/// requests that the engine has no rule for) are delegated to an
/// optional [fallback] router (typically a [Router] implementation
/// like `StatelessProxy`). With no fallback, unhandled requests get
/// a `404 Not Found` and responses are dropped.
///
/// The translation:
///
///  * `SetHeader` / `RemoveHeader` route actions are accumulated and
///    applied to the outbound wire builder.
///  * A `Reply` route action short-circuits the chain and produces a
///    locally-generated response (any later actions are ignored).
///  * A `Drop` route action ends the chain immediately.
///  * A terminal `Forward` action resolves the next-hop and emits the
///    forwarded request, with a new Via prepended and Max-Forwards
///    decremented (RFC 3261 §16.6).
final class RoutedRouter implements Router {
  RoutedRouter({
    required rt.Engine engine,
    required this.localEndpoint,
    this.fallback,
    int defaultMaxForwards = 70,
    String branchPrefix = 'z9hG4bK-rtd-',
  }) : _provider = (() => engine),
       _defaultMaxForwards = defaultMaxForwards,
       _branchPrefix = branchPrefix;

  /// Construct from a live [rt.EngineProvider] (typically
  /// `EngineHolder.provider`). The provider is invoked on every
  /// call to [route], so atomic engine swaps via
  /// [rt.EngineHolder.replace] take effect on the next request.
  RoutedRouter.fromProvider({
    required rt.EngineProvider provider,
    required this.localEndpoint,
    this.fallback,
    int defaultMaxForwards = 70,
    String branchPrefix = 'z9hG4bK-rtd-',
  }) : _provider = provider,
       _defaultMaxForwards = defaultMaxForwards,
       _branchPrefix = branchPrefix;

  final rt.EngineProvider _provider;

  /// The engine in force right now (resolved through the provider).
  rt.Engine get engine => _provider();

  final Endpoint localEndpoint;
  final Router? fallback;
  final int _defaultMaxForwards;
  final String _branchPrefix;

  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    final msg = message.message;
    if (msg is! SipRequest) {
      return fallback?.route(message) ?? const [DropAction('response ignored')];
    }
    final ctx = rt.MessageContext.fromInbound(message);
    final actions = _provider().evaluate(ctx);
    if (actions.isEmpty) {
      if (fallback != null) return fallback!.route(message);
      return [_reply(message, msg, 404, 'Not Found')];
    }
    return _apply(message, msg, actions);
  }

  Future<List<RoutingAction>> _apply(
    InboundSipMessage inbound,
    SipRequest req,
    List<rt.RouteAction> actions,
  ) async {
    final headerEdits = <rt.RouteAction>[];
    for (final a in actions) {
      switch (a) {
        case rt.ReplyAction(:final statusCode, :final reason):
          return [_reply(inbound, req, statusCode, reason ?? '')];
        case rt.DropAction(:final reason):
          return [DropAction(reason.isEmpty ? 'route drop' : reason)];
        case rt.SetHeaderAction():
        case rt.RemoveHeaderAction():
          headerEdits.add(a);
        case rt.ForwardAction(:final host, :final port, :final transport):
          return _forward(inbound, req, host, port, transport, headerEdits);
      }
    }
    // No terminal action — engine asked for header edits only with no
    // forward / reply / drop. Treat as unhandled.
    if (fallback != null) return fallback!.route(inbound);
    return [_reply(inbound, req, 404, 'Not Found')];
  }

  Future<List<RoutingAction>> _forward(
    InboundSipMessage inbound,
    SipRequest req,
    String host,
    int? port,
    String? transportToken,
    List<rt.RouteAction> headerEdits,
  ) async {
    // Max-Forwards check (§16.6.3).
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
    if (mf == 0) return [_reply(inbound, req, 483, 'Too Many Hops')];

    final transport = _parseTransport(transportToken);
    final destination = await _resolve(host, port, transport);
    if (destination == null) {
      return [_reply(inbound, req, 502, 'Unresolvable next hop')];
    }

    // Top Via must exist for branch derivation (§16.6.8).
    final vias = req.parseVias();
    if (vias.isEmpty) return [const DropAction('request without Via')];
    final branch = _computeBranch(req, vias.first);

    final builder = SipWireBuilder.from(req)
      ..prependHeader('via', _viaLine(branch))
      ..replaceFirstHeader('max-forwards', (mf - 1).toString());
    for (final edit in headerEdits) {
      switch (edit) {
        case rt.SetHeaderAction(:final name, :final value):
          builder.replaceFirstHeader(name.toLowerCase(), value);
        case rt.RemoveHeaderAction(:final name):
          builder.removeFirstHeader(name.toLowerCase());
        case _:
          break;
      }
    }
    return [ForwardAction(bytes: builder.build(), destination: destination)];
  }

  // -------------------------------------------------------------------------

  Future<Endpoint?> _resolve(
    String host,
    int? port,
    TransportProtocol transport,
  ) async {
    final p = port ?? transport.defaultPort;
    final literal = _tryParseLiteral(host);
    if (literal != null) {
      return Endpoint(address: literal, port: p, protocol: transport);
    }
    try {
      final lookup = await InternetAddress.lookup(host);
      if (lookup.isEmpty) return null;
      return Endpoint(address: lookup.first, port: p, protocol: transport);
    } on SocketException {
      return null;
    }
  }

  static TransportProtocol _parseTransport(String? token) {
    if (token == null) return TransportProtocol.udp;
    return switch (token.toUpperCase()) {
      'UDP' => TransportProtocol.udp,
      'TCP' => TransportProtocol.tcp,
      'TLS' => TransportProtocol.tls,
      'WS' => TransportProtocol.ws,
      'WSS' => TransportProtocol.wss,
      'QUIC' => TransportProtocol.quic,
      _ => TransportProtocol.udp,
    };
  }

  static InternetAddress? _tryParseLiteral(String host) {
    if (host.isEmpty) return null;
    try {
      return InternetAddress(host);
    } on ArgumentError {
      return null;
    }
  }

  String _viaLine(String branch) {
    final hostPart = localEndpoint.isIPv6
        ? '[${localEndpoint.address.address}]'
        : localEndpoint.address.address;
    return 'SIP/2.0/${localEndpoint.protocol.token} '
        '$hostPart:${localEndpoint.port};branch=$branch;rport';
  }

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

  ReplyAction _reply(
    InboundSipMessage inbound,
    SipRequest req,
    int code,
    String reason,
  ) => buildLocalReply(inbound, req, code, reason);
}
