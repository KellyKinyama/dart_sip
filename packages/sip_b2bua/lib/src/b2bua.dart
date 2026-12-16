import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:sip_uas/sip_uas.dart';

import 'sdp_answer.dart';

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
    this.headers = const <MapEntry<String, String>>[],
    this.contact,
  });

  /// The B2BUA's Contact on this B leg (its INVITE and dialog), instead
  /// of [B2bua.contactFor]'s: e.g. a host name that tells the callee
  /// which of several customers the call is for.
  final NameAddr? contact;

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

  /// Extra headers for the B-leg INVITE, e.g. `P-Asserted-Identity` and
  /// `Privacy` (RFC 3325). Nothing from the A-leg INVITE is copied, so a
  /// caller's own identity headers never reach the callee unchecked.
  final List<MapEntry<String, String>> headers;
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

/// Call pickup: answer the ringing (unanswered) call [aCallId] with the
/// party of this INVITE. The call's B-leg targets are CANCELled. Each
/// side's offer becomes the other's answer ([sdpAnswerFromOffer]); the
/// picker gets 488 when they share no codec. 481 when [aCallId] is not
/// ringing.
@immutable
final class B2buaPickup extends B2buaRouteResult {
  const B2buaPickup(this.aCallId);
  final String aCallId;
}

/// Park retrieve: connect the party of this INVITE to the parked call
/// [aCallId] in place of whoever parked it. 481 when it isn't parked.
@immutable
final class B2buaRetrieve extends B2buaRouteResult {
  const B2buaRetrieve(this.aCallId);
  final String aCallId;
}

/// From [B2bua.onRefer]: park the transferee. It is put on hold
/// (`a=inactive`) with nobody on the other side until [B2buaRetrieve]
/// or [B2bua.ringBack] connects someone, and the transferor is released.
@immutable
final class B2buaPark extends B2buaRouteResult {
  const B2buaPark();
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
  const B2buaCallAnswered(super.aCallId, {this.target, this.pickupCallId});

  /// The target that answered (one of a fork's or hunt's targets).
  final B2buaRoute? target;

  /// The INVITE that picked the call up ([B2buaPickup]) instead.
  final String? pickupCallId;

  @override
  String toString() =>
      'B2buaCallAnswered($aCallId'
      '${pickupCallId == null ? '' : ', picked up by $pickupCallId'})';
}

/// A call started with [B2bua.originate]: its first party answered and
/// the second is being dialled. [B2buaCallAnswered] follows when the
/// second answers; [B2buaCallEnded] if it doesn't.
final class B2buaOriginatorAnswered extends B2buaCallEvent {
  const B2buaOriginatorAnswered(super.aCallId, {this.target});

  /// The route of the first party's device that answered.
  final B2buaRoute? target;

  @override
  String toString() => 'B2buaOriginatorAnswered($aCallId)';
}

/// A call started by [B2bua.originate]: [aCallId] identifies it in
/// [B2bua.callEvents], [B2bua.hangup] and [B2bua.cancelPending] from the
/// start.
final class B2buaOrigination {
  B2buaOrigination._(this.aCallId);

  /// The Call-ID of the first party's leg(s), which is the call's.
  final String aCallId;
  final Completer<bool> _done = Completer<bool>();

  /// Completes `true` once both parties are connected, `false` when the
  /// call failed, was cancelled or timed out first.
  Future<bool> get connected => _done.future;
}

/// An answered call's party was parked ([B2buaPark]): it is on hold
/// with nobody on the other side.
final class B2buaCallParked extends B2buaCallEvent {
  const B2buaCallParked(super.aCallId, {required this.callerParked});

  /// The caller's side is parked (the callee's side parked it).
  final bool callerParked;

  @override
  String toString() =>
      'B2buaCallParked($aCallId, ${callerParked ? 'caller' : 'callee'})';
}

/// A party of an answered call was replaced by a transfer: the call
/// keeps its A-leg Call-ID, and [target] (blind transfer) or the other
/// call's party (attended) is now connected.
final class B2buaCallTransferred extends B2buaCallEvent {
  const B2buaCallTransferred(
    super.aCallId, {
    required this.callerReplaced,
    this.target,
    this.joinedCallId,
    this.retrieveCallId,
  });

  /// The party on the caller's side (the A side for body rewriting) was
  /// replaced; otherwise the callee's side was.
  final bool callerReplaced;

  /// The route that answered a blind transfer.
  final B2buaRoute? target;

  /// For an attended transfer, the call whose remaining party joined.
  final String? joinedCallId;

  /// The INVITE that retrieved a parked call ([B2buaRetrieve]).
  final String? retrieveCallId;

  @override
  String toString() =>
      'B2buaCallTransferred($aCallId, '
      '${callerReplaced ? 'caller' : 'callee'} replaced'
      '${joinedCallId == null ? '' : ', joined $joinedCallId'}'
      '${retrieveCallId == null ? '' : ', retrieved by $retrieveCallId'})';
}

/// A REFER from a party of an answered call: transfer the other party
/// (the transferee) to [referTo] (RFC 3515 blind transfer).
final class B2buaTransferRequest {
  const B2buaTransferRequest({
    required this.aCallId,
    required this.referTo,
    required this.fromCaller,
    required this.refer,
  });

  final String aCallId;
  final NameAddr referTo;

  /// The transferor is the party on the caller's side.
  final bool fromCaller;
  final SipRequest refer;
}

/// Decides a blind transfer: where to dial the transferee to, or a
/// rejection (its status answers the REFER). `null` answers 403.
typedef B2buaReferFn =
    FutureOr<B2buaRouteResult?> Function(B2buaTransferRequest request);

/// An attended transfer (Refer-To with `Replaces`): join the remaining
/// party of [joinedCallId] into [aCallId] in place of the transferor.
final class B2buaJoinRequest {
  const B2buaJoinRequest({
    required this.aCallId,
    required this.fromCaller,
    required this.joinedCallId,
    required this.joinedFromCaller,
    required this.refer,
  });

  final String aCallId;

  /// The transferor is the party on [aCallId]'s caller side.
  final bool fromCaller;
  final String joinedCallId;

  /// The dialog `Replaces` names is [joinedCallId]'s caller side.
  final bool joinedFromCaller;
  final SipRequest refer;
}

/// Whether the transferor of a [B2buaJoinRequest] is also the party
/// `Replaces` names in the other call (refused with 403 otherwise).
typedef B2buaJoinFn = FutureOr<bool> Function(B2buaJoinRequest request);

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

  /// An attended transfer joined this call's remaining party into
  /// another call ([B2buaCallTransferred.joinedCallId]).
  transferred,
}

/// A party of an answered call sent an INFO (RFC 6086), e.g. a DTMF digit
/// (`application/dtmf-relay`). It is relayed to the other party too.
final class B2buaCallInfo extends B2buaCallEvent {
  const B2buaCallInfo(
    super.aCallId, {
    required this.fromCaller,
    required this.contentType,
    required this.body,
    this.infoPackage,
  });

  /// The party on the caller's side sent it; otherwise the callee's.
  final bool fromCaller;
  final String? contentType;
  final Uint8List body;

  /// Its `Info-Package` header (RFC 6086), if any.
  final String? infoPackage;

  @override
  String toString() =>
      'B2buaCallInfo($aCallId, ${fromCaller ? 'caller' : 'callee'}, '
      '$contentType)';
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

