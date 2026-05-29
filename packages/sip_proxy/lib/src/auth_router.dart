import 'package:meta/meta.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'local_reply.dart';
import 'router.dart';
import 'routing_action.dart';

/// Which header pair this [AuthRouter] enforces.
///
/// * [endpoint] — `Authorization` / `WWW-Authenticate`, 401
///   Unauthorized. Use when the proxy is acting as the request
///   target (UAS-style).
/// * [proxy] — `Proxy-Authorization` / `Proxy-Authenticate`, 407
///   Proxy Authentication Required. Use for forwarding proxies.
enum AuthChallengeMode { endpoint, proxy }

/// [Router] decorator that enforces digest authentication on
/// inbound requests before delegating to [inner].
///
/// On `AuthResult.ok` the request flows through unchanged. On any
/// other outcome a local 401 / 407 reply is produced via
/// [buildLocalReply] with the appropriate challenge header
/// (`stale=true` when the verdict was `stale`, so well-behaved
/// clients reuse their cached credentials without prompting the
/// user). Non-request messages (responses, ACK that doesn't carry
/// auth) bypass the router.
///
/// Methods listed in [bypassMethods] (default: `ACK`, `CANCEL`)
/// always skip the challenge per RFC 3261 §22.1 — ACK has no
/// response and CANCEL inherits the parent transaction's auth.
@immutable
final class AuthRouter implements Router {
  AuthRouter({
    required this.inner,
    required this.challenger,
    this.mode = AuthChallengeMode.proxy,
    Set<String> bypassMethods = const {'ACK', 'CANCEL'},
  }) : bypassMethods = {for (final m in bypassMethods) m.toUpperCase()};

  final Router inner;
  final DigestChallenger challenger;
  final AuthChallengeMode mode;
  final Set<String> bypassMethods;

  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    final msg = message.message;
    if (msg is! SipRequest) return inner.route(message);
    if (bypassMethods.contains(msg.method.toUpperCase())) {
      return inner.route(message);
    }

    final headerName = switch (mode) {
      AuthChallengeMode.endpoint => 'authorization',
      AuthChallengeMode.proxy => 'proxy-authorization',
    };
    final verdict = await challenger.verifyRequest(msg, headerName: headerName);
    if (verdict.authenticated) {
      return inner.route(message);
    }

    final (code, reason, challengeHeader) = switch (mode) {
      AuthChallengeMode.endpoint => (401, 'Unauthorized', 'WWW-Authenticate'),
      AuthChallengeMode.proxy => (
        407,
        'Proxy Authentication Required',
        'Proxy-Authenticate',
      ),
    };
    final challenge = challenger.buildChallenge(
      stale: verdict.result == AuthResult.stale,
    );
    return [
      buildLocalReply(
        message,
        msg,
        code,
        reason,
        extraHeaders: [MapEntry(challengeHeader, challenge.toString())],
      ),
    ];
  }
}
