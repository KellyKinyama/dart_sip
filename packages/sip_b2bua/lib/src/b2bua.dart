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
typedef B2buaRouteFn = FutureOr<B2buaRoute?> Function(
  InboundSipMessage inbound,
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
///   * No route → 404 on the A-leg; setup / transport failure → 500.
///
/// Out of scope (follow-up phase): callee-initiated CANCEL bridging
/// before INVITE is answered (in practice the B-leg INVITE absorbs
/// the cancel via its 487 final, which is already mirrored),
/// re-INVITE / UPDATE bridging, OPTIONS keep-alive, TCP / TLS.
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
  })  : _aDialogStore = aDialogStore ?? InMemoryDialogStore(),
        _bDialogStore = bDialogStore ?? InMemoryDialogStore(),
        _scheduler = scheduler,
        _timers = timers {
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
    final contentType =
        inviteReq.firstHeader('content-type')?.value().trim();
    final outReq = OutboundRequest(
      method: 'INVITE',
      requestUri: route.requestUri,
      from: route.from ?? b2buaFrom ?? _defaultFrom,
      to: route.to,
      body: body,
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
      ctx.sendProvisional(
        UasReply.status(code, rsp.reasonPhrase),
      ).catchError((Object e, StackTrace st) {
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
        return UasReply.ok(body: fin.bodyBytes(), contentType: ct);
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
    if (req.method != 'BYE') {
      return UasReply.status(405, 'Method Not Allowed');
    }
    final bridge = _takeBridgeByADialog(aDialog.id);
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    try {
      final fin = await _sendByeOnDialog(
        transport: bTransport,
        manager: bUac.manager,
        dialog: bridge.bDialog,
        localContact: bLocalContact,
        destination: bridge.bDestination,
      );
      if (fin.statusCode >= 200 && fin.statusCode < 300) {
        bridge.bDialog.terminate();
        _bDialogStore.remove(bridge.bDialog.id);
      }
      return UasReply.status(fin.statusCode, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }
  }

  // ---------------- A-leg non-dialog (caller-initiated CANCEL) -------

  Future<UasReply> _onALegNonDialog(InboundSipMessage inbound) async {
    final req = inbound.message as SipRequest;
    if (req.method != 'CANCEL') {
      return UasReply.status(405, 'Method Not Allowed');
    }
    final callId = req.callId;
    final bHandle =
        callId == null ? null : _pendingByACallId[callId];
    if (bHandle == null) {
      return UasReply.status(
        481,
        'Call/Transaction Does Not Exist',
      );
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
    if (req.method != 'BYE') {
      return UasReply.status(405, 'Method Not Allowed');
    }
    final bridge = _takeBridgeByBDialog(bDialog.id);
    if (bridge == null) {
      return UasReply.status(481, 'Call/Transaction Does Not Exist');
    }
    try {
      final fin = await _sendByeOnDialog(
        transport: aTransport,
        manager: aUas.manager,
        dialog: bridge.aDialog,
        localContact: aLocalContact,
        destination: bridge.aDestination,
      );
      if (fin.statusCode >= 200 && fin.statusCode < 300) {
        bridge.aDialog.terminate();
        _aDialogStore.remove(bridge.aDialog.id);
      }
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

  // ---------------- BYE sender ----------------

  Future<SipResponse> _sendByeOnDialog({
    required SipTransport transport,
    required TransactionManager manager,
    required Dialog dialog,
    required NameAddr localContact,
    required Endpoint destination,
  }) async {
    final sentBy = transport.localEndpoint;
    final via = ViaHeader(
      protocolName: 'SIP',
      protocolVersion: '2.0',
      transport: sentBy.protocol.token,
      host: sentBy.address.address,
      port: sentBy.port,
      params: SipParams.fromEntries(<MapEntry<String, String?>>[
        MapEntry('branch', '$_magicCookie${_freshToken(7)}'),
      ]),
    );
    final bytes = dialog.buildRequest(
      method: 'BYE',
      via: via,
      contact: localContact,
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
          completer.completeError(
            StateError('BYE timed out (Timer F)'),
          );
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

  static int _tokenCounter = 0;
  static String _freshToken(int len) {
    final n = ++_tokenCounter;
    final ts = DateTime.now().microsecondsSinceEpoch;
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

  static final NameAddr _defaultFrom =
      NameAddr.parse('<sip:b2bua@localhost>');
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
