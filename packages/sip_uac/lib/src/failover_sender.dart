import 'dart:async';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'handle.dart';
import 'outbound_request.dart';

/// Function that hands a request off to a transaction layer at a
/// specific [Endpoint] and yields the final response. Typically wraps
/// `runner.send(req, ep).then((h) => h.finalResponse)`.
typedef UacSendOp = Future<SipResponse> Function(
  OutboundRequest req,
  Endpoint destination,
);

/// Convenience adapter that bridges a runner-style sender (returning
/// a [UacRequestHandle]) to the [UacSendOp] signature expected by
/// [FailoverSender].
UacSendOp uacSendOpFromHandle(
  Future<UacRequestHandle> Function(OutboundRequest, Endpoint) send,
) =>
    (req, ep) async => (await send(req, ep)).finalResponse;

/// Function that ranks transport endpoints for a SIP URI per RFC 3263.
/// Typically `SipResolver.resolve` from `sip_dns`.
typedef TargetResolver = Future<List<Endpoint>> Function(SipUri target);

/// Thrown when [FailoverSender.send] is asked to dispatch a request
/// for which the resolver returned no endpoints.
final class FailoverNoTargets implements Exception {
  FailoverNoTargets(this.target);
  final SipUri target;
  @override
  String toString() => 'FailoverNoTargets($target)';
}

/// Thrown when every endpoint in the resolved candidate list failed
/// with either a transport-level error or a 503 response.
final class FailoverExhausted implements Exception {
  FailoverExhausted({
    required this.target,
    required this.attempted,
    required this.lastError,
  });
  final SipUri target;
  final List<Endpoint> attempted;
  final Object lastError;
  @override
  String toString() =>
      'FailoverExhausted(target=$target, attempts=${attempted.length}, '
      'lastError=$lastError)';
}

/// RFC 3263 §4.3 client-side failover for non-INVITE out-of-dialog
/// requests: resolve the target URI to an ordered endpoint list,
/// then try each endpoint in turn until one returns a final response
/// other than 503 (Service Unavailable). Transport-level errors are
/// also treated as failover triggers.
///
/// INVITE is intentionally out of scope here — failover for INVITE
/// has additional dialog/CANCEL semantics that this helper does not
/// model. Use it for OPTIONS, MESSAGE, REGISTER, etc.
final class FailoverSender {
  FailoverSender({
    required this.resolveTargets,
    required this.sendOp,
  });

  final TargetResolver resolveTargets;
  final UacSendOp sendOp;

  final List<Endpoint> _lastAttempted = <Endpoint>[];

  /// Endpoints attempted by the most recent [send] call, in order.
  /// Useful for tests and diagnostics.
  List<Endpoint> get lastAttempted => List.unmodifiable(_lastAttempted);

  /// Resolve [target], dispatch [req] to each endpoint in turn, and
  /// return the first final response whose status is not 503.
  ///
  /// Throws [FailoverNoTargets] if the resolver yields nothing, and
  /// [FailoverExhausted] if every endpoint either errored or
  /// returned 503.
  @mustCallSuper
  Future<SipResponse> send(OutboundRequest req, SipUri target) async {
    _lastAttempted.clear();
    final endpoints = await resolveTargets(target);
    if (endpoints.isEmpty) throw FailoverNoTargets(target);

    Object? lastError;
    for (final ep in endpoints) {
      _lastAttempted.add(ep);
      try {
        final rsp = await sendOp(req, ep);
        if (rsp.statusCode == 503) {
          lastError = rsp;
          continue;
        }
        return rsp;
      } on Object catch (e) {
        lastError = e;
      }
    }
    throw FailoverExhausted(
      target: target,
      attempted: List.unmodifiable(_lastAttempted),
      lastError: lastError!,
    );
  }
}