  /// B-leg's 2xx INVITE response body, being returned to leg-A; also
  /// the body of a B-leg 18x (early media, e.g. a 183 with SDP).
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
///   * B-leg provisional (>100, <200) → mirrored status/reason on A,
///     with its body when it has one (early media: 183 + SDP, through
///     [bodyRewriter] as [B2buaBodyPhase.bAnswerToA]). Provisionals reach
///     A in order, before the 200.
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
    this.onRefer,
    this.onJoin,
    this.contactFor,
    this.contactForRequest,
    this.allowFor,
    this.answersInfo,
    String Function()? branchFactory,
    String Function()? callIdFactory,
  }) : _aDialogStore = aDialogStore ?? InMemoryDialogStore(),
       _callId = callIdFactory ?? _randomCallId,
       _branchToken = branchFactory ?? _randomBranchToken,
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
      contactFor: contactFor,
      branchFactory: _branchToken,
      callIdFactory: callIdFactory,
      localContact: aLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _aDialogStore,
      onError: onError,
    );
    bUac = TransactionalUacRunner(
      transport: bIngress,
      contactFor: contactFor,
      branchFactory: _branchToken,
      callIdFactory: callIdFactory,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _bDialogStore,
      onError: onError,
    );
    aUas = TransactionalUasRunner(
      transport: aIngress,
      contactFor: contactFor,
      contactForRequest: contactForRequest,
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
      contactFor: contactFor,
      contactForRequest: contactForRequest,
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

  /// The Contact to give `peer` on either leg (requests, responses and
  /// in-dialog requests), e.g. a host name with `transport=tls` toward
  /// TLS peers that check it. [aLocalContact] / [bLocalContact] when
  /// `null`.
  final NameAddr Function(Endpoint peer)? contactFor;

  /// The Contact toward the sender of [request] (answers to it, and the
  /// A-leg dialog an INVITE makes), before [contactFor]: e.g. the host
  /// name the request was addressed to. `null` falls back to
  /// [contactFor].
  final NameAddr? Function(SipRequest request, Endpoint peer)?
  contactForRequest;

  /// The `Allow` header value for `peer`: sent in B-leg INVITEs, A-leg
  /// 2xx answers and OPTIONS replies. Defaults to every method the
  /// B2BUA handles ([defaultAllow]); leave REFER out for peers that
  /// should transfer calls themselves.
  final String Function(Endpoint peer)? allowFor;

  /// Makes the part of every branch the B2BUA creates after the
  /// `z9hG4bK` cookie (B-leg INVITEs, in-dialog requests, ACKs). With
  /// [callIdFactory] it lets a dispatcher in front of several B2BUA
  /// instances route responses and dialogs back to the instance that
  /// created them, e.g. by a prefix. Must be unique across space and
  /// time (RFC 3261 §8.1.1.7). Random 16-character tokens by default.
  final String Function() _branchToken;

  /// Makes Call-IDs for calls the B2BUA starts itself ([originate]).
  final String Function() _callId;

  /// Methods the B2BUA handles.
  static const defaultAllow =
      'INVITE, ACK, CANCEL, BYE, OPTIONS, REFER, NOTIFY, UPDATE, INFO';

  String _allow(Endpoint peer) => allowFor?.call(peer) ?? defaultAllow;

  NameAddr _contactTo(Endpoint peer, NameAddr fallback) =>
      contactFor?.call(peer) ?? fallback;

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

  /// Handles REFER locally as call transfer (RFC 3515, 3891): blind
  /// transfers are dialled where this callback says; a Refer-To with
  /// `Replaces` naming another call of the same transferor joins the two
  /// remaining parties (attended transfer). When `null`, REFER is
  /// relayed to the other party unchanged.
  final B2buaReferFn? onRefer;

  /// Authorises attended transfers. A party's URI can differ between
  /// its calls (e.g. a callee addressed by number that calls out by user
  /// name), so a PBX that knows its users should decide. When `null`,
  /// both dialogs must have the same remote URI.
  final B2buaJoinFn? onJoin;

  /// INFO bodies the B2BUA itself takes (by Content-Type), e.g. DTMF a
  /// PBX acts on: answered 200 at once, whatever the other party says (or
  /// whether it answers), so a party that refuses INFO doesn't make the
  /// sender give up. Others get the other party's answer. Every INFO is
  /// relayed and reported ([B2buaCallInfo]).
  final bool Function(String? contentType)? answersInfo;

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

  // Confirmed bridges, keyed by the DialogId of each of their two ends.
  // Lets a mid-dialog request from either party find its peer.
  final Map<DialogId, _BridgedCall> _bridges = {};

  /// Unanswered A-leg INVITEs being rung, for [B2buaPickup].
  final Map<String, _InviteJob> _ringing = {};
  final Map<String, _ParkedCall> _parkedByCallId = {};
  final Map<DialogId, _ParkedCall> _parkedByDialog = {};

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
      _bridges.values.map((b) => b.aCallId).toSet();

  /// A-leg Call-IDs of parked calls ([B2buaPark]).
  Iterable<String> get parkedCallIds => _parkedByCallId.keys;

  /// Ends the answered call with [aCallId]: sends BYE on both legs and
  /// emits [B2buaCallEnded] with [B2buaEndReason.terminated]. Returns
  /// `false` when no such call is bridged.
  Future<bool> hangup(String aCallId) async {
    final parked = _parkedByCallId[aCallId];
    if (parked != null) {
      _unpark(parked);
      _emitCallEvent(
        B2buaCallEnded(aCallId, reason: B2buaEndReason.terminated),
      );
      await _byeEnd(parked.end);
      return true;
    }
    final bridge = _bridges.values
        .where((b) => b.aCallId == aCallId)
        .firstOrNull;
    if (bridge == null) return false;
    _unbridge(bridge);
    _emitCallEvent(B2buaCallEnded(aCallId, reason: B2buaEndReason.terminated));
    await Future.wait([_byeEnd(bridge.x), _byeEnd(bridge.y)]);
    return true;
  }

  /// Sends BYE on [end]'s dialog (errors reported) and forgets it.
  Future<void> _byeEnd(_End end) async {
    try {
      await _sendInDialogNonInvite(
        transport: end.transport,
        manager: end.manager,
        dialog: end.dialog,
        localContact: end.localContact,
        destination: end.destination,
        method: 'BYE',
      );
    } catch (e, st) {
      onError?.call(e, st);
    }
    end.dialog.terminate();
    end.store.remove(end.dialog.id);
  }

  void _bridge(_BridgedCall bridge) {
    _bridges[bridge.x.dialog.id] = bridge;
    _bridges[bridge.y.dialog.id] = bridge;
  }

  void _unbridge(_BridgedCall bridge) {
    _bridges.remove(bridge.x.dialog.id);
    _bridges.remove(bridge.y.dialog.id);
  }

  _End _aEnd(Dialog dialog, Endpoint destination, {NameAddr? contact}) => _End(
    dialog: dialog,
    transport: aTransport,
    manager: aUas.manager,
    localContact: contact ?? _contactTo(destination, aLocalContact),
    destination: destination,
    store: _aDialogStore,
    side: _Side.a,
  );

  _End _bEnd(
    Dialog dialog,
    Endpoint destination, {
    _Side side = _Side.b,
    NameAddr? contact,
  }) =>
      _End(
        dialog: dialog,
        transport: bTransport,
        manager: bUac.manager,
        localContact: contact ?? _contactTo(destination, bLocalContact),
        destination: destination,
        store: _bDialogStore,
        side: side,
      );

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

      final _Plan plan;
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
        case B2buaPickup(aCallId: final target):
          return await _pickup(inbound, ctx, target);
        case B2buaRetrieve(aCallId: final target):
          return await _retrieve(inbound, ctx, target);
        case B2buaPark():
          onError?.call(
            ArgumentError('B2buaPark is a REFER decision'),
            StackTrace.current,
          );
          return UasReply.status(500, 'Server Internal Error');
        case B2buaRoute() || B2buaFork() || B2buaHunt():
          plan = _planFor(decision);
      }

      try {
        await ctx.sendProvisional(UasReply.trying());
      } catch (e, st) {
        onError?.call(e, st);
      }

      final contentType = inviteReq.firstHeader('content-type')?.value().trim();
      final rawBody = inviteReq.bodyBytes();
      late final _InviteJob job;
      job = _InviteJob(
        pending: pending,
        aCallId: aCallId,
        body: await _maybeRewrite(
          rawBody,
          contentType,
          aCallId,
          B2buaBodyPhase.aOfferToB,
        ),
        contentType: contentType,
        isFork: plan.isFork,
        provisional: (code, reason, {body, contentType}) =>
            job.provisionalsSent = job.provisionalsSent
                .then((_) async {
                  if (pending.stopped) return;
                  final early = body == null
                      ? null
                      : await _maybeRewrite(
                          body,
                          contentType,
                          aCallId,
                          B2buaBodyPhase.bAnswerToA,
                        );
                  if (early != null) {
                    job.earlyAnswer = (body!, contentType, early);
                  }
                  await ctx.sendProvisional(
                    early == null
                        ? UasReply.status(code, reason)
                        : UasReply.status(
                            code,
                            reason,
                            body: early,
                            contentType: contentType,
                          ),
                  );
                })
                .catchError((Object e, StackTrace st) {
                  onError?.call(e, st);
                }),
        answer: (job, handle, fin) => _answer(
          job,
          handle,
          fin,
          ctx: ctx,
          aDestination: inbound.source,
          aContact: contactForRequest?.call(
            inbound.message as SipRequest,
            inbound.source,
          ),
          aBody: rawBody,
          aContentType: contentType,
        ),
      )..caller = (ctx: ctx, source: inbound.source, body: rawBody);
      _ringing[aCallId] = job;

      final overallTimeout = plan.timeout;
      if (overallTimeout != null) {
        noAnswerTimer = _scheduler.schedule(overallTimeout, () {
          pending.timedOut = true;
          unawaited(pending.cancelAll(onError));
        });
      }

      return await Future.any([
        // Once picked up, the hunt's own end (the rung phones' 487s to
        // the CANCEL) must not answer the caller before the pickup does:
        // the pickup's media rewrite may still be in flight.
        _hunt(job, plan.stages, staged: plan.staged).then(
          (reply) => job.pending.pickedUp ? job.pickedUp.future : reply,
        ),
        job.pickedUp.future,
      ]);
    } finally {
      noAnswerTimer?.cancel();
      _pendingByACallId.remove(aCallId);
      _ringing.remove(aCallId);
    }
  }

  _Plan _planFor(B2buaRouteResult decision) => switch (decision) {
    B2buaRoute() => _Plan(
      [
        B2buaHuntStage(targets: [decision], mode: B2buaForkMode.sequential),
      ],
      decision.ringTimeout ?? ringTimeout,
      isFork: false,
      staged: false,
    ),
    B2buaFork() => _Plan(
      [B2buaHuntStage(targets: decision.targets, mode: decision.mode)],
      decision.ringTimeout ?? ringTimeout,
      isFork: true,
      staged: false,
    ),
    B2buaHunt() => _Plan(
      decision.stages,
      decision.ringTimeout,
      isFork: true,
      staged: true,
    ),
    B2buaReject() ||
    B2buaPickup() ||
    B2buaRetrieve() ||
    B2buaPark() => throw ArgumentError('$decision has no plan'),
  };

  /// Send one B-leg INVITE and wire provisional mirroring and the
  /// per-target ring timeout. Returns `null` if the INVITE could not
  /// be sent.
  Future<UacInviteHandle?> _startLeg(_InviteJob job, B2buaRoute target) async {
    final outReq = OutboundRequest(
      method: 'INVITE',
      requestUri: target.requestUri,
      from: target.from ?? b2buaFrom ?? _defaultFrom,
      to: target.to,
      callId: job.legCallId,
      contact: target.contact,
      body: job.body,
      contentType: job.contentType,
      extraHeaders: [
        ...target.headers,
        if (!target.headers.any((h) => h.key.toLowerCase() == 'allow'))
          MapEntry('Allow', _allow(target.destination)),
      ],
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
      final body = rsp.bodyBytes();
      final early = body.isEmpty ? null : body;
      // A ring group would otherwise relay one 180 per device. Early
      // media is always relayed: the latest SDP is where media flows.
      if (job.isFork && early == null && !job.mirroredProvisionals.add(code)) {
        return;
      }
      job.provisional(
        code,
        rsp.reasonPhrase,
        body: early,
        contentType: rsp.firstHeader('content-type')?.value().trim(),
      );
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
        return _StageResult.answered(await job.answer(job, handle, fin));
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
        done.complete(
          _StageResult.answered(await job.answer(job, handle, fin)),
        );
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
    SipResponse fin, {
    required UasInviteContext ctx,
    required Endpoint aDestination,
    required NameAddr? aContact,
    required Uint8List aBody,
    required String? aContentType,
  }) async {
    if (job.claimed) {
      // Picked up meanwhile.
      await _releaseLoser(handle);
      return UasReply.status(487, 'Request Terminated');
    }
    job.claimed = true;
    try {
      await handle.ack();
    } catch (e, st) {
      onError?.call(e, st);
    }
    // Early media goes out before the 200.
    await job.provisionalsSent;
    final early = job.earlyAnswer;
    // A 200 without SDP repeats the answer the 183 carried.
    final reuseEarly = fin.bodyBytes().isEmpty && early != null;
    final bBody = reuseEarly ? early.$1 : fin.bodyBytes();
    final ct = reuseEarly
        ? early.$2
        : fin.firstHeader('content-type')?.value().trim();
    final bDialog = handle.dialog;
    if (bDialog != null) {
      _bridge(
        _BridgedCall(
          job.aCallId,
          _aEnd(ctx.dialog, aDestination, contact: aContact)
            ..remember(aBody, aContentType),
          _bEnd(
            bDialog,
            handle.ctx.destination,
            contact: job.targetOf[handle]?.contact,
          )..remember(bBody, ct),
        ),
      );
    }
    final answerBody = reuseEarly
        ? early.$3
        : await _maybeRewrite(
            bBody,
            ct,
            job.aCallId,
            B2buaBodyPhase.bAnswerToA,
          );
    _emitCallEvent(
      B2buaCallAnswered(job.aCallId, target: job.targetOf[handle]),
    );
    return UasReply.ok(
      body: answerBody,
      contentType: ct,
      extraHeaders: [MapEntry('Allow', _allow(aDestination))],
    );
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
        localContact: _contactTo(handle.ctx.destination, bLocalContact),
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

  Future<UasReply> _onALegInDialog(Dialog aDialog, InboundSipMessage inbound) =>
      _onInDialog(aDialog, inbound);

  /// An in-dialog request from either party of a bridged call.
  Future<UasReply> _onInDialog(Dialog local, InboundSipMessage inbound) async {
    final req = inbound.message as SipRequest;
    final parked = _parkedByDialog[local.id];
    if (parked != null) return _onParkedRequest(parked, req);
    switch (req.method) {
      case 'BYE':
        return _bridgeBye(local);
      case 'INVITE':
        return _bridgeReInvite(local, req);
      case 'UPDATE':
        return _bridgeUpdate(local, req);
      case 'REFER':
        return _bridgeRefer(local, req);
      case 'NOTIFY':
        return _bridgeNotify(local, req);
      case 'INFO':
        return _bridgeInfo(local, req);
      default:
        return UasReply.status(405, 'Method Not Allowed');
    }
  }

  // ---------------- A-leg non-dialog (caller-initiated CANCEL) -------

  Future<UasReply> _onALegNonDialog(InboundSipMessage inbound) async {
    final req = inbound.message as SipRequest;
    if (req.method == 'OPTIONS') {
      // Keep-alive / capability probe (RFC 3261 §11), sent by SBCs and
      // carriers to see whether the trunk is up.
      return UasReply.status(
        200,
        'OK',
        extraHeaders: [
          MapEntry('Allow', _allow(inbound.source)),
          const MapEntry('Accept', 'application/sdp'),
        ],
      );
    }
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

  Future<UasReply> _onBLegInDialog(Dialog bDialog, InboundSipMessage inbound) =>
      _onInDialog(bDialog, inbound);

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

  /// The other party of the bridge [localId] belongs to.
  _End? _peerOf(DialogId localId) {
    final bridge = _bridges[localId];
    return bridge?.other(bridge.endOf(localId));
  }

  Future<UasReply> _bridgeBye(Dialog localDialog) async {
    final bridge = _bridges[localDialog.id];
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final local = bridge.endOf(localDialog.id);
    final route = bridge.other(local);
    final transfer = bridge.transfer;
    if (transfer != null && identical(transfer.transferor, local)) {
      // The transferor leaves (common after a blind transfer's 202): the
      // transferee stays for the transfer target.
      transfer.transferorGone = true;
      _bridges.remove(local.dialog.id);
      local.dialog.terminate();
      local.store.remove(local.dialog.id);
      return UasReply.ok();
    }
    if (transfer != null) {
      // The transferee hung up: abandon the transfer.
      transfer.pending.cancelled = true;
      unawaited(transfer.pending.cancelAll(onError));
      bridge.transfer = null;
    }
    // BYE terminates the bridge.
    _unbridge(bridge);
    _emitCallEvent(
      B2buaCallEnded(
        bridge.aCallId,
        reason: local.side == _Side.a
            ? B2buaEndReason.callerHangup
            : B2buaEndReason.calleeHangup,
      ),
    );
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
        route.store.remove(route.dialog.id);
      }
      return UasReply.status(fin.statusCode, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  Future<UasReply> _bridgeUpdate(Dialog localDialog, SipRequest req) async {
    final bridge = _bridges[localDialog.id];
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final local = bridge.endOf(localDialog.id);
    final route = bridge.other(local);
    final body = req.bodyBytes();
    final contentType = req.firstHeader('content-type')?.value().trim();
    local.remember(body, contentType);
    final phase = local.sentPhase;
    final answerPhase = route.sentPhase;
    final aCallId = bridge.aCallId;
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
        route.remember(fin.bodyBytes(), respCt);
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

  Future<UasReply> _bridgeReInvite(Dialog localDialog, SipRequest req) async {
    final bridge = _bridges[localDialog.id];
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final local = bridge.endOf(localDialog.id);
    final route = bridge.other(local);
    final body = req.bodyBytes();
    final contentType = req.firstHeader('content-type')?.value().trim();
    local.remember(body, contentType);
    final phase = local.sentPhase;
    final answerPhase = route.sentPhase;
    final aCallId = bridge.aCallId;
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
        route.remember(
          fin.bodyBytes(),
          fin.firstHeader('content-type')?.value().trim(),
        );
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
  Future<UasReply> _bridgeRefer(Dialog localDialog, SipRequest req) async {
    if (onRefer != null) return _transfer(localDialog, req);
    final route = _peerOf(localDialog.id);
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
  Future<UasReply> _bridgeNotify(Dialog localDialog, SipRequest req) async {
    final route = _peerOf(localDialog.id);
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

  /// An INFO from one party (RFC 6086): reported ([B2buaCallInfo]) and
  /// relayed to the other with its body, Content-Type and Info-Package.
  Future<UasReply> _bridgeInfo(Dialog localDialog, SipRequest req) async {
    final bridge = _bridges[localDialog.id];
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final local = bridge.endOf(localDialog.id);
    final route = bridge.other(local);
    final contentType = req.firstHeader('content-type')?.value().trim();
    final infoPackage = req.firstHeader('info-package')?.value().trim();
    final body = req.bodyBytes();
    _emitCallEvent(
      B2buaCallInfo(
        bridge.aCallId,
        fromCaller: local.side == _Side.a,
        contentType: contentType,
        body: Uint8List.fromList(body),
        infoPackage: infoPackage,
      ),
    );
    final relayed = _sendInDialogNonInvite(
      transport: route.transport,
      manager: route.manager,
      dialog: route.dialog,
      localContact: route.localContact,
      destination: route.destination,
      method: 'INFO',
      body: body,
      contentType: contentType,
      extraHeaders: [
        if (infoPackage != null) MapEntry('Info-Package', infoPackage),
      ],
    );
    if (answersInfo?.call(contentType) ?? false) {
      // Ours to answer: the peer's answer (or silence) doesn't matter.
      unawaited(relayed.then((_) {}, onError: (Object _) {}));
      return UasReply.ok();
    }
    try {
      final fin = await relayed;
      return UasReply.status(fin.statusCode, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  // ---------------- call transfer (RFC 3515, RFC 3891) ----------------

  Future<UasReply> _transfer(Dialog localDialog, SipRequest req) async {
    final bridge = _bridges[localDialog.id];
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    if (bridge.transfer != null) {
      return UasReply.status(491, 'Request Pending');
    }
    final NameAddr referTo;
    try {
      referTo = NameAddr.parse(req.firstHeader('refer-to')?.value() ?? '');
    } on Object {
      return UasReply.status(400, 'Bad Refer-To');
    }
    final transferor = bridge.endOf(localDialog.id);

    final replaces = _replacesOf(referTo);
    if (replaces != null) {
      final other = _bridges[replaces];
      if (other == null || identical(other, bridge)) {
        return UasReply.status(481, 'Call/Transaction Does Not Exist');
      }
      final otherTransferor = other.endOf(replaces);
      final bool allowed;
      final join = onJoin;
      if (join == null) {
        allowed =
            otherTransferor.dialog.remoteUri.uri.toString() ==
            transferor.dialog.remoteUri.uri.toString();
      } else {
        try {
          allowed = await join(
            B2buaJoinRequest(
              aCallId: bridge.aCallId,
              fromCaller: transferor.side == _Side.a,
              joinedCallId: other.aCallId,
              joinedFromCaller: otherTransferor.side == _Side.a,
              refer: req,
            ),
          );
        } catch (e, st) {
          onError?.call(e, st);
          return UasReply.status(500, 'Server Internal Error');
        }
      }
      if (!allowed) return UasReply.status(403, 'Forbidden');
      // Either call may have moved on while the hook ran.
      if (!identical(_bridges[localDialog.id], bridge) ||
          !identical(_bridges[replaces], other)) {
        return UasReply.status(481, 'Call/Transaction Does Not Exist');
      }
      if (bridge.transfer != null || other.transfer != null) {
        return UasReply.status(491, 'Request Pending');
      }
      final transfer = _Transfer(transferor);
      bridge.transfer = transfer;
      other.transfer = _Transfer(otherTransferor);
      unawaited(
        Future<void>(() => _join(bridge, transfer, other, otherTransferor)),
      );
      return UasReply.status(202, 'Accepted');
    }

    final B2buaRouteResult? decision;
    try {
      decision = await onRefer!(
        B2buaTransferRequest(
          aCallId: bridge.aCallId,
          referTo: referTo,
          fromCaller: transferor.side == _Side.a,
          refer: req,
        ),
      );
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
    switch (decision) {
      case null:
        return UasReply.status(403, 'Forbidden');
      case B2buaReject(:final statusCode, :final reasonPhrase):
        return UasReply.status(statusCode, reasonPhrase);
      case B2buaPickup() || B2buaRetrieve():
        return UasReply.status(403, 'Forbidden');
      case B2buaPark():
        if (!identical(_bridges[localDialog.id], bridge)) {
          return UasReply.status(481, 'Call/Transaction Does Not Exist');
        }
        if (bridge.transfer != null) {
          return UasReply.status(491, 'Request Pending');
        }
        final transfer = _Transfer(transferor);
        bridge.transfer = transfer;
        unawaited(Future<void>(() => _park(bridge, transfer)));
        return UasReply.status(202, 'Accepted');
      case final B2buaRouteResult route:
        if (!identical(_bridges[localDialog.id], bridge)) {
          return UasReply.status(481, 'Call/Transaction Does Not Exist');
        }
        if (bridge.transfer != null) {
          return UasReply.status(491, 'Request Pending');
        }
        final transfer = _Transfer(transferor);
        bridge.transfer = transfer;
        // After the 202 has gone out.
        unawaited(
          Future<void>(() => _blindTransfer(bridge, transfer, _planFor(route))),
        );
        return UasReply.status(202, 'Accepted');
    }
  }

  // ---------------- call pickup, park and retrieve ----------------

  /// [ctx]'s INVITE picks up the ringing call [target].
  Future<UasReply> _pickup(
    InboundSipMessage inbound,
    UasInviteContext ctx,
    String target,
  ) async {
    final job = _ringing[target];
    final caller = job?.caller;
    if (job == null || caller == null || job.claimed) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    final req = inbound.message as SipRequest;
    final ct = req.firstHeader('content-type')?.value().trim();
    final pickerOffer = req.bodyBytes();
    if (!_isSdp(ct) || !_isSdp(job.contentType)) {
      return UasReply.status(488, 'Not Acceptable Here');
    }
    // Both answers follow the picker's codec preference, so both sides
    // (and a media anchor reading the caller's answer) pick the same one.
    final toPicker = sdpAnswerFromOffer(job.body, pickerOffer);
    final toCaller = sdpAnswerFromOffer(
      pickerOffer,
      job.body,
      keepOfferOrder: true,
    );
    if (toPicker == null || toCaller == null) {
      return UasReply.status(488, 'Not Acceptable Here');
    }
    job.claimed = true;
    job.pending.pickedUp = true;
    unawaited(job.pending.cancelAll(onError));

    final callerEnd = _aEnd(caller.ctx.dialog, caller.source)
      ..remember(caller.body, job.contentType);
    final picker = _End(
      dialog: ctx.dialog,
      transport: aTransport,
      manager: aUas.manager,
      localContact: _contactTo(inbound.source, aLocalContact),
      destination: inbound.source,
      store: _aDialogStore,
      side: _Side.b,
    )..remember(toCaller, ct);
    _bridge(_BridgedCall(target, callerEnd, picker));
    final callerBody = await _maybeRewrite(
      toCaller,
      ct,
      target,
      B2buaBodyPhase.bAnswerToA,
    );
    _emitCallEvent(B2buaCallAnswered(target, pickupCallId: req.callId));
    job.pickedUp.complete(UasReply.ok(body: callerBody, contentType: ct));
    return UasReply.ok(body: toPicker, contentType: ct);
  }

  /// Puts [bridge]'s transferee on hold alone and releases the
  /// transferor.
  Future<bool> _park(_BridgedCall bridge, _Transfer transfer) async {
    final transferor = transfer.transferor;
    final transferee = bridge.other(transferor);
    unawaited(_notifyTransferor(transfer, '100 Trying', done: false));
    final ct = transferor.lastContentType;
    final hold = await _maybeRewrite(
      _withDirection(transferor.lastBody ?? Uint8List(0), ct, 'inactive'),
      ct,
      bridge.aCallId,
      transferor.sentPhase,
    );
    final answer = await _reInvite(transferee, hold, ct);
    if (!identical(bridge.transfer, transfer)) return false; // transferee left
    bridge.transfer = null;
    if (answer == null) {
      await _notifyTransferor(
        transfer,
        '500 Server Internal Error',
        done: true,
      );
      return false;
    }
    _unbridge(bridge);
    final parked = _ParkedCall(bridge.aCallId, transferee, transferor.side);
    _parkedByCallId[parked.aCallId] = parked;
    _parkedByDialog[transferee.dialog.id] = parked;
    _emitCallEvent(
      B2buaCallParked(bridge.aCallId, callerParked: transferee.side == _Side.a),
    );
    await _releaseTransferor(transfer);
    return true;
  }

  void _unpark(_ParkedCall parked) {
    _parkedByCallId.remove(parked.aCallId);
    _parkedByDialog.remove(parked.end.dialog.id);
    final ringing = parked.ringBack;
    if (ringing != null) {
      ringing.cancelled = true;
      unawaited(ringing.cancelAll(onError));
    }
  }

  /// [ctx]'s INVITE takes the parked call [target]: the parked party is
  /// re-INVITEd with its offer, and its answer answers the INVITE.
  Future<UasReply> _retrieve(
    InboundSipMessage inbound,
    UasInviteContext ctx,
    String target,
  ) async {
    final parked = _parkedByCallId[target];
    if (parked == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    _unpark(parked);
    final req = inbound.message as SipRequest;
    final ct = req.firstHeader('content-type')?.value().trim();
    final retriever = _End(
      dialog: ctx.dialog,
      transport: aTransport,
      manager: aUas.manager,
      localContact: _contactTo(inbound.source, aLocalContact),
      destination: inbound.source,
      store: _aDialogStore,
      side: parked.freeSide,
    )..remember(req.bodyBytes(), ct);
    final answer = await _reInvite(
      parked.end,
      await _maybeRewrite(req.bodyBytes(), ct, target, retriever.sentPhase),
      ct,
    );
    if (answer == null) {
      _repark(parked);
      return UasReply.status(480, 'Temporarily Unavailable');
    }
    final act = answer.firstHeader('content-type')?.value().trim();
    final body = await _maybeRewrite(
      answer.bodyBytes(),
      act,
      target,
      parked.end.sentPhase,
    );
    _bridge(_BridgedCall(target, parked.end, retriever));
    _emitCallEvent(
      B2buaCallTransferred(
        target,
        callerReplaced: parked.freeSide == _Side.a,
        retrieveCallId: req.callId,
      ),
    );
    return UasReply.ok(body: body, contentType: act);
  }

  void _repark(_ParkedCall parked) {
    parked.ringBack = null;
    _parkedByCallId[parked.aCallId] = parked;
    _parkedByDialog[parked.end.dialog.id] = parked;
  }

  /// Rings [route] for the parked call [aCallId] (e.g. back to whoever
  /// parked it when the park times out) and connects whoever answers.
  /// The call stays parked, and retrievable, while it rings; completes
  /// `true` once connected, `false` when it isn't parked, nobody
  /// answered, or it was retrieved or hung up meanwhile.
  Future<bool> ringBack(String aCallId, B2buaRouteResult route) async {
    final parked = _parkedByCallId[aCallId];
    if (parked == null || parked.ringBack != null) return false;
    final pending = _PendingInvite();
    parked.ringBack = pending;
    final end = parked.end;
    final ct = end.lastContentType;
    final plan = _planFor(route);
    final job = _InviteJob(
      pending: pending,
      aCallId: aCallId,
      body: await _maybeRewrite(
        _withDirection(end.lastBody ?? Uint8List(0), ct, 'sendrecv'),
        ct,
        aCallId,
        end.sentPhase,
      ),
      contentType: ct,
      isFork: true,
      provisional: (_, __, {body, contentType}) {},
      answer: (job, handle, fin) async {
        try {
          await handle.ack();
        } catch (e, st) {
          onError?.call(e, st);
        }
        final dialog = handle.dialog;
        if (dialog == null) return UasReply.status(500, 'Server Error');
        final answered =
            _bEnd(dialog, handle.ctx.destination, side: parked.freeSide)
              ..remember(
                fin.bodyBytes(),
                fin.firstHeader('content-type')?.value().trim(),
              );
        if (!identical(_parkedByCallId[aCallId], parked) ||
            !await _offerTo(aCallId, end, answered)) {
          await _byeEnd(answered);
          return UasReply.status(487, 'Request Terminated');
        }
        _unpark(parked);
        _bridge(_BridgedCall(aCallId, end, answered));
        _emitCallEvent(
          B2buaCallTransferred(
            aCallId,
            callerReplaced: parked.freeSide == _Side.a,
            target: job.targetOf[handle],
          ),
        );
        return UasReply.ok();
      },
    );
    final timeout = plan.timeout;
    final timer = timeout == null
        ? null
        : _scheduler.schedule(timeout, () {
            pending.timedOut = true;
            unawaited(pending.cancelAll(onError));
          });
    final UasReply result;
    try {
      result = await _hunt(job, plan.stages, staged: plan.staged);
    } finally {
      timer?.cancel();
    }
    final ok = result is UasStatusReply && result.isSuccess;
    if (!ok && identical(parked.ringBack, pending)) parked.ringBack = null;
    return ok;
  }

  /// Connects one party of answered call [aCallId] to [route] in place
  /// of its peer: a blind transfer the PBX makes itself, with no REFER
  /// and no NOTIFYs. The caller stays when [callerStays], else the
  /// callee. The peer is released (BYE) once the new party answers; if
  /// it doesn't, the call goes on as it was. [B2buaCallTransferred]
  /// reports it as a transfer by the replaced party.
  ///
  /// `false` when there is no such answered call, a transfer is under
  /// way, [route] is a [B2buaReject], or the new party didn't answer.
  /// Pickups, retrieves and parks are not routes for it.
  Future<bool> redirect(
    String aCallId, {
    required bool callerStays,
    required B2buaRouteResult route,
  }) async {
    switch (route) {
      case B2buaReject():
        return false;
      case B2buaPickup() || B2buaRetrieve() || B2buaPark():
        onError?.call(
          ArgumentError('$route is not a redirect target'),
          StackTrace.current,
        );
        return false;
      case B2buaRoute() || B2buaFork() || B2buaHunt():
        break;
    }
    final transfer = _silentTransfer(aCallId, replaceCaller: !callerStays);
    if (transfer == null) return false;
    return _blindTransfer(transfer.$1, transfer.$2, _planFor(route));
  }

  /// Parks one party of answered call [aCallId] (the caller when
  /// [parkCaller]): it is put on hold alone and its peer released, as if
  /// the peer had transferred it to a park slot ([B2buaCallParked]).
  /// `false` when there is no such answered call, a transfer is under
  /// way, or the party refused the hold.
  Future<bool> park(String aCallId, {required bool parkCaller}) async {
    final transfer = _silentTransfer(aCallId, replaceCaller: !parkCaller);
    if (transfer == null) return false;
    return _park(transfer.$1, transfer.$2);
  }

  /// Starts a PBX-made transfer of [aCallId] whose transferor is the
  /// caller's end when [replaceCaller], else the callee's.
  (_BridgedCall, _Transfer)? _silentTransfer(
    String aCallId, {
    required bool replaceCaller,
  }) {
    final bridge = _bridges.values
        .where((b) => b.aCallId == aCallId)
        .firstOrNull;
    if (bridge == null || bridge.transfer != null) return null;
    final side = replaceCaller ? _Side.a : _Side.b;
    final transferor = bridge.x.side == side ? bridge.x : bridge.y;
    final transfer = _Transfer(transferor, silent: true);
    bridge.transfer = transfer;
    return (bridge, transfer);
  }

  /// The longest the second party of an [originate] may ring: the first
  /// party re-sends its 200 for 64*T1 (32 s) waiting for the ACK that
  /// carries the second party's answer, then gives up.
  static const maxOriginateRing = Duration(seconds: 30);

  /// Starts a call between two parties neither of which called
  /// (third-party call control, RFC 3725 flow I; click-to-dial).
  ///
  /// Rings [first] (a route, fork or hunt) with an INVITE without SDP.
  /// The device that answers puts its offer in the 200; the B2BUA emits
  /// [B2buaOriginatorAnswered], asks [then] where to dial next (given the
  /// route that answered), and sends the offer there. The second party's
  /// answer goes back in the first party's ACK, and the call is bridged
  /// as if the first party had called the second ([B2buaCallAnswered]):
  /// the first party is on the caller's side for body rewriting.
  ///
  /// The second party rings for at most [maxOriginateRing] (its route's
  /// timeout when shorter). If it doesn't answer, [then] returns `null`
  /// (404) or a [B2buaReject], or the call is cancelled
  /// ([cancelPending]), the first party gets an ACK refusing its offer
  /// and a BYE, and [B2buaCallEnded] reports why. Picking up, retrieving
  /// and parking are not valid targets.
  B2buaOrigination originate({
    required B2buaRouteResult first,
    required FutureOr<B2buaRouteResult?> Function(B2buaRoute? answered) then,
  }) {
    final call = B2buaOrigination._(_callId());
    final pending = _PendingInvite();
    _pendingByACallId[call.aCallId] = pending;
    unawaited(_originate(call, pending, first, then));
    return call;
  }

  Future<void> _originate(
    B2buaOrigination call,
    _PendingInvite pending,
    B2buaRouteResult first,
    FutureOr<B2buaRouteResult?> Function(B2buaRoute? answered) then,
  ) async {
    final aCallId = call.aCallId;
    var connected = false;
    var status = 500;
    try {
      final plan = _planFor(first);
      ScheduledTask? ringTimer;
      final job = _InviteJob(
        pending: pending,
        aCallId: aCallId,
        body: Uint8List(0),
        contentType: null,
        isFork: plan.isFork,
        legCallId: aCallId,
        provisional: (_, __, {body, contentType}) {},
        answer: (job, handle, fin) {
          // The first party's ring time is over once it answers.
          ringTimer?.cancel();
          return _originatorAnswered(job, handle, fin, then);
        },
      );
      final timeout = plan.timeout;
      ringTimer = timeout == null
          ? null
          : _scheduler.schedule(timeout, () {
              pending.timedOut = true;
              unawaited(pending.cancelAll(onError));
            });
      final UasReply reply;
      try {
        reply = await _hunt(job, plan.stages, staged: plan.staged);
      } finally {
        ringTimer?.cancel();
      }
      if (reply is UasStatusReply) {
        connected = reply.isSuccess;
        status = reply.code;
      }
    } catch (e, st) {
      onError?.call(e, st);
    } finally {
      _pendingByACallId.remove(aCallId);
    }
    if (!connected) {
      _emitCallEvent(
        B2buaCallEnded(
          aCallId,
          reason: pending.cancelled
              ? B2buaEndReason.cancelled
              : pending.timedOut
              ? B2buaEndReason.noAnswer
              : B2buaEndReason.rejected,
          statusCode: status,
        ),
      );
    }
    call._done.complete(connected);
  }

  /// The first party of an [originate] answered with its offer in
  /// [fin]: dial the second with it and answer in the ACK.
  Future<UasReply> _originatorAnswered(
    _InviteJob job,
    UacInviteHandle handle,
    SipResponse fin,
    FutureOr<B2buaRouteResult?> Function(B2buaRoute? answered) then,
  ) async {
    if (job.claimed) {
      await _releaseLoser(handle);
      return UasReply.status(487, 'Request Terminated');
    }
    job.claimed = true;
    final aCallId = job.aCallId;
    final pending = job.pending;
    final offer = fin.bodyBytes();
    final ct = fin.firstHeader('content-type')?.value().trim();
    final dialog = handle.dialog;
    final first = dialog == null
        ? null
        : (_bEnd(dialog, handle.ctx.destination, side: _Side.a)
          ..remember(offer, ct));
    var acked = false;

    // The 2xx must be ACKed even when the call goes no further; with the
    // offer in the 2xx, the ACK carries an answer refusing every stream.
    Future<UasReply> fail(int code, String reason) async {
      if (!acked) {
        acked = true;
        try {
          await handle.ack(
            body: _refuseOffer(offer, ct),
            contentType: offer.isEmpty ? null : ct,
          );
        } catch (e, st) {
          onError?.call(e, st);
        }
      }
      // The outcome doesn't wait for the BYE's transaction (up to 32 s).
      if (first != null) unawaited(_byeEnd(first));
      return UasReply.status(code, reason);
    }

    if (first == null || offer.isEmpty || !_isSdp(ct)) {
      return fail(488, 'Not Acceptable Here');
    }
    if (pending.stopped) return fail(487, 'Request Terminated');
    _emitCallEvent(
      B2buaOriginatorAnswered(aCallId, target: job.targetOf[handle]),
    );
    final B2buaRouteResult? second;
    try {
      second = await then(job.targetOf[handle]);
    } catch (e, st) {
      onError?.call(e, st);
      return fail(500, 'Server Internal Error');
    }
    if (pending.stopped) return fail(487, 'Request Terminated');
    switch (second) {
      case null:
        return fail(404, 'Not Found');
      case B2buaReject(:final statusCode, :final reasonPhrase):
        return fail(statusCode, reasonPhrase);
      case B2buaPickup() || B2buaRetrieve() || B2buaPark():
        onError?.call(
          ArgumentError('$second is not an originate target'),
          StackTrace.current,
        );
        return fail(500, 'Server Internal Error');
      case B2buaRoute() || B2buaFork() || B2buaHunt():
        break;
    }
    final plan = _planFor(second);
    final job2 = _InviteJob(
      pending: pending,
      aCallId: aCallId,
      body: await _maybeRewrite(offer, ct, aCallId, B2buaBodyPhase.aOfferToB),
      contentType: ct,
      isFork: plan.isFork,
      provisional: (_, __, {body, contentType}) {},
      answer: (job2, h2, fin2) async {
        if (job2.claimed) {
          await _releaseLoser(h2);
          return UasReply.status(487, 'Request Terminated');
        }
        job2.claimed = true;
        try {
          await h2.ack();
        } catch (e, st) {
          onError?.call(e, st);
        }
        final bDialog = h2.dialog;
        if (bDialog == null) return UasReply.status(500, 'Server Error');
        final bBody = fin2.bodyBytes();
        final bCt = fin2.firstHeader('content-type')?.value().trim();
        final secondEnd = _bEnd(bDialog, h2.ctx.destination)
          ..remember(bBody, bCt);
        final answer = await _maybeRewrite(
          bBody,
          bCt,
          aCallId,
          B2buaBodyPhase.bAnswerToA,
        );
        acked = true;
        try {
          await handle.ack(body: answer, contentType: bCt);
        } catch (e, st) {
          onError?.call(e, st);
          unawaited(Future.wait([_byeEnd(first), _byeEnd(secondEnd)]));
          return UasReply.status(500, 'Server Internal Error');
        }
        _bridge(_BridgedCall(aCallId, first, secondEnd));
        _emitCallEvent(
          B2buaCallAnswered(aCallId, target: job2.targetOf[h2]),
        );
        return UasReply.ok();
      },
    );
    final limit = plan.timeout == null || plan.timeout! > maxOriginateRing
        ? maxOriginateRing
        : plan.timeout!;
    final timer = _scheduler.schedule(limit, () {
      pending.timedOut = true;
      unawaited(pending.cancelAll(onError));
    });
    final UasReply reply;
    try {
      reply = await _hunt(job2, plan.stages, staged: plan.staged);
    } finally {
      timer.cancel();
    }
    if (reply is UasStatusReply && reply.isSuccess) return reply;
    final code = reply is UasStatusReply ? reply.code : 500;
    final reason = reply is UasStatusReply ? reply.reason : 'Failed';
    return fail(code, reason);
  }

  /// An SDP answer refusing every stream of [offer] (RFC 3264 §6: port
  /// 0), for an offer in a 2xx that no one will answer.
  static Uint8List _refuseOffer(Uint8List offer, String? contentType) {
    if (offer.isEmpty || !_isSdp(contentType)) return Uint8List(0);
    final lines = const LineSplitter().convert(
      utf8.decode(offer, allowMalformed: true),
    );
    final out = [
      for (final line in lines)
        if (line.startsWith('m='))
          line.replaceFirstMapped(
            RegExp(r'^(m=\S+\s+)\d+'),
            (m) => '${m[1]}0',
          )
        else if (line.isNotEmpty)
          line,
    ];
    return Uint8List.fromList(utf8.encode('${out.join('\r\n')}\r\n'));
  }

  /// In-dialog requests from a parked party: BYE ends the call; offers
  /// are refused (there is nobody to answer them).
  Future<UasReply> _onParkedRequest(_ParkedCall parked, SipRequest req) async {
    switch (req.method) {
      case 'BYE':
        _unpark(parked);
        parked.end.dialog.terminate();
        parked.end.store.remove(parked.end.dialog.id);
        _emitCallEvent(
          B2buaCallEnded(
            parked.aCallId,
            reason: parked.end.side == _Side.a
                ? B2buaEndReason.callerHangup
                : B2buaEndReason.calleeHangup,
          ),
        );
        return UasReply.ok();
      case 'INVITE' || 'UPDATE':
        return UasReply.status(488, 'Not Acceptable Here');
      case 'REFER':
        return UasReply.status(403, 'Forbidden');
      default:
        return UasReply.ok();
    }
  }

  static bool _isSdp(String? contentType) =>
      (contentType ?? '').toLowerCase().startsWith('application/sdp');

  /// [sdp] with every media direction set to [direction].
  static Uint8List _withDirection(
    Uint8List sdp,
    String? contentType,
    String direction,
  ) {
    if (sdp.isEmpty || !_isSdp(contentType)) return sdp;
    final text = utf8.decode(sdp, allowMalformed: true);
    final lines = const LineSplitter().convert(text);
    final out = <String>[];
    var inMedia = false;
    for (final line in lines) {
      if (RegExp(
        r'^a=(sendrecv|sendonly|recvonly|inactive)\s*$',
      ).hasMatch(line)) {
        continue;
      }
      if (line.startsWith('m=')) {
        if (inMedia) out.add('a=$direction');
        inMedia = true;
      }
      if (line.isNotEmpty) out.add(line);
    }
    if (inMedia) out.add('a=$direction');
    return Uint8List.fromList(utf8.encode('${out.join('\r\n')}\r\n'));
  }

  /// The dialog a Refer-To's `Replaces` names, from the B2BUA's side:
  /// `to-tag` is ours, `from-tag` the transferor's.
  static DialogId? _replacesOf(NameAddr referTo) {
    final raw =
        referTo.uri.headers['Replaces'] ?? referTo.uri.headers['replaces'];
    if (raw == null) return null;
    final parts = Uri.decodeComponent(raw).split(';');
    String? param(String name) => parts
        .skip(1)
        .map((p) => p.trim().split('='))
        .where((kv) => kv.length == 2 && kv[0].toLowerCase() == name)
        .map((kv) => kv[1])
        .firstOrNull;
    final toTag = param('to-tag');
    final fromTag = param('from-tag');
    if (toTag == null || fromTag == null) return null;
    return DialogId(
      callId: parts.first.trim(),
      localTag: toTag,
      remoteTag: fromTag,
    );
  }

  Future<bool> _blindTransfer(
    _BridgedCall bridge,
    _Transfer transfer,
    _Plan plan,
  ) async {
    final transferee = bridge.other(transfer.transferor);
    unawaited(_notifyTransferor(transfer, '100 Trying', done: false));
    final ct = transferee.lastContentType;
    final job = _InviteJob(
      pending: transfer.pending,
      aCallId: bridge.aCallId,
      body: await _maybeRewrite(
        _offHold(transferee.lastBody ?? Uint8List(0), ct),
        ct,
        bridge.aCallId,
        transferee.sentPhase,
      ),
      contentType: ct,
      isFork: true,
      provisional: (code, reason, {body, contentType}) {
        if (code == 180 && transfer.ringing++ == 0) {
          unawaited(_notifyTransferor(transfer, '180 Ringing', done: false));
        }
      },
      answer: (job, handle, fin) =>
          _completeTransfer(bridge, transfer, job, handle, fin),
    );
    final timeout = plan.timeout;
    final timer = timeout == null
        ? null
        : _scheduler.schedule(timeout, () {
            transfer.pending.timedOut = true;
            unawaited(transfer.pending.cancelAll(onError));
          });
    final UasReply result;
    try {
      result = await _hunt(job, plan.stages, staged: plan.staged);
    } finally {
      timer?.cancel();
    }
    if (result is UasStatusReply && result.isSuccess) return true;
    // Failed: the original call goes on (unless someone left).
    if (!identical(bridge.transfer, transfer)) return false;
    bridge.transfer = null;
    final code = result is UasStatusReply ? result.code : 500;
    await _notifyTransferor(transfer, '$code ${_reason(code)}', done: true);
    if (transfer.transferorGone) {
      _unbridge(bridge);
      _emitCallEvent(
        B2buaCallEnded(bridge.aCallId, reason: B2buaEndReason.terminated),
      );
      await _byeEnd(transferee);
    }
    return false;
  }

  /// The transfer target answered: re-INVITE the transferee towards it,
  /// swap it into the bridge, release the transferor.
  Future<UasReply> _completeTransfer(
    _BridgedCall bridge,
    _Transfer transfer,
    _InviteJob job,
    UacInviteHandle handle,
    SipResponse fin,
  ) async {
    try {
      await handle.ack();
    } catch (e, st) {
      onError?.call(e, st);
    }
    final dialog = handle.dialog;
    final transferor = transfer.transferor;
    final transferee = bridge.other(transferor);
    if (dialog == null) return UasReply.status(500, 'Server Internal Error');
    final target = _bEnd(dialog, handle.ctx.destination, side: transferor.side)
      ..remember(
        fin.bodyBytes(),
        fin.firstHeader('content-type')?.value().trim(),
      );
    if (!identical(bridge.transfer, transfer)) {
      // The transferee left meanwhile.
      await _byeEnd(target);
      return UasReply.status(487, 'Request Terminated');
    }
    if (!await _offerTo(bridge.aCallId, transferee, target)) {
      await _byeEnd(target);
      return UasReply.status(500, 'Server Internal Error');
    }
    _bridges.remove(transferor.dialog.id);
    if (identical(bridge.x, transferor)) {
      bridge.x = target;
    } else {
      bridge.y = target;
    }
    _bridges[target.dialog.id] = bridge;
    bridge.transfer = null;
    _emitCallEvent(
      B2buaCallTransferred(
        bridge.aCallId,
        callerReplaced: transferor.side == _Side.a,
        target: job.targetOf[handle],
      ),
    );
    await _releaseTransferor(transfer);
    return UasReply.ok();
  }

  /// Attended transfer: [bridge]'s transferee and [other]'s remaining
  /// party become one call (keeping [bridge]'s A-leg Call-ID); the
  /// transferor's ends of both calls are released.
  Future<void> _join(
    _BridgedCall bridge,
    _Transfer transfer,
    _BridgedCall other,
    _End otherTransferor,
  ) async {
    final transferee = bridge.other(transfer.transferor);
    final joined = other.other(otherTransferor);
    // The joining party takes the transferor's rewriter side.
    final target = joined.withSide(transfer.transferor.side);
    unawaited(_notifyTransferor(transfer, '100 Trying', done: false));
    // First the joiner gets the transferee's media, then the transferee
    // gets the joiner's answer.
    final ok =
        await _offerTo(bridge.aCallId, transferee, target, reInvite: true) &&
        identical(bridge.transfer, transfer);
    other.transfer = null;
    if (!ok) {
      if (identical(bridge.transfer, transfer)) bridge.transfer = null;
      await _notifyTransferor(
        transfer,
        '500 Server Internal Error',
        done: true,
      );
      return;
    }
    _unbridge(bridge);
    _unbridge(other);
    bridge.transfer = null;
    if (identical(bridge.x, transfer.transferor)) {
      bridge.x = target;
    } else {
      bridge.y = target;
    }
    _bridge(bridge);
    _emitCallEvent(
      B2buaCallTransferred(
        bridge.aCallId,
        callerReplaced: transfer.transferor.side == _Side.a,
        joinedCallId: other.aCallId,
      ),
    );
    _emitCallEvent(
      B2buaCallEnded(other.aCallId, reason: B2buaEndReason.transferred),
    );
    await Future.wait([_releaseTransferor(transfer), _byeEnd(otherTransferor)]);
  }

  /// Makes [from] and [to] talk: with [reInvite], [to] is first
  /// re-INVITEd with [from]'s last SDP (off hold); then [from] is
  /// re-INVITEd with [to]'s answer. Bodies pass the rewriter with each
  /// sender's phase under [aCallId]. `false` when a re-INVITE fails.
  Future<bool> _offerTo(
    String aCallId,
    _End from,
    _End to, {
    bool reInvite = false,
  }) async {
    if (reInvite) {
      final ct = from.lastContentType;
      final answer = await _reInvite(
        to,
        await _maybeRewrite(
          _offHold(from.lastBody ?? Uint8List(0), ct),
          ct,
          aCallId,
          from.sentPhase,
        ),
        ct,
      );
      if (answer == null) return false;
    }
    final ct = to.lastContentType;
    final offer = await _maybeRewrite(
      to.lastBody ?? Uint8List(0),
      ct,
      aCallId,
      to.sentPhase,
    );
    final answer = await _reInvite(from, offer, ct);
    if (answer == null) return false;
    // Let the rewriter (media anchor) learn the answer.
    await _maybeRewrite(
      answer.bodyBytes(),
      answer.firstHeader('content-type')?.value().trim(),
      aCallId,
      from.sentPhase,
    );
    return true;
  }

  /// Sends a re-INVITE to [end]; its 2xx (ACKed, remembered) or `null`.
  Future<SipResponse?> _reInvite(
    _End end,
    Uint8List body,
    String? contentType,
  ) async {
    try {
      final relayed = await _sendInviteOnDialog(
        transport: end.transport,
        manager: end.manager,
        dialog: end.dialog,
        localContact: end.localContact,
        destination: end.destination,
        body: body,
        contentType: contentType,
      );
      final fin = relayed.fin;
      if (fin.statusCode < 200 || fin.statusCode >= 300) return null;
      _refreshTargetFromResponse(end.dialog, fin);
      await _sendDialogAck(
        transport: end.transport,
        dialog: end.dialog,
        cseq: relayed.cseq,
        destination: end.destination,
      );
      end.remember(
        fin.bodyBytes(),
        fin.firstHeader('content-type')?.value().trim(),
      );
      return fin;
    } catch (e, st) {
      onError?.call(e, st);
      return null;
    }
  }

  Future<void> _releaseTransferor(_Transfer transfer) async {
    if (transfer.transferorGone) return;
    if (transfer.silent) {
      // Nobody waits on it: don't hold the outcome for its transaction.
      unawaited(_byeEnd(transfer.transferor));
      return;
    }
    await _notifyTransferor(transfer, '200 OK', done: true);
    await _byeEnd(transfer.transferor);
  }

  /// NOTIFY for the REFER's implicit subscription (RFC 3515 §2.4.4).
  Future<void> _notifyTransferor(
    _Transfer transfer,
    String status, {
    required bool done,
  }) async {
    if (transfer.transferorGone || transfer.silent) return;
    final end = transfer.transferor;
    try {
      await _sendInDialogNonInvite(
        transport: end.transport,
        manager: end.manager,
        dialog: end.dialog,
        localContact: end.localContact,
        destination: end.destination,
        method: 'NOTIFY',
        body: utf8.encode('SIP/2.0 $status\r\n'),
        contentType: 'message/sipfrag;version=2.0',
        extraHeaders: [
          const MapEntry('Event', 'refer'),
          MapEntry(
            'Subscription-State',
            done ? 'terminated;reason=noresource' : 'active;expires=60',
          ),
        ],
      );
    } catch (e, st) {
      onError?.call(e, st);
    }
  }

  /// [sdp] with every hold direction turned back into `sendrecv`: the
  /// transferee was usually held by the transferor, but its new party
  /// must hear it.
  static Uint8List _offHold(Uint8List sdp, String? contentType) {
    if (sdp.isEmpty || !(contentType ?? '').startsWith('application/sdp')) {
      return sdp;
    }
    final text = utf8
        .decode(sdp, allowMalformed: true)
        .replaceAllMapped(
          RegExp(r'^a=(sendonly|recvonly|inactive)\r?$', multiLine: true),
          (m) => 'a=sendrecv${m[0]!.endsWith('\r') ? '\r' : ''}',
        );
    return Uint8List.fromList(utf8.encode(text));
  }

  static String _reason(int code) => switch (code) {
    480 => 'Temporarily Unavailable',
    486 => 'Busy Here',
    487 => 'Request Terminated',
    603 => 'Decline',
    404 => 'Not Found',
    _ => code >= 500 ? 'Server Internal Error' : 'Failed',
  };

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
        MapEntry('branch', '$_magicCookie${_branchToken()}'),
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
  static String _randomBranchToken() {
    const alphabet = '0123456789abcdefghijklmnopqrstuvwxyz';
    return String.fromCharCodes([
      for (var i = 0; i < 16; i++)
        alphabet.codeUnitAt(_random.nextInt(alphabet.length)),
    ]);
  }

  static final NameAddr _defaultFrom = NameAddr.parse('<sip:b2bua@localhost>');

  static String _randomCallId() => '${_randomBranchToken()}${_randomBranchToken()}';
}

/// Which body-rewriter side a party occupies (its phases, and the media
/// anchor's tag). A transferred-in party takes the side of the party it
/// replaces.
enum _Side { a, b }

/// One party of a bridged call: its dialog with the B2BUA and how to
/// reach it.
final class _End {
  _End({
    required this.dialog,
    required this.transport,
    required this.manager,
    required this.localContact,
    required this.destination,
    required this.store,
    required this.side,
  });

  final Dialog dialog;
  final SipTransport transport;
  final TransactionManager manager;
  final NameAddr localContact;
  final Endpoint destination;
  final DialogStore store;
  final _Side side;

  /// The last session description this party sent (unrewritten).
  Uint8List? lastBody;
  String? lastContentType;

  void remember(Uint8List body, String? contentType) {
    if (body.isEmpty || contentType == null) return;
    lastBody = body;
    lastContentType = contentType;
  }

  /// The same party occupying another rewriter side.
  _End withSide(_Side side) => _End(
    dialog: dialog,
    transport: transport,
    manager: manager,
    localContact: localContact,
    destination: destination,
    store: store,
    side: side,
  )..remember(lastBody ?? Uint8List(0), lastContentType);

  /// The rewriter phase of an in-dialog body this party sent.
  B2buaBodyPhase get sentPhase => side == _Side.a
      ? B2buaBodyPhase.aReinviteToB
      : B2buaBodyPhase.bReinviteToA;
}

/// An answered call: two parties, keyed by the original A-leg Call-ID.
final class _BridgedCall {
  _BridgedCall(this.aCallId, this.x, this.y);

  final String aCallId;
  _End x;
  _End y;

  _End endOf(DialogId id) => x.dialog.id == id ? x : y;
  _End other(_End end) => identical(end, x) ? y : x;

  /// A transfer in progress, started by a REFER from one party.
  _Transfer? transfer;
}

final class _Transfer {
  _Transfer(this.transferor, {this.silent = false});

  final _End transferor;

  /// Made by the PBX ([B2bua.redirect], [B2bua.park]), not by a REFER:
  /// the transferor gets no NOTIFYs.
  final bool silent;
  final _PendingInvite pending = _PendingInvite();

  /// The transferor hung up before the transfer finished.
  bool transferorGone = false;
  int ringing = 0;
}

/// How to dial a route, fork or hunt.
final class _Plan {
  _Plan(
    this.stages,
    this.timeout, {
    required this.isFork,
    required this.staged,
  });

  final List<B2buaHuntStage> stages;
  final Duration? timeout;
  final bool isFork;
  final bool staged;
}

/// A parked call: [end] waits alone; [freeSide] is the side whoever
/// connects next takes.
final class _ParkedCall {
  _ParkedCall(this.aCallId, this.end, this.freeSide);

  final String aCallId;
  final _End end;
  final _Side freeSide;

  /// A [B2bua.ringBack] in progress.
  _PendingInvite? ringBack;
}

/// B-leg attempts for one unanswered A-leg INVITE.
final class _PendingInvite {
  final Set<UacInviteHandle> handles = <UacInviteHandle>{};

  /// The caller CANCELled, or [B2bua.cancelPending] was called.
  var cancelled = false;

  /// The overall ring timeout expired.
  var timedOut = false;

  /// Another INVITE picked the call up ([B2buaPickup]).
  var pickedUp = false;

  bool get stopped => cancelled || timedOut || pickedUp;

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
    required this.pending,
    required this.aCallId,
    required this.body,
    required this.contentType,
    required this.isFork,
    required this.provisional,
    required this.answer,
    this.legCallId,
  });

  final _PendingInvite pending;

  /// The Call-ID every leg uses (all devices of an originated call's
  /// first party); a fresh one per leg when `null`.
  final String? legCallId;
  final String aCallId;
  final Uint8List body;
  final String? contentType;
  final bool isFork;

  /// Relays a B-leg provisional (180, 183) to whoever waits, with its
  /// [body] when it has one (early media).
  final void Function(
    int code,
    String reason, {
    Uint8List? body,
    String? contentType,
  })
  provisional;

  /// Provisionals relayed so far, in order; the 200 waits for them.
  Future<void> provisionalsSent = Future<void>.value();

  /// The last early-media answer: B's body, its Content-Type, and the
  /// rewritten body sent to A.
  (Uint8List, String?, Uint8List)? earlyAnswer;

  /// Takes the winning 2xx; its reply ends the hunt.
  final Future<UasReply> Function(
    _InviteJob job,
    UacInviteHandle handle,
    SipResponse fin,
  )
  answer;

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

  /// The ringing A-leg, for [B2buaPickup] (unset for transfers).
  ({UasInviteContext ctx, Endpoint source, Uint8List body})? caller;

  /// A 2xx or a pickup took the call; anything later is released.
  bool claimed = false;

  /// Completed with the caller's 200 when the call is picked up.
  final Completer<UasReply> pickedUp = Completer<UasReply>();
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
