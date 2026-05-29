import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_guard/sip_guard.dart';
import 'package:sip_transport/sip_transport.dart';

import 'local_reply.dart';
import 'router.dart';
import 'routing_action.dart';

/// [Router] decorator that runs `sip_guard` checks before delegating
/// to [inner]. Failures are turned into local SIP responses
/// (`ReplyAction`) so the proxy never forwards them; successes pass
/// through unchanged.
///
/// Order of checks per request:
///   1. [secFilter] — yields 403 Forbidden on deny.
///   2. [pikeLimiter] — yields 429 Too Many Requests on trip, with
///      `Retry-After` set from `RateBlocked.retryAfter`.
///   3. [pipes] — each one in order; first to trip yields 503 Service
///      Unavailable tagged with the offending pipe's name.
///
/// All guards are optional; an empty configuration is a transparent
/// pass-through.
@immutable
final class GuardedRouter implements Router {
  const GuardedRouter({
    required this.inner,
    this.secFilter,
    this.pikeLimiter,
    this.pipes = const <PipeLimit>[],
    this.pikeKey,
  });

  final Router inner;
  final SecFilter? secFilter;
  final PikeLimiter? pikeLimiter;
  final List<PipeLimit> pipes;

  /// Override key extractor for [pikeLimiter]. Defaults to the
  /// source IP literal.
  final String Function(InboundSipMessage)? pikeKey;

  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    final msg = message.message;
    if (msg is! SipRequest) {
      return inner.route(message);
    }

    final secF = secFilter;
    if (secF != null && !secF.isEmpty) {
      String? fromUri;
      String? fromDomain;
      try {
        final na = msg.parseFrom();
        fromUri = na.uri.toString();
        fromDomain = na.uri.host;
      } on SipParseError {
        // Malformed From — leave both null; SecFilter skips those rules.
      }
      final ua = msg.firstHeader('user-agent')?.value();
      final dec = secF.check(
        sourceIp: message.source.address.address,
        fromUri: fromUri,
        fromDomain: fromDomain,
        userAgent: ua,
      );
      if (dec is SecDenied) {
        return [
          buildLocalReply(message, msg, 403, 'Forbidden (${dec.reason.name})'),
        ];
      }
    }

    final pike = pikeLimiter;
    if (pike != null) {
      final key = pikeKey?.call(message) ?? message.source.address.address;
      final dec = await pike.check(key);
      if (dec is RateBlocked) {
        return [
          buildLocalReply(
            message,
            msg,
            429,
            'Too Many Requests',
            extraHeaders: [
              MapEntry('Retry-After', _retryAfterSeconds(dec.retryAfter)),
            ],
          ),
        ];
      }
    }

    for (final p in pipes) {
      final dec = await p.check();
      if (dec is RateBlocked) {
        return [
          buildLocalReply(
            message,
            msg,
            503,
            'Service Unavailable (pipe ${p.name})',
            extraHeaders: [
              MapEntry('Retry-After', _retryAfterSeconds(dec.retryAfter)),
            ],
          ),
        ];
      }
    }

    return inner.route(message);
  }

  static String _retryAfterSeconds(Duration d) {
    final s = (d.inMilliseconds / 1000).ceil();
    return (s < 1 ? 1 : s).toString();
  }
}
