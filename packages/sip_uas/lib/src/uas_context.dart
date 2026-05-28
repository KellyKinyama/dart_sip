import 'dart:async';

import 'package:meta/meta.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';

import 'uas_reply.dart';

/// Context handed to a [UasInviteHandler]. Exposes the early [Dialog]
/// the runner constructed for this INVITE and lets the handler push
/// provisional (1xx) responses while still inside the handler body.
///
/// The constructor is `@internal`; runners construct it themselves
/// and inject the per-runner provisional-send strategy (plain
/// transport.send for `UasRunner`, server-tx-routed sendResponse for
/// `TransactionalUasRunner`).
final class UasInviteContext {
  @internal
  UasInviteContext.internal({
    required this.dialog,
    required Future<void> Function(UasReply) sendProvisional,
  }) : _send = sendProvisional;

  /// The early [Dialog] the runner constructed for this INVITE.
  /// Mutations (target refresh, etc.) are visible to subsequent
  /// in-dialog requests.
  final Dialog dialog;

  final Future<void> Function(UasReply) _send;

  /// Send a provisional (1xx) response now.
  Future<void> sendProvisional(UasReply reply) async {
    if (reply is! UasStatusReply || !reply.isProvisional) {
      throw ArgumentError.value(
        reply,
        'reply',
        'sendProvisional accepts only 1xx UasStatusReply',
      );
    }
    await _send(reply);
  }
}

/// Signature for the INVITE handler. The runner has already minted a
/// local tag and constructed a (still early) [Dialog] for the request.
typedef UasInviteHandler = FutureOr<UasReply> Function(
  InboundSipMessage inbound,
  UasInviteContext ctx,
);

/// Signature for an in-dialog request handler (BYE / INFO / MESSAGE /
/// UPDATE / re-INVITE …). The runner has already located the matching
/// [Dialog] and validated the CSeq.
typedef UasInDialogHandler = FutureOr<UasReply> Function(
  Dialog dialog,
  InboundSipMessage inbound,
);

/// Signature for non-dialog requests (OPTIONS, REGISTER bridge, …)
/// that arrive on the transport.
typedef UasNonDialogHandler = FutureOr<UasReply> Function(
  InboundSipMessage inbound,
);

/// Signature for ACK on a 2xx INVITE (RFC 3261 §17.2.1 — end-to-end,
/// no response). Optional.
typedef UasAckHandler = FutureOr<void> Function(
  Dialog dialog,
  InboundSipMessage inbound,
);
