import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

/// Application-level description of a request that the UAC layer will
/// build, stamp transaction state onto, and send. Fields the runner
/// owns (top Via, Call-ID generation, From-tag) may be left absent and
/// will be filled in.
@immutable
final class OutboundRequest {
  const OutboundRequest({
    required this.method,
    required this.requestUri,
    required this.from,
    required this.to,
    this.callId,
    this.cseq = 1,
    this.contact,
    this.body = const [],
    this.contentType,
    this.maxForwards = 70,
    this.extraHeaders = const [],
  });

  /// Method token (e.g. `INVITE`, `OPTIONS`). Case-insensitive — the
  /// runner uppercases before serialising.
  final String method;

  /// Request-URI of the initial request (RFC 3261 §8.1.1.1).
  final SipUri requestUri;

  /// From address. If the supplied [NameAddr] carries no `tag`
  /// parameter the runner mints one before sending (§19.3 / §8.1.1.3).
  final NameAddr from;

  /// To address. For initial out-of-dialog requests this MUST NOT
  /// carry a tag (§8.1.1.2).
  final NameAddr to;

  /// Optional Call-ID override. If null the runner generates a globally
  /// unique value (§8.1.1.4).
  final String? callId;

  /// Initial CSeq sequence number (§8.1.1.5). Defaults to 1.
  final int cseq;

  /// Optional Contact header (§8.1.1.8). For INVITE the runner
  /// substitutes its own `localContact` when this is null.
  final NameAddr? contact;

  final List<int> body;
  final String? contentType;
  final int? maxForwards;
  final List<MapEntry<String, String>> extraHeaders;
}
