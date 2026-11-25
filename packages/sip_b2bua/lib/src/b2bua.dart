import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:sip_uas/sip_uas.dart';

const _parser = SipParser();
const _magicCookie = 'z9hG4bK';

/// Result of a [B2buaRouteFn]: dial one target ([B2buaRoute]), dial
/// several ([B2buaFork]), or answer the A-leg directly
/// ([B2buaReject]). A `null` result rejects the A-leg with 404.
sealed class B2buaRouteResult {
  const B2buaRouteResult();
}

/// The B-leg target the [B2bua] should dial in response to an inbound
/// A-leg INVITE.
@immutable
final class B2buaRoute extends B2buaRouteResult {
  const B2buaRoute({
    required this.destination,
    required this.requestUri,
    required this.to,
    this.from,
    this.ringTimeout,
  });

  /// Network endpoint the B-leg INVITE should be sent to.
  final Endpoint destination;

  /// Request-URI for the B-leg INVITE.
  final SipUri requestUri;

  /// To address-of-record for the B-leg INVITE (no tag — RFC 3261
  /// §8.1.1.2).
  final NameAddr to;

  /// Optional From address-of-record for the B-leg INVITE. When null
  /// the B2BUA falls back to [B2bua.b2buaFrom], then to
  /// `<sip:b2bua@localhost>`. The UAC runner stamps a fresh tag.
  final NameAddr? from;

  /// No-answer timeout for this target. When it expires the B-leg is
  /// CANCELled. Used alone, it bounds the whole call attempt and the
  /// A-leg gets [B2bua.noAnswerStatus]. Inside a [B2buaFork] it bounds
  /// only this target, and the fork moves on. Falls back to
  /// [B2bua.ringTimeout] when used alone.
  final Duration? ringTimeout;
}

/// Answer the A-leg INVITE with a final non-2xx response instead of
/// dialling anything. Use it for authentication challenges (401/407
/// with a `WWW-Authenticate` / `Proxy-Authenticate` header), 403, 480,
/// 486 and similar policy decisions.
@immutable
final class B2buaReject extends B2buaRouteResult {
  const B2buaReject(
    this.statusCode,
    this.reasonPhrase, {
    this.extraHeaders = const <MapEntry<String, String>>[],
  }) : assert(
         statusCode >= 300 && statusCode < 700,
         'reject status must be a final non-2xx code',
       );

  final int statusCode;
  final String reasonPhrase;
  final List<MapEntry<String, String>> extraHeaders;
}

/// How a [B2buaFork] dials its targets.
enum B2buaForkMode {
  /// Ring every target at once. The first 2xx wins and the rest are
  /// CANCELled. A late 2xx from a losing target is ACKed and then
  /// released with BYE.
  parallel,

  /// Ring targets one after another until one answers. A 6xx stops
  /// the hunt.
  sequential,
}

/// Dial several B-leg targets for one A-leg INVITE (ring groups,
/// multi-device extensions, trunk failover).
///
/// If nobody answers, the A-leg gets the best final response (6xx
/// first, then the lowest status class, ties going to the first
/// received). If the fork-wide [ringTimeout] (or [B2bua.ringTimeout])
/// expires first, every pending target is CANCELled and the A-leg gets
/// [B2bua.noAnswerStatus].
@immutable
final class B2buaFork extends B2buaRouteResult {
  B2buaFork({
    required List<B2buaRoute> targets,
    this.mode = B2buaForkMode.parallel,
    this.ringTimeout,
  }) : targets = List<B2buaRoute>.unmodifiable(targets) {
    if (this.targets.isEmpty) {
      throw ArgumentError.value(targets, 'targets', 'must not be empty');
    }
  }

  final List<B2buaRoute> targets;
  final B2buaForkMode mode;

  /// Overall no-answer timeout for the whole fork.
  final Duration? ringTimeout;
}

/// How a [B2buaHunt] stage ended without an answer.
enum B2buaHuntOutcome {
  /// The stage's targets said busy (486). A 6xx ends the whole hunt.
  busy,

  /// The stage's ring time ran out.
  noAnswer,

  /// Anything else: 480, 404, 5xx, unreachable devices.
  failure,
}

/// One stage of a [B2buaHunt]: a set of targets rung like a [B2buaFork].
@immutable
final class B2buaHuntStage {
  B2buaHuntStage({
    required List<B2buaRoute> targets,
    this.mode = B2buaForkMode.parallel,
    this.ringTimeout,
    Set<B2buaHuntOutcome> when = const {...B2buaHuntOutcome.values},
  }) : targets = List<B2buaRoute>.unmodifiable(targets),
       when = Set.unmodifiable(when) {
    if (this.targets.isEmpty) {
      throw ArgumentError.value(targets, 'targets', 'must not be empty');
    }
  }

  final List<B2buaRoute> targets;
  final B2buaForkMode mode;

  /// How long this stage rings before the hunt moves on. Falls back to
  /// [B2bua.ringTimeout].
  final Duration? ringTimeout;

  /// Outcomes of the last stage rung that lead to this one; otherwise it
  /// is skipped. Ignored for the first stage.
  final Set<B2buaHuntOutcome> when;
}

/// Dial [stages] one after another until one answers: call forwarding
/// on busy or no answer, follow-me, ring-group overflow.
///
/// A stage rings only if the outcome of the last stage that rang is in
/// its [B2buaHuntStage.when]; otherwise it is skipped. So
/// `[devices, busyTarget when {busy}, noAnswerTarget when {noAnswer}]`
/// sends each outcome to its own target. When no stage is left, the A-leg
/// gets the last rung stage's result: [B2bua.noAnswerStatus] if it timed
/// out, else its best failure. A 6xx ends the hunt.
@immutable
final class B2buaHunt extends B2buaRouteResult {
  B2buaHunt({required List<B2buaHuntStage> stages, this.ringTimeout})
    : stages = List<B2buaHuntStage>.unmodifiable(stages) {
    if (this.stages.isEmpty) {
      throw ArgumentError.value(stages, 'stages', 'must not be empty');
    }
  }

  final List<B2buaHuntStage> stages;

  /// Optional limit on the whole hunt.
  final Duration? ringTimeout;
}

/// Route resolver: maps an inbound A-leg INVITE to what the B2BUA
/// should do with it.
typedef B2buaRouteFn =
    FutureOr<B2buaRouteResult?> Function(InboundSipMessage inbound);

/// See [B2bua.callEvents].
sealed class B2buaCallEvent {
  const B2buaCallEvent(this.aCallId);

  /// Call-ID of the caller's (A-leg) INVITE.
  final String aCallId;
}

