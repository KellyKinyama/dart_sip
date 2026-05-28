import 'package:meta/meta.dart';

import '../internal/parse_util.dart';
import '../params.dart';
import '../parse_error.dart';
import '../uri.dart';

/// Parsed address-form header value used by From, To, Contact, Refer-To,
/// Record-Route, Route, etc.
///
/// Two on-the-wire forms are supported:
///   * `name-addr` — `[ display-name ] "<" addr-spec ">" *( ";" generic-param )`
///   * `addr-spec` — bare URI, parameters belong to the URI (not the header).
///
/// When the bare form is used, [hasAngleBrackets] is `false` and [params]
/// is empty (per RFC 3261 §20: header parameters require angle brackets).
@immutable
final class NameAddr {
  const NameAddr({
    this.displayName,
    required this.uri,
    required this.hasAngleBrackets,
    this.params = SipParams.empty,
  });

  final String? displayName;
  final SipUri uri;
  final bool hasAngleBrackets;
  final SipParams params;

  /// `tag` parameter (From/To), or `null`.
  String? get tag => params['tag'];

  /// `expires` parameter as int (Contact), or `null`.
  int? get expires {
    final v = params['expires'];
    return v == null ? null : int.tryParse(v);
  }

  /// `q` parameter as double (Contact), or `null`.
  double? get q {
    final v = params['q'];
    return v == null ? null : double.tryParse(v);
  }

  /// Parse one address value. Use [parseAll] for headers that can carry
  /// multiple comma-separated values (Contact, Route, ...).
  static NameAddr parse(String input) {
    final s = trimLws(input);
    if (s.isEmpty) throw SipParseError('empty address');

    // name-addr form?
    final lt = indexOfTopLevel(s, const [0x3C]); // '<'
    if (lt >= 0) {
      final gt = s.indexOf('>', lt + 1);
      if (gt < 0) {
        throw SipParseError('unterminated <addr-spec> in "$s"');
      }
      final display = trimLws(s.substring(0, lt));
      final uriStr = s.substring(lt + 1, gt);
      final paramStr = s.substring(gt + 1);
      return NameAddr(
        displayName: display.isEmpty ? null : unquoteIfQuoted(display),
        uri: SipUri.parse(uriStr),
        hasAngleBrackets: true,
        params: SipParams.parse(paramStr),
      );
    }

    // Bare addr-spec: any ';' belongs to the URI itself.
    return NameAddr(uri: SipUri.parse(s), hasAngleBrackets: false);
  }

  /// Parse a comma-separated list of address values. Returns the single
  /// element for headers that only allow one (From, To); callers that
  /// require single-valued headers should assert `length == 1`.
  static List<NameAddr> parseAll(String input) {
    final out = <NameAddr>[];
    for (final piece in splitTopLevel(input, ',')) {
      final t = trimLws(piece);
      if (t.isEmpty) continue;
      out.add(NameAddr.parse(t));
    }
    return out;
  }

  @override
  String toString() {
    final b = StringBuffer();
    if (displayName != null) {
      b
        ..write('"')
        ..write(displayName!.replaceAll(r'\', r'\\').replaceAll('"', r'\"'))
        ..write('" ');
    }
    if (hasAngleBrackets || displayName != null) {
      b
        ..write('<')
        ..write(uri)
        ..write('>');
    } else {
      b.write(uri);
    }
    b.write(params.toString());
    return b.toString();
  }
}
