import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'endpoint.dart';

/// A SIP message that has been received from the wire and parsed.
///
/// Carries the source and local endpoints so higher layers can implement
/// symmetric response routing (RFC 3581) without re-deriving them.
@immutable
final class InboundSipMessage {
  const InboundSipMessage({
    required this.message,
    required this.source,
    required this.local,
    required this.receivedAt,
  });

  final SipMessage message;

  /// Where the datagram came from (IP + port + protocol).
  final Endpoint source;

  /// Which local listener it arrived on.
  final Endpoint local;

  final DateTime receivedAt;

  /// Whether this is a request (vs. a response).
  bool get isRequest => message is SipRequest;

  /// Size of the raw message in bytes (header block + body).
  int get sizeBytes => message.buffer.length;
}
