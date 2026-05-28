import 'package:meta/meta.dart';

import 'internal/parse_util.dart';
import 'params.dart';
import 'parse_error.dart';

/// A parsed SIP / SIPS / TEL URI (RFC 3261 §19.1, RFC 3966).
///
/// The parser is deliberately lenient: percent-decoding of `user` /
/// `password` is *not* applied — those fields are surfaced exactly as on
/// the wire so that re-serialisation round-trips. Apply [Uri.decodeComponent]
/// at the boundary if you need the decoded form.
@immutable
final class SipUri {
  SipUri({
    required this.scheme,
    this.user,
    this.password,
    required this.host,
    this.port,
    this.params = SipParams.empty,
    this.headers = const <String, String>{},
  });

  /// Lower-case scheme: `sip`, `sips`, or `tel`.
  final String scheme;

  /// Userinfo (already-encoded). `null` when absent.
  final String? user;

  /// Password (already-encoded). `null` when absent.
  final String? password;

  /// Host part. For IPv6 the brackets are *not* included.
  final String host;

  /// Port, or `null` to use the scheme default.
  final int? port;

  /// URI parameters (`;transport=tcp;lr` etc.).
  final SipParams params;

  /// URI headers (`?Subject=...&Priority=...`). Names are lowercased.
  final Map<String, String> headers;

  /// `true` if the URI host literal is an IPv6 reference.
  bool get isIPv6 => host.contains(':');

  /// `true` when `;lr` is present (loose routing).
  bool get isLooseRoute => params.has('lr');

  /// Convenience getter for the `transport` URI parameter, lowercased.
  String? get transport => params['transport']?.toLowerCase();

  /// Parse a SIP / SIPS / TEL URI. Throws [SipParseError] on malformed
  /// input.
  static SipUri parse(String input) {
    final s = trimLws(input);
    if (s.isEmpty) throw SipParseError('empty URI');
    final colon = s.indexOf(':');
    if (colon <= 0) throw SipParseError('URI missing scheme: "$s"');
    final scheme = s.substring(0, colon).toLowerCase();
    if (scheme != 'sip' && scheme != 'sips' && scheme != 'tel') {
      throw SipParseError('unsupported URI scheme "$scheme"');
    }
    final rest = s.substring(colon + 1);

    // Split off URI headers ("?h=v&h=v").
    final qIdx = rest.indexOf('?');
    final beforeHeaders = qIdx < 0 ? rest : rest.substring(0, qIdx);
    final headerStr = qIdx < 0 ? '' : rest.substring(qIdx + 1);

    // Split off URI parameters (";...").
    final semi = beforeHeaders.indexOf(';');
    final hostAndUser = semi < 0
        ? beforeHeaders
        : beforeHeaders.substring(0, semi);
    final paramStr = semi < 0 ? '' : beforeHeaders.substring(semi);

    // Split userinfo from hostport on '@'.
    final at = hostAndUser.lastIndexOf('@');
    String? user;
    String? password;
    final String hostport;
    if (at >= 0) {
      final userinfo = hostAndUser.substring(0, at);
      hostport = hostAndUser.substring(at + 1);
      final pwColon = userinfo.indexOf(':');
      if (pwColon < 0) {
        user = userinfo;
      } else {
        user = userinfo.substring(0, pwColon);
        password = userinfo.substring(pwColon + 1);
      }
    } else {
      hostport = hostAndUser;
    }

    // host[:port], with IPv6 in [].
    String host;
    int? port;
    if (hostport.startsWith('[')) {
      final close = hostport.indexOf(']');
      if (close < 0) {
        throw SipParseError('unterminated IPv6 reference in "$s"');
      }
      host = hostport.substring(1, close);
      final after = hostport.substring(close + 1);
      if (after.isNotEmpty) {
        if (!after.startsWith(':')) {
          throw SipParseError('expected port after IPv6 reference in "$s"');
        }
        port = _parsePort(after.substring(1), s);
      }
    } else {
      final pColon = hostport.lastIndexOf(':');
      if (pColon < 0) {
        host = hostport;
      } else {
        host = hostport.substring(0, pColon);
        port = _parsePort(hostport.substring(pColon + 1), s);
      }
    }

    if (host.isEmpty && scheme != 'tel') {
      throw SipParseError('URI missing host: "$s"');
    }

    // Parse URI headers.
    final headers = <String, String>{};
    if (headerStr.isNotEmpty) {
      for (final pair in headerStr.split('&')) {
        if (pair.isEmpty) continue;
        final eq = pair.indexOf('=');
        if (eq < 0) {
          headers[pair.toLowerCase()] = '';
        } else {
          headers[pair.substring(0, eq).toLowerCase()] = pair.substring(eq + 1);
        }
      }
    }

    return SipUri(
      scheme: scheme,
      user: user,
      password: password,
      host: host,
      port: port,
      params: SipParams.parse(paramStr),
      headers: Map.unmodifiable(headers),
    );
  }

  static int _parsePort(String s, String full) {
    final n = int.tryParse(s);
    if (n == null || n < 0 || n > 65535) {
      throw SipParseError('bad port "$s" in "$full"');
    }
    return n;
  }

  /// Canonical serialisation. Note: does not re-percent-encode
  /// `user`/`password` — see class docs.
  @override
  String toString() {
    final b = StringBuffer()
      ..write(scheme)
      ..write(':');
    if (user != null) {
      b.write(user);
      if (password != null) {
        b
          ..write(':')
          ..write(password);
      }
      b.write('@');
    }
    if (isIPv6) {
      b
        ..write('[')
        ..write(host)
        ..write(']');
    } else {
      b.write(host);
    }
    if (port != null) {
      b
        ..write(':')
        ..write(port);
    }
    b.write(params.toString());
    if (headers.isNotEmpty) {
      var first = true;
      headers.forEach((k, v) {
        b.write(first ? '?' : '&');
        first = false;
        b
          ..write(k)
          ..write('=')
          ..write(v);
      });
    }
    return b.toString();
  }
}