/// A B-leg answered and the call is bridged.
final class B2buaCallAnswered extends B2buaCallEvent {
  const B2buaCallAnswered(super.aCallId, {this.target});

  /// The target that answered (one of a fork's or hunt's targets).
  final B2buaRoute? target;

  @override
  String toString() => 'B2buaCallAnswered($aCallId)';
}

enum B2buaEndReason {
  /// The INVITE got a final non-2xx response: a [B2buaReject], no route,
  /// or every B-leg failed. See [B2buaCallEnded.statusCode].
  rejected,

  /// The caller CANCELled, or [B2bua.cancelPending] was called.
  cancelled,

  /// A ring timeout expired.
  noAnswer,

  /// The answered call was hung up from the A side.
  callerHangup,

  /// The answered call was hung up from the B side.
  calleeHangup,

  /// The answered call was ended locally with [B2bua.hangup].
  terminated,
}

final class B2buaCallEnded extends B2buaCallEvent {
  const B2buaCallEnded(super.aCallId, {required this.reason, this.statusCode});

  final B2buaEndReason reason;

  /// Final status sent to the A-leg for calls that were never answered.
  final int? statusCode;

  @override
  String toString() =>
      'B2buaCallEnded($aCallId, ${reason.name}'
      '${statusCode == null ? '' : ', $statusCode'})';
}

/// Which side of a B2BUA dialog a body belongs to.
enum B2buaBodyPhase {
  /// Initial INVITE body being forwarded from leg-A to leg-B.
  aOfferToB,

  /// B-leg's 2xx INVITE response body, being returned to leg-A.
  bAnswerToA,

  /// An in-dialog body sent by leg-A toward leg-B: A's re-INVITE /
  /// UPDATE offer, or A's 2xx answer to a re-INVITE / UPDATE from B.
  aReinviteToB,

  /// An in-dialog body sent by leg-B toward leg-A: B's re-INVITE /
  /// UPDATE offer, or B's 2xx answer to a re-INVITE / UPDATE from A.
  bReinviteToA,
}

/// Caller-supplied rewriter for B2BUA bodies. Invoked just before a
/// body is placed on an outbound request or response. Return [body]
/// unchanged to skip rewriting (e.g. for non-SDP content types).
typedef B2buaBodyRewriter =
    Future<Uint8List> Function(
      Uint8List body,
      String contentType,
      String aCallId,
      B2buaBodyPhase phase,
    );

/// Minimal back-to-back user agent.
///
/// Wires a full UAS + UAC pair on the A-side (transport ingress for
/// the caller) and a full UAS + UAC pair on the B-side (egress
/// toward the callee, plus ingress for callee-initiated in-dialog
/// requests). Both sides share their dialog store across their
/// runners so dialog lookups work end-to-end.
///
/// Bridging implemented:
///   * A-leg INVITE → [routeInvite] → 100 Trying on A-leg → fresh
///     INVITE on the B-leg.
///   * B-leg provisional (>100, <200) → mirrored status/reason on A.
///   * B-leg 2xx → end-to-end ACK on the B-leg, then 200 OK on the
///     A-leg with the B-leg's response body and Content-Type.
///   * B-leg non-2xx final → status/reason mirrored on the A-leg.
///   * A-leg CANCEL (before INVITE is answered) → CANCEL on the
///     B-leg; resulting 487 is mirrored as the INVITE's final
///     response.
///   * A-leg BYE → BYE on the B-leg; response mirrored back.
///   * B-leg BYE (callee hangs up first) → BYE on the A-leg; response
///     mirrored back.
///   * A-leg re-INVITE / UPDATE → mirrored on the B-leg (body and
///     Content-Type forwarded verbatim); B-leg final response
///     mirrored back. On a 2xx re-INVITE the B-leg end-to-end ACK
///     is sent automatically.
///   * B-leg re-INVITE / UPDATE (callee-initiated session refresh)
///     → mirrored on the A-leg with the same rules.
///   * No route → 404 on the A-leg; setup / transport failure → 500.
///   * [B2buaReject] → the given final status and headers on the
///     A-leg (e.g. a 407 digest challenge), no B-leg.
///   * [B2buaFork] → several B-legs, rung in parallel or in sequence.
///   * Ring timeouts ([ringTimeout], [B2buaRoute.ringTimeout],
///     [B2buaFork.ringTimeout]) CANCEL unanswered B-legs; the A-leg
///     gets [noAnswerStatus]. [cancelPending] does the same on demand
///     and answers the A-leg with 487.
///
/// Out of scope (follow-up phase): callee-initiated CANCEL bridging
/// before INVITE is answered (in practice the B-leg INVITE absorbs
/// the cancel via its 487 final, which is already mirrored),
/// target-refresh from response Contact, OPTIONS keep-alive.
final class B2bua {
  B2bua({
    required this.aTransport,
    required this.bTransport,
    required this.aLocalContact,
    required this.bLocalContact,
    required this.routeInvite,
    DialogStore? aDialogStore,
    DialogStore? bDialogStore,
    Scheduler scheduler = const SystemScheduler(),
    SipTimers timers = const SipTimers(),
    this.b2buaFrom,
    this.onError,
    this.bodyRewriter,
    this.ringTimeout,
    this.noAnswerStatus = 480,
    this.noAnswerReason = 'Temporarily Unavailable',
  }) : _aDialogStore = aDialogStore ?? InMemoryDialogStore(),
       _bDialogStore = bDialogStore ?? InMemoryDialogStore(),
       _scheduler = scheduler,
       _timers = timers {
    final SipTransport aIngress;
    final SipTransport bIngress;
    if (identical(aTransport, bTransport)) {
      final demux = SipTransportDemux<_Leg>(
        inner: aTransport,
        router: _routeSharedTransport,
        onError: onError,
      );
      _demux = demux;
      aIngress = demux.lane(_Leg.a);
      bIngress = demux.lane(_Leg.b);
    } else {
      aIngress = aTransport;
      bIngress = bTransport;
    }
    aUac = TransactionalUacRunner(
      transport: aIngress,
      localContact: aLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _aDialogStore,
      onError: onError,
    );
    bUac = TransactionalUacRunner(
      transport: bIngress,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _bDialogStore,
      onError: onError,
    );
    aUas = TransactionalUasRunner(
      transport: aIngress,
      dialogStore: _aDialogStore,
      localContact: aLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      onInvite: _onAInvite,
      onInDialogRequest: _onALegInDialog,
      onNonDialogRequest: _onALegNonDialog,
      onError: onError,
    );
    bUas = TransactionalUasRunner(
      transport: bIngress,
      dialogStore: _bDialogStore,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      onInDialogRequest: _onBLegInDialog,
      onError: onError,
    );
  }

