import 'dart:async';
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

/// The B-leg target the [B2bua] should dial in response to an inbound
/// A-leg INVITE. Returned by a [B2buaRouteFn]; `null` means "no route
/// — reject the A-leg INVITE with 404".
@immutable
final class B2buaRoute {
  const B2buaRoute({
    required this.destination,
    required this.requestUri,
    required this.to,
    this.from,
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
}

/// Route resolver: maps an inbound A-leg INVITE to a B-leg target.
typedef B2buaRouteFn =
    FutureOr<B2buaRoute?> Function(InboundSipMessage inbound);

/// Which side of a B2BUA dialog a body belongs to.
enum B2buaBodyPhase {
  /// Initial INVITE body being forwarded from leg-A to leg-B.
  aOfferToB,

  /// B-leg's 2xx INVITE response body, being returned to leg-A.
  bAnswerToA,

  /// A-leg-initiated re-INVITE / UPDATE body (toward B), and the
  /// answering body coming back from B.
  aReinviteToB,

  /// B-leg-initiated re-INVITE / UPDATE body (toward A), and the
  /// answering body coming back from A.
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
///
/// Out of scope (follow-up phase): callee-initiated CANCEL bridging
/// before INVITE is answered (in practice the B-leg INVITE absorbs
/// the cancel via its 487 final, which is already mirrored),
/// target-refresh from response Contact, OPTIONS keep-alive,
/// TCP / TLS.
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
    Clock clock = const SystemClock(),
    this.b2buaFrom,
    this.onError,
    this.bodyRewriter,
  }) : _aDialogStore = aDialogStore ?? InMemoryDialogStore(),
       _bDialogStore = bDialogStore ?? InMemoryDialogStore(),
       _scheduler = scheduler,
       _timers = timers,
       _clock = clock {
    aUac = TransactionalUacRunner(
      transport: aTransport,
      localContact: aLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _aDialogStore,
      onError: onError,
    );
    bUac = TransactionalUacRunner(
      transport: bTransport,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _bDialogStore,
      onError: onError,
    );
    aUas = TransactionalUasRunner(
      transport: aTransport,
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
      transport: bTransport,
      dialogStore: _bDialogStore,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      onInDialogRequest: _onBLegInDialog,
      onError: onError,
    );
  }

  final SipTransport aTransport;
  final SipTransport bTransport;
  final NameAddr aLocalContact;
  final NameAddr bLocalContact;
  final B2buaRouteFn routeInvite;
  final NameAddr? b2buaFrom;
  final void Function(Object error, StackTrace stack)? onError;
  final B2buaBodyRewriter? bodyRewriter;

  final DialogStore _aDialogStore;
  final DialogStore _bDialogStore;
  final Scheduler _scheduler;
  final SipTimers _timers;
  final Clock _clock;

  late final TransactionalUasRunner aUas;
  late final TransactionalUasRunner bUas;
  late final TransactionalUacRunner aUac;
  late final TransactionalUacRunner bUac;

  /// Back-compat alias for `aUas` (was the only UAS pre-Phase 22).
  TransactionalUasRunner get uas => aUas;

  /// Back-compat alias for `bUac` (was the only UAC pre-Phase 22).
  TransactionalUacRunner get uac => bUac;

  // In-progress A-leg INVITEs, keyed by A-leg Call-ID. Lets CANCEL
  // on the A-leg find the matching B-leg INVITE handle.
  final Map<String, UacInviteHandle> _pendingByACallId = {};

  // Confirmed bridges, keyed by both A-side and B-side DialogId.
  // Lets a mid-dialog BYE from either leg find its peer.
  final Map<DialogId, _BridgedCall> _confirmedByADialogId = {};
  final Map<DialogId, _BridgedCall> _confirmedByBDialogId = {};

  var _started = false;
  var _stopped = false;

  Future<void> start() async {
    if (_started) throw StateError('B2bua already started');
    if (_stopped) throw StateError('B2bua already stopped');
    _started = true;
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
  }

  // ---------------- A-leg INVITE handler ----------------

