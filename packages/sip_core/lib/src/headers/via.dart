import 'package:meta/meta.dart';

import '../internal/parse_util.dart';
import '../params.dart';
import '../parse_error.dart';

/// A single Via header field value (RFC 3261 §20.42).
///
/// Wire form: `SIP/2.0/UDP host:port;branch=z9hG4bK...;received=...;rport`
@immutable
final class ViaHeader {
  const ViaHeader({
    required this.protocolName,
    required this.protocolVersion,
    required this.transport,
    required this.host,
    this.port,
    this.params = SipParams.empty,
  });

  /// Usually `SIP`.
  final String protocolName;

  /// Usually `2.0`.
  final String protocolVersion;

  /// `UDP`, `TCP`, `TLS`, `SCTP`, `WS`, `WSS` (uppercased).
  final String transport;

  /// `sent-by` host. IPv6 references are returned **without** brackets.
  final String host;

  final int? port;

  final SipParams params;

  /// Mandatory transaction identifier (`;branch=...`).
  String? get branch => params['branch'];

  /// Symmetric response address (RFC 3581) — `received` parameter.
  String? get received => params['received'];

  /// Symmetric response port. `rport` may appear valueless (request) or
  /// with a numeric value (response). Returns `null` if absent.
  int? get rport {
    if (!params.has('rport')) return null;
    final v = params['rport'];
    return v == null ? null : int.tryParse(v);
  }

  /// `true` if rport is present as a valueless flag (client asking server
  /// to populate it on the response).
  bool get rportRequested => params.has('rport') && params['rport'] == null;

  bool get isIPv6 => host.contains(':');

  /// Parse a comma-separated Via header value (which may contain many).
  static List<ViaHeader> parseAll(String input) {
    final out = <ViaHeader>[];
    for (final piece in splitTopLevel(input, ',')) {
      final t = trimLws(piece);
      if (t.isEmpty) continue;
      out.add(_parseOne(t));
    }
    return out;
  }

  static ViaHeader _parseOne(String s) {
    // Find the boundary between sent-protocol/sent-by and parameters.
    final semi = indexOfTopLevel(s, const [0x3B]); // ';'
    final head = (semi < 0 ? s : s.substring(0, semi));
    final paramStr = semi < 0 ? '' : s.substring(semi);

    // sent-protocol LWS sent-by. Whitespace within sent-protocol is
    // legal per ABNF (SLASH allows surrounding LWS); the wire parser
    // already stripped folding, but tolerate stray spaces here.
    final headTrim = trimLws(head);
    final wsIdx = _findWs(headTrim);
    if (wsIdx < 0) {
      throw SipParseError('Via missing sent-by: "$s"');
    }
    final proto = headTrim.substring(0, wsIdx).replaceAll(' ', '');
    final sentBy = trimLws(headTrim.substring(wsIdx + 1));

    final parts = proto.split('/');
    if (parts.length != 3) {
      throw SipParseError('bad Via sent-protocol "$proto"');
    }

    String host;
    int? port;
    if (sentBy.startsWith('[')) {
      final close = sentBy.indexOf(']');
      if (close < 0) {
        throw SipParseError('unterminated IPv6 in Via sent-by "$sentBy"');
      }
      host = sentBy.substring(1, close);
      final after = sentBy.substring(close + 1);
      if (after.isNotEmpty) {
        if (!after.startsWith(':')) {
          throw SipParseError('expected port in Via sent-by "$sentBy"');
        }
        port = _port(after.substring(1), sentBy);
      }
    } else {
      final c = sentBy.lastIndexOf(':');
      if (c < 0) {
        host = sentBy;
      } else {
        host = sentBy.substring(0, c);
        port = _port(sentBy.substring(c + 1), sentBy);
      }
    }

    return ViaHeader(
      protocolName: parts[0],
      protocolVersion: parts[1],
      transport: parts[2].toUpperCase(),
      host: host,
      port: port,
      params: SipParams.parse(paramStr),
    );
  }

  static int _findWs(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x20 || c == 0x09) return i;
    }
    return -1;
  }

  static int _port(String s, String full) {
    final n = int.tryParse(s);
    if (n == null || n < 0 || n > 65535) {
      throw SipParseError('bad port "$s" in Via "$full"');
    }
    return n;
  }

  @override
  String toString() {
    final b = StringBuffer()
      ..write(protocolName)
      ..write('/')
      ..write(protocolVersion)
      ..write('/')
      ..write(transport)
      ..write(' ');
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
    return b.toString();
  }
}