  final SipTransport aTransport;

  /// Transport for the B-leg. Pass the same instance as [aTransport]
  /// to run both legs on one socket (NAT-friendly: phones see a
  /// single PBX address). Requests are then split per dialog: the
  /// B side gets requests for its own dialogs, the A side gets
  /// everything else.
  final SipTransport bTransport;
  final NameAddr aLocalContact;
  final NameAddr bLocalContact;
  final B2buaRouteFn routeInvite;
  final NameAddr? b2buaFrom;
  final void Function(Object error, StackTrace stack)? onError;
  final B2buaBodyRewriter? bodyRewriter;

  /// Default no-answer timeout for each A-leg INVITE. `null` means
  /// ring until the callee or the transaction layer gives up.
  final Duration? ringTimeout;

  /// Final response sent to the A-leg when a ring timeout expires.
  final int noAnswerStatus;
  final String noAnswerReason;

  final DialogStore _aDialogStore;
  final DialogStore _bDialogStore;
  final Scheduler _scheduler;
  final SipTimers _timers;

  late final TransactionalUasRunner aUas;
  late final TransactionalUasRunner bUas;
  late final TransactionalUacRunner aUac;
  late final TransactionalUacRunner bUac;

  /// Back-compat alias for `aUas` (was the only UAS pre-Phase 22).
  TransactionalUasRunner get uas => aUas;

  /// Back-compat alias for `bUac` (was the only UAC pre-Phase 22).
  TransactionalUacRunner get uac => bUac;

  // In-progress A-leg INVITEs, keyed by A-leg Call-ID. Lets CANCEL
  // on the A-leg (or [cancelPending]) reach every B-leg attempt.
  final Map<String, _PendingInvite> _pendingByACallId = {};

  // Confirmed bridges, keyed by both A-side and B-side DialogId.
  // Lets a mid-dialog BYE from either leg find its peer.
  final Map<DialogId, _BridgedCall> _confirmedByADialogId = {};
  final Map<DialogId, _BridgedCall> _confirmedByBDialogId = {};

  var _started = false;
  var _stopped = false;

  // Shared-transport mode only (aTransport identical to bTransport).
  SipTransportDemux<_Leg>? _demux;

  // Top-Via branches of requests already routed to the B side, so
  // retransmissions keep reaching the B-side server transaction after
  // the dialog itself is gone (e.g. a repeated BYE).
  final Set<String> _bSideBranches = <String>{};
  static const _maxRememberedBranches = 4096;

  Future<void> start() async {
    if (_started) throw StateError('B2bua already started');
    if (_stopped) throw StateError('B2bua already stopped');
    _started = true;
    _demux?.start();
    aUac.start();
    bUac.start();
    await aUas.start();
    await bUas.start();
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await aUas.stop();
    await bUas.stop();
    await aUac.stop();
    await bUac.stop();
    await _demux?.stop();
    await _callEvents.close();
  }

  final StreamController<B2buaCallEvent> _callEvents =
      StreamController<B2buaCallEvent>.broadcast(sync: true);

  /// Lifecycle of every A-leg INVITE: [B2buaCallAnswered] when a B-leg
  /// answers, then [B2buaCallEnded] when either side hangs up. An INVITE
  /// that is never answered (rejected by the route callback, failed,
  /// cancelled or timed out) produces only [B2buaCallEnded]. Events are
  /// delivered synchronously, keyed by the A-leg Call-ID.
  Stream<B2buaCallEvent> get callEvents => _callEvents.stream;

  void _emitCallEvent(B2buaCallEvent event) {
    if (!_callEvents.isClosed) _callEvents.add(event);
  }

  Iterable<_Leg> _routeSharedTransport(InboundSipMessage inbound) {
    final msg = inbound.message;
    if (msg is! SipRequest) return _Leg.values;
    final vias = msg.parseVias();
    final branch = vias.isEmpty ? null : vias.first.branch;
    if (branch != null && _bSideBranches.contains(branch)) {
      return const [_Leg.b];
    }
    if (_isBDialogRequest(msg)) {
      if (branch != null) {
        _bSideBranches.add(branch);
        if (_bSideBranches.length > _maxRememberedBranches) {
          _bSideBranches.remove(_bSideBranches.first);
        }
      }
      return const [_Leg.b];
    }
    return const [_Leg.a];
  }

  bool _isBDialogRequest(SipRequest req) {
    try {
      final callId = req.callId;
      final toTag = req.parseTo().tag;
      final fromTag = req.parseFrom().tag;
      if (callId == null || toTag == null || fromTag == null) return false;
      final id = DialogId(callId: callId, localTag: toTag, remoteTag: fromTag);
      return _bDialogStore.get(id) != null;
    } on SipParseError {
      return false;
    }
  }

  /// A-leg Call-IDs whose INVITE is still being routed or ringing.
  Iterable<String> get pendingCallIds => _pendingByACallId.keys;

  /// CANCEL every B-leg attempt for the unanswered A-leg INVITE with
  /// [aCallId]. The A-leg then gets `487 Request Terminated`. Returns
  /// `false` when no such INVITE is pending.
  Future<bool> cancelPending(String aCallId) async {
    final pending = _pendingByACallId[aCallId];
    if (pending == null) return false;
    pending.cancelled = true;
    await pending.cancelAll(onError);
    return true;
  }

  /// A-leg Call-IDs of answered (bridged) calls.
  Iterable<String> get activeCallIds =>
      _confirmedByADialogId.values.map((b) => b.aDialog.callId);

  /// Ends the answered call with [aCallId]: sends BYE on both legs and
  /// emits [B2buaCallEnded] with [B2buaEndReason.terminated]. Returns
  /// `false` when no such call is bridged.
  Future<bool> hangup(String aCallId) async {
    final aId = _confirmedByADialogId.entries
        .where((e) => e.value.aDialog.callId == aCallId)
        .map((e) => e.key)
        .firstOrNull;
    final bridge = aId == null ? null : _takeBridgeByADialog(aId);
    if (bridge == null) return false;
    _emitCallEvent(B2buaCallEnded(aCallId, reason: B2buaEndReason.terminated));
    Future<void> bye({
      required SipTransport transport,
      required TransactionManager manager,
      required Dialog dialog,
      required NameAddr localContact,
      required Endpoint destination,
      required DialogStore store,
    }) async {
      try {
        await _sendInDialogNonInvite(
          transport: transport,
          manager: manager,
          dialog: dialog,
          localContact: localContact,
          destination: destination,
          method: 'BYE',
        );
      } catch (e, st) {
        onError?.call(e, st);
      }
      dialog.terminate();
      store.remove(dialog.id);
    }

    await Future.wait([
      bye(
        transport: aTransport,
        manager: aUas.manager,
        dialog: bridge.aDialog,
        localContact: aLocalContact,
        destination: bridge.aDestination,
        store: _aDialogStore,
      ),
      bye(
        transport: bTransport,
        manager: bUac.manager,
        dialog: bridge.bDialog,
        localContact: bLocalContact,
        destination: bridge.bDestination,
        store: _bDialogStore,
      ),
    ]);
    return true;
  }

