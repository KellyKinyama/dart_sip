import 'dart:async';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'failover_sender.dart' show FailoverNoTargets, FailoverExhausted, TargetResolver;
import 'handle.dart';
import 'outbound_request.dart';

/// Minimal in-flight INVITE shape that [InviteFailoverSender] needs.
/// Real UAC code uses [UacInviteHandle] (which already exposes these
/// members); tests can supply a lightweight fake without building a
/// full transactional runner.
abstract interface class InviteCall {
  Stream<SipResponse> get responses;
  Future<SipResponse> get finalResponse;
  Future<void> cancel();
}

/// Wraps a [UacInviteHandle] so it satisfies [InviteCall].
InviteCall inviteCallFromHandle(UacInviteHandle handle) =>
    _HandleInviteCall(handle);

class _HandleInviteCall implements InviteCall {
  _HandleInviteCall(this._h);
  final UacInviteHandle _h;
  @override
  Stream<SipResponse> get responses => _h.responses;
  @override
  Future<SipResponse> get finalResponse => _h.finalResponse;
  @override
  Future<void> cancel() => _h.cancel();
}

/// Function that hands an INVITE off to a transaction layer at a
/// specific [Endpoint] and returns the in-flight call.
typedef InviteSendOp = Future<InviteCall> Function(
  OutboundRequest req,
  Endpoint destination,
);

/// RFC 3263 §4.3 client-side failover for INVITE: try each resolved
/// endpoint in turn, but **only until provisional or final response
/// activity is observed**. Once any non-failover response arrives,
/// the helper commits to that endpoint and returns the live
/// [InviteCall]; subsequent failover is the caller's problem because
/// dialog state may already be forming.
///
/// Failover triggers, matching the non-INVITE rules:
///   * `sendOp` throws (transport-level send error);
///   * the call's final response is 503 Service Unavailable AND no
///     non-failover response was seen first;
///   * the call's `finalResponse` future completes with an error
///     before any provisional response is observed.
///
/// Any 1xx (except 100 Trying, which is also accepted) commits.
final class InviteFailoverSender {
  InviteFailoverSender({
    required this.resolveTargets,
    required this.sendOp,
  });

  final TargetResolver resolveTargets;
  final InviteSendOp sendOp;

  final List<Endpoint> _lastAttempted = <Endpoint>[];

  /// Endpoints attempted by the most recent [send] call, in order.
  List<Endpoint> get lastAttempted => List.unmodifiable(_lastAttempted);

  @mustCallSuper
  Future<InviteCall> send(OutboundRequest req, SipUri target) async {
    _lastAttempted.clear();
    final endpoints = await resolveTargets(target);
    if (endpoints.isEmpty) throw FailoverNoTargets(target);

    Object? lastError;
    for (final ep in endpoints) {
      _lastAttempted.add(ep);
      InviteCall? call;
      try {
        call = await sendOp(req, ep);
      } on Object catch (e) {
        lastError = e;
        continue;
      }

      final settled = Completer<_InviteOutcome>();
      late StreamSubscription<SipResponse> sub;
      sub = call.responses.listen(
        (rsp) {
          if (settled.isCompleted) return;
          // 503 is the documented failover trigger; everything else
          // commits this endpoint.
          if (rsp.statusCode == 503) {
            settled.complete(_InviteOutcome.failover(rsp));
          } else {
            settled.complete(_InviteOutcome.commit());
          }
        },
        onError: (Object e, StackTrace _) {
          if (!settled.isCompleted) {
            settled.complete(_InviteOutcome.failover(e));
          }
        },
      );
      unawaited(call.finalResponse.then(
        (rsp) {
          if (!settled.isCompleted) {
            settled.complete(
              rsp.statusCode == 503
                  ? _InviteOutcome.failover(rsp)
                  : _InviteOutcome.commit(),
            );
          }
        },
        onError: (Object e, StackTrace _) {
          if (!settled.isCompleted) {
            settled.complete(_InviteOutcome.failover(e));
          }
        },
      ));

      final outcome = await settled.future;
      await sub.cancel();

      if (outcome.commit) return call;

      lastError = outcome.error;
      // 503-after-commit cancellation isn't needed (transaction is
      // already done from the layer's POV), but we still call cancel
      // defensively so any pool state can be released.
      try {
        await call.cancel();
      } on Object {
        // Best-effort.
      }
    }

    throw FailoverExhausted(
      target: target,
      attempted: List.unmodifiable(_lastAttempted),
      lastError: lastError!,
    );
  }
}

class _InviteOutcome {
  _InviteOutcome._(this.commit, this.error);
  factory _InviteOutcome.commit() => _InviteOutcome._(true, null);
  factory _InviteOutcome.failover(Object e) => _InviteOutcome._(false, e);
  final bool commit;
  final Object? error;
}
