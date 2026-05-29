import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'event_header.dart';
import 'subscription.dart';
import 'subscription_state.dart';
import 'subscription_store.dart';

/// Builder for RFC 6665 §4.2.2 NOTIFY requests.
///
/// The composer is intentionally NOT a full dialog implementation —
/// leg 1 of P32 stays out of the dialog layer. The caller supplies
/// the dialog-shaped inputs (Via, Contact, target URI, AOR URIs) and
/// the composer emits the wire bytes plus a refreshed [Subscription]
/// with its `localCseq` bumped via [SubscriptionStore.bumpCseq].
@immutable
final class NotifyMessage {
  const NotifyMessage({
    required this.wire,
    required this.cseq,
    required this.subscription,
  });

  /// Serialised NOTIFY ready for the transport to write.
  final Uint8List wire;

  /// CSeq number assigned to this NOTIFY.
  final int cseq;

  /// Subscription record after the CSeq bump.
  final Subscription subscription;
}

final class NotifyComposer {
  NotifyComposer({required this.store});

  final SubscriptionStore store;

  /// Compose a NOTIFY against [subscriptionId]. Returns `null` if the
  /// subscription has been swept out of the store between the caller
  /// looking it up and asking us to compose.
  Future<NotifyMessage?> compose({
    required SubscriptionId subscriptionId,
    required SipUri targetUri,
    required ViaHeader via,
    required NameAddr localAddress,
    required NameAddr remoteAddress,
    required NameAddr contact,
    required EventHeader event,
    required SubscriptionStateHeader state,
    Uint8List? body,
    String? contentType,
    int maxForwards = 70,
  }) async {
    final cseq = await store.bumpCseq(subscriptionId);
    if (cseq == null) return null;
    final sub = await store.getById(subscriptionId);
    if (sub == null) return null;

    final sb = StringBuffer()
      ..write('NOTIFY ')
      ..write(targetUri.toString())
      ..write(' SIP/2.0\r\n')
      ..write('Via: ')
      ..write(via.toString())
      ..write('\r\n')
      ..write('Max-Forwards: ')
      ..write(maxForwards)
      ..write('\r\n')
      ..write('From: ')
      ..write(localAddress.toString())
      ..write('\r\n')
      ..write('To: ')
      ..write(remoteAddress.toString())
      ..write('\r\n')
      ..write('Call-ID: ')
      ..write(subscriptionId.callId)
      ..write('\r\n')
      ..write('CSeq: ')
      ..write(cseq)
      ..write(' NOTIFY\r\n')
      ..write('Contact: ')
      ..write(contact.toString())
      ..write('\r\n')
      ..write('Event: ')
      ..write(event.toString())
      ..write('\r\n')
      ..write('Subscription-State: ')
      ..write(state.toString())
      ..write('\r\n');
    if (body != null && body.isNotEmpty) {
      sb
        ..write('Content-Type: ')
        ..write(contentType ?? 'application/octet-stream')
        ..write('\r\n')
        ..write('Content-Length: ')
        ..write(body.length)
        ..write('\r\n\r\n');
    } else {
      sb.write('Content-Length: 0\r\n\r\n');
    }

    final headerBytes = utf8.encode(sb.toString());
    final Uint8List wire;
    if (body == null || body.isEmpty) {
      wire = Uint8List.fromList(headerBytes);
    } else {
      wire = Uint8List(headerBytes.length + body.length)
        ..setRange(0, headerBytes.length, headerBytes)
        ..setRange(headerBytes.length, headerBytes.length + body.length, body);
    }
    return NotifyMessage(wire: wire, cseq: cseq, subscription: sub);
  }
}