  // ---------------- A-leg INVITE handler ----------------

  Future<UasReply> _onAInvite(
    InboundSipMessage inbound,
    UasInviteContext ctx,
  ) async {
    final aCallId = (inbound.message as SipRequest).callId!;
    // Registered before routing so a CANCEL that races the route
    // lookup is not answered with 481.
    final pending = _PendingInvite();
    _pendingByACallId[aCallId] = pending;
    final reply = await _routeAInvite(inbound, ctx, pending);
    if (reply is UasStatusReply && reply.isFinal && !reply.isSuccess) {
      _emitCallEvent(
        B2buaCallEnded(
          aCallId,
          reason: pending.cancelled
              ? B2buaEndReason.cancelled
              : pending.timedOut
              ? B2buaEndReason.noAnswer
              : B2buaEndReason.rejected,
          statusCode: reply.code,
        ),
      );
    }
    return reply;
  }

  Future<UasReply> _routeAInvite(
    InboundSipMessage inbound,
    UasInviteContext ctx,
    _PendingInvite pending,
  ) async {
    final inviteReq = inbound.message as SipRequest;
    final aCallId = inviteReq.callId!;
    ScheduledTask? noAnswerTimer;
    try {
      final B2buaRouteResult? decision;
      try {
        decision = await routeInvite(inbound);
      } catch (e, st) {
        onError?.call(e, st);
        return UasReply.status(500, 'Server Internal Error');
      }
      if (pending.cancelled) {
        return UasReply.status(487, 'Request Terminated');
      }

      final List<B2buaHuntStage> stages;
      final Duration? overallTimeout;
      final bool isFork;
      switch (decision) {
        case null:
          return UasReply.status(404, 'Not Found');
        case B2buaReject(
          :final statusCode,
          :final reasonPhrase,
          :final extraHeaders,
        ):
          return UasReply.status(
            statusCode,
            reasonPhrase,
            extraHeaders: extraHeaders,
          );
        case B2buaRoute():
          stages = [
            B2buaHuntStage(targets: [decision], mode: B2buaForkMode.sequential),
          ];
          overallTimeout = decision.ringTimeout ?? ringTimeout;
          isFork = false;
        case B2buaFork():
          stages = [
            B2buaHuntStage(targets: decision.targets, mode: decision.mode),
          ];
          overallTimeout = decision.ringTimeout ?? ringTimeout;
          isFork = true;
        case B2buaHunt():
          stages = decision.stages;
          overallTimeout = decision.ringTimeout;
          isFork = true;
      }

      try {
        await ctx.sendProvisional(UasReply.trying());
      } catch (e, st) {
        onError?.call(e, st);
      }

      final contentType = inviteReq.firstHeader('content-type')?.value().trim();
      final job = _InviteJob(
        ctx: ctx,
        pending: pending,
        aCallId: aCallId,
        aDestination: inbound.source,
        body: await _maybeRewrite(
          inviteReq.bodyBytes(),
          contentType,
          aCallId,
          B2buaBodyPhase.aOfferToB,
        ),
        contentType: contentType,
        isFork: isFork,
      );

      if (overallTimeout != null) {
        noAnswerTimer = _scheduler.schedule(overallTimeout, () {
          pending.timedOut = true;
          unawaited(pending.cancelAll(onError));
        });
      }

      return await _hunt(job, stages, staged: decision is B2buaHunt);
    } finally {
      noAnswerTimer?.cancel();
      _pendingByACallId.remove(aCallId);
    }
  }

  /// Send one B-leg INVITE and wire provisional mirroring and the
  /// per-target ring timeout. Returns `null` if the INVITE could not
  /// be sent.
  Future<UacInviteHandle?> _startLeg(_InviteJob job, B2buaRoute target) async {
    final outReq = OutboundRequest(
      method: 'INVITE',
      requestUri: target.requestUri,
      from: target.from ?? b2buaFrom ?? _defaultFrom,
      to: target.to,
      body: job.body,
      contentType: job.contentType,
    );
    final UacInviteHandle handle;
    try {
      handle = await bUac.invite(outReq, target.destination);
    } catch (e, st) {
      onError?.call(e, st);
      return null;
    }
    job.pending.handles.add(handle);
    job.stageHandles.add(handle);
    job.targetOf[handle] = target;

    handle.responses.listen((rsp) {
      final code = rsp.statusCode;
      if (code <= 100 || code >= 200) return;
      // A ring group would otherwise relay one 180 per device.
      if (job.isFork && !job.mirroredProvisionals.add(code)) return;
      job.ctx
          .sendProvisional(UasReply.status(code, rsp.reasonPhrase))
          .catchError((Object e, StackTrace st) {
            onError?.call(e, st);
          });
    });

    final targetTimeout = target.ringTimeout;
    final targetTimer = job.isFork && targetTimeout != null
        ? _scheduler.schedule(targetTimeout, () {
            job.expired.add(handle);
            unawaited(_cancelLeg(handle));
          })
        : null;
    void cleanup() {
      targetTimer?.cancel();
      job.pending.handles.remove(handle);
    }

    unawaited(
      handle.finalResponse.then(
        (_) => cleanup(),
        onError: (Object _) => cleanup(),
      ),
    );
    return handle;
  }

