import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

/// Server-side transaction-matching key, per RFC 3261 §17.2.3.
///
/// Phase 4 only supports RFC 3261-compliant senders (top Via branch
/// starts with `z9hG4bK`). Legacy RFC 2543 matching is intentionally
/// not implemented.
@immutable
final class TransactionKey {
  const TransactionKey({
    required this.branch,
    required this.sentByHost,
    required this.sentByPort,
    required this.method,
  });

  final String branch;
  final String sentByHost;
  final int sentByPort;

  /// CSeq method. ACK matching an INVITE server transaction uses
  /// `INVITE` here (per §17.2.3).
  final String method;

  /// Build a server-side key from a parsed inbound request.
  ///
  /// Returns `null` if the request is not RFC 3261 compliant (no
  /// magic-cookie branch); the caller should fall through to its
  /// own non-matching path (or drop).
  static TransactionKey? forRequest(SipRequest req) {
    final vias = req.parseVias();
    if (vias.isEmpty) return null;
    final top = vias.first;
    final branch = top.branch;
    if (branch == null || !branch.startsWith('z9hG4bK')) return null;
    final cseqHeader = req.firstHeader('cseq');
    if (cseqHeader == null) return null;
    final cseq = CSeqHeader.parse(cseqHeader.value());
    // ACK to non-2xx matches the INVITE server tx (§17.2.3).
    final method = cseq.method == 'ACK' ? 'INVITE' : cseq.method;
    return TransactionKey(
      branch: branch,
      sentByHost: top.host,
      sentByPort: top.port ?? _defaultPortFor(top.transport),
      method: method,
    );
  }

  /// Build a client-side matching key from a response. The client
  /// transaction must have been registered under this same key.
  static TransactionKey? forResponse(
    SipResponse resp, {
    required String sentByHost,
    required int sentByPort,
  }) {
    final vias = resp.parseVias();
    if (vias.isEmpty) return null;
    final top = vias.first;
    final branch = top.branch;
    if (branch == null || !branch.startsWith('z9hG4bK')) return null;
    final cseqHeader = resp.firstHeader('cseq');
    if (cseqHeader == null) return null;
    final cseq = CSeqHeader.parse(cseqHeader.value());
    return TransactionKey(
      branch: branch,
      sentByHost: sentByHost,
      sentByPort: sentByPort,
      method: cseq.method,
    );
  }

  static int _defaultPortFor(String transport) {
    switch (transport.toUpperCase()) {
      case 'TLS':
        return 5061;
      case 'WSS':
        return 443;
      case 'WS':
        return 80;
      default:
        return 5060;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is TransactionKey &&
      other.branch == branch &&
      other.sentByHost == sentByHost &&
      other.sentByPort == sentByPort &&
      other.method == method;

  @override
  int get hashCode => Object.hash(branch, sentByHost, sentByPort, method);

  @override
  String toString() =>
      'TransactionKey($method @ $sentByHost:$sentByPort / $branch)';
}
