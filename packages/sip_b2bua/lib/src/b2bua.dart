import 'dart:async';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:sip_uas/sip_uas.dart';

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
/// The B2BUA owns both legs end-to-end: it builds and starts its own
/// [TransactionalUasRunner] (A-leg ingress) and
/// [TransactionalUacRunner] (B-leg egress) so it can wire the INVITE
/// handler at construction time.
///
/// Bridging implemented in this minimal version:
///   * A-leg INVITE → [routeInvite] → 100 Trying on A-leg → fresh
///     INVITE on the B-leg.
///   * B-leg provisional (>100, <200) → mirrored status/reason on A.
///   * B-leg 2xx → end-to-end ACK on the B-leg, then 200 OK on the
///     A-leg with the B-leg's response body and Content-Type.
///   * B-leg non-2xx final → status/reason mirrored on the A-leg.
///   * No route → 404 on the A-leg.
///   * B-leg setup / transport failure → 500 on the A-leg.
///
/// Out of scope (follow-up phase): BYE / CANCEL bridging, re-INVITE
/// bridging, mid-dialog requests, header / body rewriting hooks.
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
    uac = TransactionalUacRunner(
      transport: bTransport,
      localContact: bLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      dialogStore: _bDialogStore,
      onError: onError,
    );
    uas = TransactionalUasRunner(
      transport: aTransport,
      dialogStore: _aDialogStore,
      localContact: aLocalContact,
      scheduler: _scheduler,
      timers: _timers,
      onInvite: _onInvite,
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

  late final TransactionalUasRunner uas;
  late final TransactionalUacRunner uac;

  var _started = false;
  var _stopped = false;

  Future<void> start() async {
    if (_started) throw StateError('B2bua already started');
    if (_stopped) throw StateError('B2bua already stopped');
    _started = true;
    uac.start();
    await uas.start();
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await uas.stop();
    await uac.stop();
  }

  Future<UasReply> _onInvite(
    InboundSipMessage inbound,
    UasInviteContext ctx,
  ) async {
    final inviteReq = inbound.message as SipRequest;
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

    // 100 Trying on the A-leg so the caller stops INVITE retransmits.
    try {
      await ctx.sendProvisional(UasReply.trying());
    } catch (e, st) {
      onError?.call(e, st);
    }

    // Body / Content-Type mirrored verbatim — opaque transport for
    // SDP / SDPng / whatever.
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
      bHandle = await uac.invite(outReq, route.destination);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    }

    // Relay B-leg provisional responses to the A-leg. 100 is filtered
    // (the UAS already sent its own) and >=200 is the final path.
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
        final ct = fin.firstHeader('content-type')?.value().trim();
        return UasReply.ok(body: fin.bodyBytes(), contentType: ct);
      }
      return UasReply.status(code, fin.reasonPhrase);
    } catch (e, st) {
      onError?.call(e, st);
      return UasReply.status(500, 'Server Internal Error');
    } finally {
      await sub.cancel();
    }
  }

  static final NameAddr _defaultFrom =
      NameAddr.parse('<sip:b2bua@localhost>');
}
