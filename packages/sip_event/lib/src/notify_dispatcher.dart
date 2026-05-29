import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'event_header.dart';
import 'notify_composer.dart';
import 'presence_agent.dart';
import 'subscription.dart';
import 'subscription_state.dart';

/// Dialog-shaped inputs that the NOTIFY composer needs but the
/// [Subscription] record alone does not carry (Via / Contact / route
/// target). The application is expected to populate these from its
/// dialog layer; for a stand-alone notifier the values are usually
/// derived from the inbound SUBSCRIBE.
@immutable
final class NotifyDialog {
  const NotifyDialog({
    required this.targetUri,
    required this.via,
    required this.localAddress,
    required this.remoteAddress,
    required this.contact,
    this.maxForwards = 70,
  });

  final SipUri targetUri;
  final ViaHeader via;
  final NameAddr localAddress;
  final NameAddr remoteAddress;
  final NameAddr contact;
  final int maxForwards;
}

/// Look up the dialog state for a given subscription. Return `null`
/// to skip dispatch for that subscription (e.g. transport is gone).
typedef NotifyDialogLookup =
    FutureOr<NotifyDialog?> Function(Subscription subscription);

/// Push NOTIFY bytes onto a transport. Implementations should resolve
/// [target] to a destination via DNS/NAPTR if needed.
typedef NotifyTransport = Future<void> Function(Uint8List wire, SipUri target);

/// Outcome of a single dispatch attempt.
@immutable
final class NotifyDispatchResult {
  const NotifyDispatchResult({
    required this.subscription,
    required this.sent,
    this.skippedReason,
  });

  final Subscription subscription;
  final bool sent;

  /// `null` on success; one of `'no-dialog'` (lookup returned null),
  /// `'subscription-gone'` (cseq bump failed), or `'transport-error'`
  /// (callback threw — exception is re-thrown after recording).
  final String? skippedReason;
}

/// Glue between a [PresenceAgent] fan-out plan and the wire: for
/// each fan-out entry, resolve the dialog state, build a NOTIFY via
/// [NotifyComposer], and hand the bytes to a [NotifyTransport].
final class NotifyDispatcher {
  NotifyDispatcher({
    required this.composer,
    required this.dialogLookup,
    required this.transport,
  });

  final NotifyComposer composer;
  final NotifyDialogLookup dialogLookup;
  final NotifyTransport transport;

  /// Dispatch a single fan-out entry.
  Future<NotifyDispatchResult> dispatch({
    required PresenceFanoutEntry entry,
    required EventHeader event,
    required SubscriptionStateHeader state,
  }) async {
    final dlg = await dialogLookup(entry.subscription);
    if (dlg == null) {
      return NotifyDispatchResult(
        subscription: entry.subscription,
        sent: false,
        skippedReason: 'no-dialog',
      );
    }
    final msg = await composer.compose(
      subscriptionId: entry.subscription.id,
      targetUri: dlg.targetUri,
      via: dlg.via,
      localAddress: dlg.localAddress,
      remoteAddress: dlg.remoteAddress,
      contact: dlg.contact,
      event: event,
      state: state,
      body: entry.state.body,
      contentType: entry.state.contentType,
      maxForwards: dlg.maxForwards,
    );
    if (msg == null) {
      return NotifyDispatchResult(
        subscription: entry.subscription,
        sent: false,
        skippedReason: 'subscription-gone',
      );
    }
    await transport(msg.wire, dlg.targetUri);
    return NotifyDispatchResult(subscription: entry.subscription, sent: true);
  }

  /// Dispatch every entry in [plan] sequentially. Returns the list
  /// of per-entry results in the same order. A transport throw
  /// short-circuits the loop.
  Future<List<NotifyDispatchResult>> dispatchAll(
    List<PresenceFanoutEntry> plan, {
    required EventHeader event,
    required SubscriptionStateHeader state,
  }) async {
    final out = <NotifyDispatchResult>[];
    for (final e in plan) {
      out.add(await dispatch(entry: e, event: event, state: state));
    }
    return out;
  }
}
