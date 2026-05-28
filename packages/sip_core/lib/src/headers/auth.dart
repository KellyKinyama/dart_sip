import 'package:meta/meta.dart';

import '../internal/parse_util.dart';
import '../params.dart';
import '../parse_error.dart';

/// Parsed `Authorization` / `Proxy-Authorization` / `WWW-Authenticate` /
/// `Proxy-Authenticate` value (RFC 3261 §22, RFC 7616/7235).
///
/// Comma-separated digest parameters (`username`, `realm`, `nonce`,
/// `uri`, `response`, `algorithm`, `cnonce`, `opaque`, `qop`, `nc`, ...)
/// are stored in [params] with values unquoted. Use [scheme] (lower-case)
/// to dispatch on the auth scheme (typically `digest`).
@immutable
final class AuthHeader {
  const AuthHeader({required this.scheme, required this.params});

  final String scheme;
  final SipParams params;

  static AuthHeader parse(String input) {
    final s = trimLws(input);
    final ws = _findWs(s);
    if (ws < 0) {
      throw SipParseError('auth header missing scheme: "$s"');
    }
    final scheme = s.substring(0, ws).toLowerCase();
    final rest = trimLws(s.substring(ws + 1));

    // RFC 3261 §25: digest-response is comma-separated, not
    // semicolon-separated like SIP header params. We reuse the top-level
    // splitter and then key=value-decode each piece.
    final entries = <MapEntry<String, String?>>[];
    for (final raw in splitTopLevel(rest, ',')) {
      final p = trimLws(raw);
      if (p.isEmpty) continue;
      final eq = indexOfTopLevel(p, const [0x3D]);
      if (eq < 0) {
        entries.add(MapEntry(p.toLowerCase(), null));
      } else {
        final name = trimLws(p.substring(0, eq)).toLowerCase();
        final value = unquoteIfQuoted(trimLws(p.substring(eq + 1)));
        entries.add(MapEntry(name, value));
      }
    }
    return AuthHeader(scheme: scheme, params: SipParams.fromEntries(entries));
  }

  static int _findWs(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x20 || c == 0x09) return i;
    }
    return -1;
  }

  // Digest parameter names that must be quoted on the wire per RFC 7616.
  static const _quotedKeys = <String>{
    'username',
    'realm',
    'nonce',
    'uri',
    'response',
    'cnonce',
    'opaque',
  };

  @override
  String toString() {
    final b = StringBuffer()
      ..write(scheme)
      ..write(' ');
    var first = true;
    for (final e in params.entries) {
      if (!first) b.write(', ');
      first = false;
      b.write(e.key);
      if (e.value != null) {
        b.write('=');
        if (_quotedKeys.contains(e.key)) {
          b
            ..write('"')
            ..write(e.value)
            ..write('"');
        } else {
          b.write(e.value);
        }
      }
    }
    return b.toString();
  }
}