  /// Rings [stages] in turn (a route or fork is a single stage). Stage
  /// ring times apply only to real hunts ([staged]).
  Future<UasReply> _hunt(
    _InviteJob job,
    List<B2buaHuntStage> stages, {
    required bool staged,
  }) async {
    var failures = <SipResponse>[];
    for (var i = 0; i < stages.length; i++) {
      final stage = stages[i];
      if (i > 0) {
        if (job.pending.stopped || failures.any((f) => f.statusCode >= 600)) {
          break;
        }
        final outcome = failures.isEmpty && job.expired.isNotEmpty
            ? B2buaHuntOutcome.noAnswer
            : failures.isNotEmpty && failures.every((f) => f.statusCode == 486)
            ? B2buaHuntOutcome.busy
            : B2buaHuntOutcome.failure;
        if (!stage.when.contains(outcome)) continue;
        failures = <SipResponse>[];
        job.expired.clear();
      }

      job.stageHandles = <UacInviteHandle>{};
      final stageHandles = job.stageHandles;
      var stageTimedOut = false;
      final stageTimeout = staged ? stage.ringTimeout ?? ringTimeout : null;
      final timer = stageTimeout == null
          ? null
          : _scheduler.schedule(stageTimeout, () {
              stageTimedOut = true;
              for (final h in stageHandles.toList()) {
                job.expired.add(h);
                unawaited(_cancelLeg(h));
              }
            });
      final _StageResult result;
      try {
        result = switch (stage.mode) {
          B2buaForkMode.parallel => await _ringParallel(job, stage.targets),
          B2buaForkMode.sequential => await _ringSequential(
            job,
            stage.targets,
            stop: () => stageTimedOut,
          ),
        };
      } finally {
        timer?.cancel();
      }
      final reply = result.reply;
      if (reply != null) return reply;
      failures = result.failures;
    }
    return _failureReply(job, failures);
  }