  Future<UasReply> _onAInvite(
    InboundSipMessage inbound,
    UasInviteContext ctx,
  ) async {
    final inviteReq = inbound.message as SipRequest;
    final aCallId = inviteReq.callId!;
    final aDestination = inbound.source;
    final B2buaRoute? route;
    try {
      route = await routeInvite(inbound);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
    if (route == null) {
      return UasReply.status(404, 'Not Found');
    }

    try {
      await ctx.sendProvisional(UasReply.trying());
    } catch (e, st) {
      onError?.call(e, st);
    }

    final body = inviteReq.bodyBytes();
    final contentType = inviteReq.firstHeader('content-type')?.value().trim();
    final rewrittenBody = await _maybeRewrite(
      body,
      contentType,
      aCallId,
      B2buaBodyPhase.aOfferToB,
    );
    final outReq = OutboundRequest(
      method: 'INVITE',
      requestUri: route.requestUri,
      from: route.from ?? b2buaFrom ?? _defaultFrom,
      to: route.to,
      body: rewrittenBody,
      contentType: contentType,
    );

    final UacInviteHandle bHandle;
    try {
      bHandle = await bUac.invite(outReq, route.destination);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
    _pendingByACallId[aCallId] = bHandle;

    final sub = bHandle.responses.listen((rsp) {
      final code = rsp.statusCode;
      if (code <= 100 || code >= 200) return;
      ctx.sendProvisional(UasReply.status(code, rsp.reasonPhrase)).catchError((
        Object e,
        StackTrace st,
      ) {
        onError?.call(e, st);
      });
    });

    try {
      final fin = await bHandle.finalResponse;
      final code = fin.statusCode;
      if (code >= 200 && code < 300) {
        try {
          await bHandle.ack();
        } catch (e, st) {
          onError?.call(e, st);
        }
        final bDialog = bHandle.dialog;
        if (bDialog != null) {
          final bridge = _BridgedCall(
            aDialog: ctx.dialog,
            bDialog: bDialog,
            aDestination: aDestination,
            bDestination: bHandle.ctx.destination,
          );
          _confirmedByADialogId[ctx.dialog.id] = bridge;
          _confirmedByBDialogId[bDialog.id] = bridge;
        }
        final ct = fin.firstHeader('content-type')?.value().trim();
        final answerBody = await _maybeRewrite(
          fin.bodyBytes(),
          ct,
          aCallId,
          B2buaBodyPhase.bAnswerToA,
        );
        return UasReply.ok(body: answerBody, contentType: ct);
      }
      return UasReply.status(code, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    } finally {
      _pendingByACallId.remove(aCallId);
      await sub.cancel();
    }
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
    final bHandle = callId == null ? null : _pendingByACallId[callId];
    if (bHandle == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    try {
      await bHandle.cancel();
    } catch (e, st) {
      onError?.call(e, st);
    }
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
    if (isAtoB) {
      _takeBridgeByADialog(localDialog.id);
    } else {
      _takeBridgeByBDialog(localDialog.id);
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
    final phase = isAtoB
        ? B2buaBodyPhase.aReinviteToB
        : B2buaBodyPhase.bReinviteToA;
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
          phase,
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
    final phase = isAtoB
        ? B2buaBodyPhase.aReinviteToB
        : B2buaBodyPhase.bReinviteToA;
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
            phase,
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
        MapEntry('branch', '$_magicCookie${_freshToken(7, _clock)}'),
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

  static int _tokenCounter = 0;
  static String _freshToken(int len, Clock clock) {
    final n = ++_tokenCounter;
    final ts = clock.now().microsecondsSinceEpoch;
    final raw = '$ts-$n'.codeUnits;
    final sb = StringBuffer();
    for (var i = 0; i < raw.length && sb.length < len; i++) {
      final c = raw[i];
      if ((c >= 0x30 && c <= 0x39) ||
          (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A)) {
        sb.writeCharCode(c);
      }
    }
    while (sb.length < len) {
      sb.write('x');
    }
    return sb.toString();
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
