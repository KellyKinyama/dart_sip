import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'headers/address.dart';
import 'headers/auth.dart';
import 'headers/cseq.dart';
import 'headers/via.dart';
import 'parse_error.dart';

/// One parsed header occurrence. Values are kept as byte offsets into the
/// original input buffer so the hot path can avoid string allocation. Call
/// [value] when you actually need a Dart `String`.
///
/// Header [name] is stored already lowercased and with compact forms
/// expanded (e.g. `f` -> `from`, `m` -> `contact`) so routing code can
/// compare without re-normalising.
@immutable
final class SipHeader {
  const SipHeader({
    required this.name,
    required this.buffer,
    required this.valueStart,
    required this.valueEnd,
  });

  /// Lower-case canonical name (compact forms expanded).
  final String name;

  final Uint8List buffer;
  final int valueStart;
  final int valueEnd;

  /// Decoded header value with surrounding LWS trimmed. SIP headers are
  /// defined as ASCII / UTF-8; we decode lazily.
  String value() => utf8.decode(
    Uint8List.sublistView(buffer, valueStart, valueEnd),
    allowMalformed: true,
  );

  int get length => valueEnd - valueStart;
}

/// Compact header form mapping (RFC 3261 §7.3.3 + RFC 3265/3262/etc.).
const Map<String, String> compactHeaderForms = <String, String>{
  'a': 'accept-contact',
  'b': 'referred-by',
  'c': 'content-type',
  'd': 'request-disposition',
  'e': 'content-encoding',
  'f': 'from',
  'i': 'call-id',
  'k': 'supported',
  'l': 'content-length',
  'm': 'contact',
  'o': 'event',
  'r': 'refer-to',
  's': 'subject',
  't': 'to',
  'u': 'allow-events',
  'v': 'via',
  'x': 'session-expires',
  'y': 'identity',
};

/// Marker for the two kinds of SIP messages.
sealed class SipMessage {
  SipMessage({
    required this.buffer,
    required this.headers,
    required this.bodyStart,
    required this.bodyEnd,
  });

  /// The underlying buffer this message was parsed from. Headers and body
  /// reference ranges into this buffer; do not mutate it.
  final Uint8List buffer;

  final List<SipHeader> headers;

  /// Inclusive byte offset of body start (== [bodyEnd] when empty).
  final int bodyStart;

  /// Exclusive byte offset of body end.
  final int bodyEnd;

  int get bodyLength => bodyEnd - bodyStart;

  Uint8List bodyBytes() => Uint8List.sublistView(buffer, bodyStart, bodyEnd);

  /// First header with the given canonical (lower-case) name, or `null`.
  SipHeader? firstHeader(String canonicalName) {
    for (final h in headers) {
      if (h.name == canonicalName) return h;
    }
    return null;
  }

  /// All headers with the given canonical (lower-case) name, in order.
  Iterable<SipHeader> headersOf(String canonicalName) sync* {
    for (final h in headers) {
      if (h.name == canonicalName) yield h;
    }
  }

  // ---------- typed accessors (parse on demand, do not cache) ----------

  /// Parse all Via header values in document order. A request must have
  /// at least one; otherwise this returns an empty list.
  List<ViaHeader> parseVias() {
    final out = <ViaHeader>[];
    for (final h in headers) {
      if (h.name == 'via') {
        out.addAll(ViaHeader.parseAll(h.value()));
      }
    }
    return out;
  }

  /// Parse the (single) From header. Throws if absent or duplicated.
  NameAddr parseFrom() => _single('from');

  /// Parse the (single) To header. Throws if absent or duplicated.
  NameAddr parseTo() => _single('to');

  /// Parse all Contact values across all Contact headers.
  List<NameAddr> parseContacts() {
    final out = <NameAddr>[];
    for (final h in headers) {
      if (h.name == 'contact') {
        out.addAll(NameAddr.parseAll(h.value()));
      }
    }
    return out;
  }

  /// Parse the CSeq header. Throws if absent.
  CSeqHeader parseCSeq() {
    final h = firstHeader('cseq');
    if (h == null) throw SipParseError('missing CSeq');
    return CSeqHeader.parse(h.value());
  }

  /// Convenience: Call-ID value, or `null` if absent.
  String? get callId => firstHeader('call-id')?.value();

  /// Parse all Authorization headers (request-side credentials).
  List<AuthHeader> parseAuthorizations() => _allAuth('authorization');

  /// Parse all Proxy-Authorization headers.
  List<AuthHeader> parseProxyAuthorizations() =>
      _allAuth('proxy-authorization');

  /// Parse all WWW-Authenticate challenges (response-side).
  List<AuthHeader> parseWwwAuthenticates() => _allAuth('www-authenticate');

  /// Parse all Proxy-Authenticate challenges (response-side).
  List<AuthHeader> parseProxyAuthenticates() => _allAuth('proxy-authenticate');

  List<AuthHeader> _allAuth(String name) {
    final out = <AuthHeader>[];
    for (final h in headers) {
      if (h.name == name) out.add(AuthHeader.parse(h.value()));
    }
    return out;
  }

  NameAddr _single(String name) {
    NameAddr? found;
    for (final h in headers) {
      if (h.name == name) {
        if (found != null) {
          throw SipParseError('multiple $name headers');
        }
        final values = NameAddr.parseAll(h.value());
        if (values.length != 1) {
          throw SipParseError('expected single $name address');
        }
        found = values.first;
      }
    }
    if (found == null) throw SipParseError('missing $name header');
    return found;
  }
}

/// A parsed SIP request.
final class SipRequest extends SipMessage {
  SipRequest({
    required this.method,
    required this.requestUri,
    required this.sipVersion,
    required super.buffer,
    required super.headers,
    required super.bodyStart,
    required super.bodyEnd,
  });

  /// Method token exactly as on the wire (uppercase by convention but not
  /// enforced by the parser).
  final String method;

  /// Raw Request-URI string. A typed `SipUri` will land in Phase 1.
  final String requestUri;

  /// e.g. `SIP/2.0`.
  final String sipVersion;
}

/// A parsed SIP response.
final class SipResponse extends SipMessage {
  SipResponse({
    required this.sipVersion,
    required this.statusCode,
    required this.reasonPhrase,
    required super.buffer,
    required super.headers,
    required super.bodyStart,
    required super.bodyEnd,
  });

  final String sipVersion;
  final int statusCode;
  final String reasonPhrase;
}
