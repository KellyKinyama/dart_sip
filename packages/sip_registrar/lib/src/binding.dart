import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// One row in the location service: a single Contact registered under
/// an Address-Of-Record (AOR).
///
/// Bindings are keyed by `(aor, contactUriKey)` where `contactUriKey`
/// is the canonical scheme://user@host:port form (params and headers
/// stripped) of the registered Contact URI, used for binding
/// comparison per RFC 3261 §19.1.4 in its simplified, identity-form
/// flavor sufficient for §10.3 matching.
@immutable
final class Binding {
  const Binding({
    required this.aor,
    required this.contactUriKey,
    required this.contact,
    required this.callId,
    required this.cseq,
    required this.expiresAt,
    this.q,
    this.source,
  });

  /// Canonical AOR string, e.g. `sip:alice@example.com`.
  final String aor;

  /// Canonical Contact URI used as the binding key.
  final String contactUriKey;

  /// Original Contact value as registered (preserves display name and
  /// URI parameters). Used when echoing bindings back in 200 OK.
  final NameAddr contact;

  final String callId;
  final int cseq;

  /// Absolute expiry instant.
  final DateTime expiresAt;

  /// `q` parameter value (preference) or `null`.
  final double? q;

  /// Where the REGISTER came from: transport, source address and port.
  /// Reaching the device through this flow (rather than the Contact URI)
  /// works behind NAT and is the only way to reach WebSocket clients
  /// (RFC 5626 §5.2, RFC 7118 §5). `null` for bindings created without
  /// the inbound context.
  final Endpoint? source;

  /// Seconds remaining until [expiresAt] given [now]. Clamped to >= 0.
  int expiresInSeconds(DateTime now) {
    final secs = expiresAt.difference(now).inSeconds;
    return secs < 0 ? 0 : secs;
  }

  Binding copyWith({
    String? callId,
    int? cseq,
    DateTime? expiresAt,
    NameAddr? contact,
    double? q,
    Endpoint? source,
  }) => Binding(
    aor: aor,
    contactUriKey: contactUriKey,
    contact: contact ?? this.contact,
    callId: callId ?? this.callId,
    cseq: cseq ?? this.cseq,
    expiresAt: expiresAt ?? this.expiresAt,
    q: q ?? this.q,
    source: source ?? this.source,
  );

  @override
  String toString() =>
      'Binding($aor → $contactUriKey expires=$expiresAt cseq=$cseq)';
}

/// Compute the canonical binding key for a Contact URI.
///
/// We deliberately use `scheme:[user@]host[:port]` (default ports
/// resolved per scheme) and ignore URI params and headers. This is a
/// pragmatic subset of §19.1.4: two registrations of the same user
/// on the same host:port collapse into one binding even if one
/// advertises `;transport=tcp` and the other doesn't.
String canonicalContactKey(SipUri uri) {
  final port = uri.port ?? _defaultPortForScheme(uri.scheme);
  final user = uri.user;
  final host = uri.host.toLowerCase();
  final wrappedHost = uri.isIPv6 ? '[$host]' : host;
  if (user == null) {
    return '${uri.scheme}:$wrappedHost:$port';
  }
  return '${uri.scheme}:$user@$wrappedHost:$port';
}

/// Canonical AOR for the To header of a REGISTER.
String canonicalAor(SipUri uri) {
  final user = uri.user;
  final host = uri.host.toLowerCase();
  final wrappedHost = uri.isIPv6 ? '[$host]' : host;
  if (user == null) {
    return '${uri.scheme}:$wrappedHost';
  }
  return '${uri.scheme}:$user@$wrappedHost';
}

int _defaultPortForScheme(String scheme) {
  switch (scheme) {
    case 'sips':
      return 5061;
    default:
      return 5060;
  }
}