  Future<_StageResult> _ringSequential(
    _InviteJob job,
    List<B2buaRoute> targets, {
    required bool Function() stop,
  }) async {
    final failures = <SipResponse>[];
    for (final target in targets) {
      if (job.pending.stopped || stop()) break;
      final handle = await _startLeg(job, target);
      if (handle == null) continue;
      if (job.pending.stopped || stop()) {
        job.expired.add(handle);
        await _cancelLeg(handle);
      }
      final SipResponse fin;
      try {
        fin = await handle.finalResponse;
      } catch (e, st) {
        onError?.call(e, st);
        continue;
      }
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        return _StageResult.answered(await _answer(job, handle, fin));
      }
      if (!job.expired.contains(handle)) failures.add(fin);
      if (code >= 600) break;
    }
    return _StageResult.failed(failures);
  }

  Future<_StageResult> _ringParallel(
    _InviteJob job,
    List<B2buaRoute> targets,
  ) async {
    final handles = <UacInviteHandle>[];
    for (final target in targets) {
      final handle = await _startLeg(job, target);
      if (handle != null) handles.add(handle);
    }
    if (handles.isEmpty) return _StageResult.failed(const []);

    final done = Completer<_StageResult>();
    final failures = <SipResponse>[];
    var outstanding = handles.length;
    var answered = false;

    Future<void> onFinal(UacInviteHandle handle, SipResponse fin) async {
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        if (answered || done.isCompleted) {
          await _releaseLoser(handle);
          return;
        }
        answered = true;
        unawaited(job.pending.cancelAll(onError));
        done.complete(_StageResult.answered(await _answer(job, handle, fin)));
        return;
      }
      if (!job.expired.contains(handle)) failures.add(fin);
      if (code >= 600 && !answered && !done.isCompleted) {
        unawaited(job.pending.cancelAll(onError));
        done.complete(
          _StageResult.answered(UasReply.status(code, fin.reasonPhrase)),
        );
      }
    }

    void settle() {
      outstanding--;
      if (outstanding == 0 && !answered && !done.isCompleted) {
        done.complete(_StageResult.failed(failures));
      }
    }

    for (final handle in handles) {
      unawaited(
        handle.finalResponse
            .then<void>((fin) => onFinal(handle, fin))
            .catchError((Object e, StackTrace st) => onError?.call(e, st))
            .whenComplete(settle),
      );
    }
    return done.future;
  }

  /// ACK the winning 2xx, record the bridge, and build the A-leg 200.
  Future<UasReply> _answer(
    _InviteJob job,
    UacInviteHandle handle,
    SipResponse fin,
  ) async {
    try {
      await handle.ack();
    } catch (e, st) {
      onError?.call(e, st);
    }
    final bDialog = handle.dialog;
    if (bDialog != null) {
      final bridge = _BridgedCall(
        aDialog: job.ctx.dialog,
        bDialog: bDialog,
        aDestination: job.aDestination,
        bDestination: handle.ctx.destination,
      );
      _confirmedByADialogId[job.ctx.dialog.id] = bridge;
      _confirmedByBDialogId[bDialog.id] = bridge;
    }
    final ct = fin.firstHeader('content-type')?.value().trim();
    final answerBody = await _maybeRewrite(
      fin.bodyBytes(),
      ct,
      job.aCallId,
      B2buaBodyPhase.bAnswerToA,
    );
    _emitCallEvent(
      B2buaCallAnswered(job.aCallId, target: job.targetOf[handle]),
    );
    return UasReply.ok(body: answerBody, contentType: ct);
  }

  /// A forked target answered after another target won: ACK its 2xx
  /// (RFC 3261 §13.2.2.4) and hang it up straight away.
  Future<void> _releaseLoser(UacInviteHandle handle) async {
    try {
      await handle.ack();
    } catch (e, st) {
      onError?.call(e, st);
    }
    final dialog = handle.dialog;
    if (dialog == null) return;
    try {
      await _sendInDialogNonInvite(
        transport: bTransport,
        manager: bUac.manager,
        dialog: dialog,
        localContact: bLocalContact,
        destination: handle.ctx.destination,
        method: 'BYE',
      );
    } catch (e, st) {
      onError?.call(e, st);
    } finally {
      dialog.terminate();
      _bDialogStore.remove(dialog.id);
    }
  }

  Future<void> _cancelLeg(UacInviteHandle handle) async {
    try {
      await handle.cancel();
    } catch (e, st) {
      onError?.call(e, st);
    }
  }

  UasReply _failureReply(_InviteJob job, List<SipResponse> failures) {
    if (job.pending.cancelled) {
      return UasReply.status(487, 'Request Terminated');
    }
    if (job.pending.timedOut || (failures.isEmpty && job.expired.isNotEmpty)) {
      return UasReply.status(noAnswerStatus, noAnswerReason);
    }
    if (failures.isEmpty) {
      return UasReply.status(500, 'Server Internal Error');
    }
    final best = _bestFailure(failures);
    return UasReply.status(best.statusCode, best.reasonPhrase);
  }

  /// RFC 3261 §16.7-style choice among final non-2xx responses: the
  /// first 6xx, otherwise the lowest status class, ties going to the
  /// earliest response.
  static SipResponse _bestFailure(List<SipResponse> failures) {
    SipResponse? best;
    for (final r in failures) {
      if (r.statusCode >= 600) return r;
      if (best == null || r.statusCode ~/ 100 < best.statusCode ~/ 100) {
        best = r;
      }
    }
    return best!;
  }

  // ---------------- A-leg in-dialog (caller → callee) ----------------

  Future<UasReply> _onALegInDialog(
    Dialog aDialog,
    InboundSipMessage inbound,
  ) async {
    final req = inbound.message as SipRequest;
    switch (req.method) {
      case 'BYE':
        return _bridgeBye(aDialog, isAtoB: true);
      case 'INVITE':
        return _bridgeReInvite(aDialog, req, isAtoB: true);
      case 'UPDATE':
        return _bridgeUpdate(aDialog, req, isAtoB: true);
      case 'REFER':
        return _bridgeRefer(aDialog, req, isAtoB: true);
      case 'NOTIFY':
        return _bridgeNotify(aDialog, req, isAtoB: true);
      default:
        return UasReply.status(405, 'Method Not Allowed');
    }
  }

  // ---------------- A-leg non-dialog (caller-initiated CANCEL) -------

  Future<UasReply> _onALegNonDialog(InboundSipMessage inbound) async {
    final req = inbound.message as SipRequest;
    if (req.method != 'CANCEL') {
      return UasReply.status(405, 'Method Not Allowed');
    }
    final callId = req.callId;
    final pending = callId == null ? null : _pendingByACallId[callId];
    if (pending == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    pending.cancelled = true;
    await pending.cancelAll(onError);
    return UasReply.ok();
  }

  // ---------------- B-leg in-dialog (callee → caller) ----------------

  Future<UasReply> _onBLegInDialog(
    Dialog bDialog,
    InboundSipMessage inbound,
  ) async {
    final req = inbound.message as SipRequest;
    switch (req.method) {
      case 'BYE':
        return _bridgeBye(bDialog, isAtoB: false);
      case 'INVITE':
        return _bridgeReInvite(bDialog, req, isAtoB: false);
      case 'UPDATE':
        return _bridgeUpdate(bDialog, req, isAtoB: false);
      case 'REFER':
        return _bridgeRefer(bDialog, req, isAtoB: false);
      case 'NOTIFY':
        return _bridgeNotify(bDialog, req, isAtoB: false);
      default:
        return UasReply.status(405, 'Method Not Allowed');
    }
  }

  // ---------------- mid-dialog bridges ----------------

  /// Run the user-supplied [bodyRewriter] when one is configured and
  /// the message has a non-empty body + content-type. The caller is
  /// expected to substitute the result back into the outbound
  /// request / response. No-op for null / empty bodies.
  Future<Uint8List> _maybeRewrite(
    Uint8List body,
    String? contentType,
    String aCallId,
    B2buaBodyPhase phase,
  ) async {
    final r = bodyRewriter;
    if (r == null || body.isEmpty || contentType == null) return body;
    try {
      return await r(body, contentType, aCallId, phase);
    } catch (e, st) {
      onError?.call(e, st);
      return body;
    }
  }

  /// Resolve the A-leg Call-ID for either leg of a bridged dialog.
  /// Used to key the rewriter on a stable id across both directions.
  String _aCallIdFor(Dialog localDialog, {required bool isAtoB}) {
    final bridge = isAtoB
        ? _confirmedByADialogId[localDialog.id]
        : _confirmedByBDialogId[localDialog.id];
    return bridge?.aDialog.callId ?? localDialog.callId;
  }

  /// Resolve the peer-leg routing for an in-dialog request that
  /// arrived on the local leg. [isAtoB] is true when the request
  /// arrived on the A-leg and the relay goes out on the B-leg.
  _PeerRoute? _resolvePeer(DialogId localId, {required bool isAtoB}) {
    final bridge = isAtoB
        ? _confirmedByADialogId[localId]
        : _confirmedByBDialogId[localId];
    if (bridge == null) return null;
    return isAtoB
        ? _PeerRoute(
            transport: bTransport,
            manager: bUac.manager,
            dialog: bridge.bDialog,
            localContact: bLocalContact,
            destination: bridge.bDestination,
            bridge: bridge,
          )
        : _PeerRoute(
            transport: aTransport,
            manager: aUas.manager,
            dialog: bridge.aDialog,
            localContact: aLocalContact,
            destination: bridge.aDestination,
            bridge: bridge,
          );
  }

  Future<UasReply> _bridgeBye(
    Dialog localDialog, {
    required bool isAtoB,
  }) async {
    final route = _resolvePeer(localDialog.id, isAtoB: isAtoB);
    if (route == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    // BYE terminates the bridge — pull both entries.
    final bridge = isAtoB
        ? _takeBridgeByADialog(localDialog.id)
        : _takeBridgeByBDialog(localDialog.id);
    if (bridge != null) {
      _emitCallEvent(
        B2buaCallEnded(
          bridge.aDialog.callId,
          reason: isAtoB
              ? B2buaEndReason.callerHangup
              : B2buaEndReason.calleeHangup,
        ),
      );
    }
    try {
      final fin = await _sendInDialogNonInvite(
        transport: route.transport,
        manager: route.manager,
        dialog: route.dialog,
        localContact: route.localContact,
        destination: route.destination,
        method: 'BYE',
      );
      if (fin.statusCode >= 200 && fin.statusCode < 300) {
        route.dialog.terminate();
        (isAtoB ? _bDialogStore : _aDialogStore).remove(route.dialog.id);
      }
      return UasReply.status(fin.statusCode, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  /// Phases for an in-dialog offer from A (or B) and the peer's answer:
  /// each phase names the leg that sent the body.
  static (B2buaBodyPhase, B2buaBodyPhase) _inDialogPhases(bool isAtoB) => isAtoB
      ? (B2buaBodyPhase.aReinviteToB, B2buaBodyPhase.bReinviteToA)
      : (B2buaBodyPhase.bReinviteToA, B2buaBodyPhase.aReinviteToB);

  Future<UasReply> _bridgeUpdate(
    Dialog localDialog,
    SipRequest req, {
    required bool isAtoB,
  }) async {
    final route = _resolvePeer(localDialog.id, isAtoB: isAtoB);
    if (route == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final body = req.bodyBytes();
    final contentType = req.firstHeader('content-type')?.value().trim();
    final (phase, answerPhase) = _inDialogPhases(isAtoB);
    final aCallId = _aCallIdFor(localDialog, isAtoB: isAtoB);
    final rewrittenBody = await _maybeRewrite(
      body,
      contentType,
      aCallId,
      phase,
    );
    try {
      final fin = await _sendInDialogNonInvite(
        transport: route.transport,
        manager: route.manager,
        dialog: route.dialog,
        localContact: route.localContact,
        destination: route.destination,
        method: 'UPDATE',
        body: rewrittenBody,
        contentType: contentType,
      );
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        _refreshTargetFromResponse(route.dialog, fin);
        final respCt = fin.firstHeader('content-type')?.value().trim();
        final respBody = await _maybeRewrite(
          fin.bodyBytes(),
          respCt,
          aCallId,
          answerPhase,
        );
        return UasReply.ok(body: respBody, contentType: respCt);
      }
      return UasReply.status(code, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  Future<UasReply> _bridgeReInvite(
    Dialog localDialog,
    SipRequest req, {
    required bool isAtoB,
  }) async {
    final route = _resolvePeer(localDialog.id, isAtoB: isAtoB);
    if (route == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final body = req.bodyBytes();
    final contentType = req.firstHeader('content-type')?.value().trim();
    final (phase, answerPhase) = _inDialogPhases(isAtoB);
    final aCallId = _aCallIdFor(localDialog, isAtoB: isAtoB);
    final rewrittenBody = await _maybeRewrite(
      body,
      contentType,
      aCallId,
      phase,
    );
    try {
      final relayed = await _sendInviteOnDialog(
        transport: route.transport,
        manager: route.manager,
        dialog: route.dialog,
        localContact: route.localContact,
        destination: route.destination,
        body: rewrittenBody,
        contentType: contentType,
      );
      final fin = relayed.fin;
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        _refreshTargetFromResponse(route.dialog, fin);
        // End-to-end ACK on the peer leg (RFC 3261 §13.2.2.4).
        try {
          await _sendDialogAck(
            transport: route.transport,
            dialog: route.dialog,
            cseq: relayed.cseq,
            destination: route.destination,
          );
        } catch (e, st) {
          onError?.call(e, st);
        }
        return UasReply.ok(
          body: await _maybeRewrite(
            fin.bodyBytes(),
            fin.firstHeader('content-type')?.value().trim(),
            aCallId,
            answerPhase,
          ),
          contentType: fin.firstHeader('content-type')?.value().trim(),
        );
      }
      return UasReply.status(code, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  /// Bridge a mid-dialog REFER (RFC 3515). The Refer-To and
  /// (optional) Referred-By headers are forwarded verbatim, along
  /// with any body and Content-Type. NOTIFY-based implicit
  /// subscription is intentionally not relayed by this slice; the
  /// referring leg is expected to drive its own NOTIFYs end-to-end
  /// once the referred party answers.
  Future<UasReply> _bridgeRefer(
    Dialog localDialog,
    SipRequest req, {
    required bool isAtoB,
  }) async {
    final route = _resolvePeer(localDialog.id, isAtoB: isAtoB);
    if (route == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final referTo = req.firstHeader('refer-to')?.value();
    if (referTo == null || referTo.isEmpty) {
      return UasReply.status(400, 'Missing Refer-To');
    }
    final extra = <MapEntry<String, String>>[MapEntry('Refer-To', referTo)];
    final referredBy = req.firstHeader('referred-by')?.value();
    if (referredBy != null) {
      extra.add(MapEntry('Referred-By', referredBy));
    }
    try {
      final fin = await _sendInDialogNonInvite(
        transport: route.transport,
        manager: route.manager,
        dialog: route.dialog,
        localContact: route.localContact,
        destination: route.destination,
        method: 'REFER',
        body: req.bodyBytes(),
        contentType: req.firstHeader('content-type')?.value().trim(),
        extraHeaders: extra,
      );
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        return UasReply.status(code, fin.reasonPhrase);
      }
      return UasReply.status(code, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  /// Bridge a mid-dialog NOTIFY (RFC 6665 §8.1.2 / RFC 3515 §2.4.4).
  /// The implicit subscription that REFER creates rides the same
  /// dialog, so the NOTIFY arrives in-dialog on whichever leg is
  /// acting as notifier. We forward `Event`, `Subscription-State`
  /// and (when present) `Subscription-Expires`, plus body and
  /// Content-Type (typically `message/sipfrag`), to the peer leg.
  /// Missing `Event` or `Subscription-State` is rejected locally.
  Future<UasReply> _bridgeNotify(
    Dialog localDialog,
    SipRequest req, {
    required bool isAtoB,
  }) async {
    final route = _resolvePeer(localDialog.id, isAtoB: isAtoB);
    if (route == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final event = req.firstHeader('event')?.value();
    if (event == null || event.isEmpty) {
      return UasReply.status(400, 'Missing Event');
    }
    final subState = req.firstHeader('subscription-state')?.value();
    if (subState == null || subState.isEmpty) {
      return UasReply.status(400, 'Missing Subscription-State');
    }
    final extra = <MapEntry<String, String>>[
      MapEntry('Event', event),
      MapEntry('Subscription-State', subState),
    ];
    final subExpires = req.firstHeader('subscription-expires')?.value();
    if (subExpires != null) {
      extra.add(MapEntry('Subscription-Expires', subExpires));
    }
    try {
      final fin = await _sendInDialogNonInvite(
        transport: route.transport,
        manager: route.manager,
        dialog: route.dialog,
        localContact: route.localContact,
        destination: route.destination,
        method: 'NOTIFY',
        body: req.bodyBytes(),
        contentType: req.firstHeader('content-type')?.value().trim(),
        extraHeaders: extra,
      );
      return UasReply.status(fin.statusCode, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  _BridgedCall? _takeBridgeByADialog(DialogId aId) {
    final bridge = _confirmedByADialogId.remove(aId);
    if (bridge != null) _confirmedByBDialogId.remove(bridge.bDialog.id);
    return bridge;
  }

  _BridgedCall? _takeBridgeByBDialog(DialogId bId) {
    final bridge = _confirmedByBDialogId.remove(bId);
    if (bridge != null) _confirmedByADialogId.remove(bridge.aDialog.id);
    return bridge;
  }

  // ---------------- in-dialog request senders ----------------

  ViaHeader _freshVia(SipTransport transport) {
    final sentBy = transport.localEndpoint;
    return ViaHeader(
      protocolName: 'SIP',
      protocolVersion: '2.0',
      transport: sentBy.protocol.token,
      host: sentBy.address.address,
      port: sentBy.port,
      params: SipParams.fromEntries(<MapEntry<String, String?>>[
        MapEntry('branch', '$_magicCookie${_freshBranchToken()}'),
      ]),
    );
  }

  Future<SipResponse> _sendInDialogNonInvite({
    required SipTransport transport,
    required TransactionManager manager,
    required Dialog dialog,
    required NameAddr localContact,
    required Endpoint destination,
    required String method,
    List<int> body = const [],
    String? contentType,
    List<MapEntry<String, String>> extraHeaders = const [],
  }) async {
    final bytes = dialog.buildRequest(
      method: method,
      via: _freshVia(transport),
      contact: localContact,
      body: body,
      contentType: contentType,
      extraHeaders: extraHeaders,
    );
    final parsed = _parser.parse(bytes) as SipRequest;
    final completer = Completer<SipResponse>();
    final tx = manager.createNonInviteClient(
      request: parsed,
      requestBytes: Uint8List.fromList(bytes),
      destination: destination,
    );
    final sub = tx.events.listen((evt) {
      if (completer.isCompleted) return;
      switch (evt) {
        case FinalResponseEvent(:final response):
          completer.complete(response);
        case TransactionTimeoutEvent():
          completer.completeError(StateError('$method timed out (Timer F)'));
        case TransportFailureEvent(:final error):
          completer.completeError(error);
        default:
          break;
      }
    });
    try {
      tx.start();
      return await completer.future;
    } finally {
      await sub.cancel();
    }
  }

  Future<({SipResponse fin, int cseq})> _sendInviteOnDialog({
    required SipTransport transport,
    required TransactionManager manager,
    required Dialog dialog,
    required NameAddr localContact,
    required Endpoint destination,
    List<int> body = const [],
    String? contentType,
  }) async {
    final bytes = dialog.buildRequest(
      method: 'INVITE',
      via: _freshVia(transport),
      contact: localContact,
      body: body,
      contentType: contentType,
    );
    final inviteCseq = dialog.localSeq;
    final parsed = _parser.parse(bytes) as SipRequest;
    final completer = Completer<SipResponse>();
    final tx = manager.createInviteClient(
      request: parsed,
      requestBytes: Uint8List.fromList(bytes),
      destination: destination,
    );
    final sub = tx.events.listen((evt) {
      if (completer.isCompleted) return;
      switch (evt) {
        case FinalResponseEvent(:final response):
          completer.complete(response);
        case TransactionTimeoutEvent():
          completer.completeError(StateError('re-INVITE timed out (Timer B)'));
        case TransportFailureEvent(:final error):
          completer.completeError(error);
        default:
          break;
      }
    });
    try {
      tx.start();
      final fin = await completer.future;
      return (fin: fin, cseq: inviteCseq);
    } finally {
      await sub.cancel();
    }
  }

  // Target-refresh on the peer (UAC-side) dialog from a 2xx response
  // to a re-INVITE or UPDATE, per RFC 3261 §12.2.1.2.
  void _refreshTargetFromResponse(Dialog dialog, SipResponse fin) {
    try {
      final contacts = fin.parseContacts();
      if (contacts.isNotEmpty) {
        dialog.updateRemoteTarget(contacts.first);
      }
    } catch (_) {
      // Malformed Contact: keep the existing remote target.
    }
  }

  Future<void> _sendDialogAck({
    required SipTransport transport,
    required Dialog dialog,
    required int cseq,
    required Endpoint destination,
  }) async {
    final bytes = dialog.buildRequest(
      method: 'ACK',
      via: _freshVia(transport),
      cseqOverride: cseq,
    );
    await transport.send(bytes, destination);
  }

  static final Random _random = Random.secure();

  /// RFC 3261 §8.1.1.7: branches must be unique across space and time.
  static String _freshBranchToken() {
    const alphabet = '0123456789abcdefghijklmnopqrstuvwxyz';
    return String.fromCharCodes([
      for (var i = 0; i < 16; i++)
        alphabet.codeUnitAt(_random.nextInt(alphabet.length)),
    ]);
  }

  static final NameAddr _defaultFrom = NameAddr.parse('<sip:b2bua@localhost>');
}

@immutable
final class _BridgedCall {
  const _BridgedCall({
    required this.aDialog,
    required this.bDialog,
    required this.aDestination,
    required this.bDestination,
  });

  final Dialog aDialog;
  final Dialog bDialog;
  final Endpoint aDestination;
  final Endpoint bDestination;
}

@immutable
final class _PeerRoute {
  const _PeerRoute({
    required this.transport,
    required this.manager,
    required this.dialog,
    required this.localContact,
    required this.destination,
    required this.bridge,
  });

  final SipTransport transport;
  final TransactionManager manager;
  final Dialog dialog;
  final NameAddr localContact;
  final Endpoint destination;
  final _BridgedCall bridge;
}

/// B-leg attempts for one unanswered A-leg INVITE.
final class _PendingInvite {
  final Set<UacInviteHandle> handles = <UacInviteHandle>{};

  /// The caller CANCELled, or [B2bua.cancelPending] was called.
  var cancelled = false;

  /// The overall ring timeout expired.
  var timedOut = false;

  bool get stopped => cancelled || timedOut;

  Future<void> cancelAll(void Function(Object, StackTrace)? onError) async {
    for (final handle in handles.toList()) {
      try {
        await handle.cancel();
      } catch (e, st) {
        onError?.call(e, st);
      }
    }
  }
}

/// Per-INVITE state shared by the sequential and parallel ringers.
final class _InviteJob {
  _InviteJob({
    required this.ctx,
    required this.pending,
    required this.aCallId,
    required this.aDestination,
    required this.body,
    required this.contentType,
    required this.isFork,
  });

  final UasInviteContext ctx;
  final _PendingInvite pending;
  final String aCallId;
  final Endpoint aDestination;
  final Uint8List body;
  final String? contentType;
  final bool isFork;

  /// Provisional codes already relayed to the A-leg (forks only).
  final Set<int> mirroredProvisionals = <int>{};

  /// Targets cancelled by their own or their stage's ring timeout. Their
  /// 487 is not a real failure, so it never becomes the A-leg's final
  /// response.
  final Set<UacInviteHandle> expired = <UacInviteHandle>{};

  /// Legs started by the current hunt stage.
  Set<UacInviteHandle> stageHandles = <UacInviteHandle>{};

  /// Which route each leg dials, for [B2buaCallAnswered.target].
  final Map<UacInviteHandle, B2buaRoute> targetOf = {};
}

/// A stage either produced the A-leg's final reply (an answer, or a 6xx
/// that ends the hunt) or failed with these responses.
final class _StageResult {
  _StageResult.answered(UasReply this.reply) : failures = const [];
  _StageResult.failed(this.failures) : reply = null;

  final UasReply? reply;
  final List<SipResponse> failures;
}

enum _Leg { a, b }
