import 'package:meta/meta.dart';

/// Parsed `Event` header value (RFC 6665 §8.2.1).
///
///   Event = ( event-type ) *( SEMI event-param )
///   event-type = event-package *( "." event-template )
///   event-param = generic-param / ( "id" EQUAL token )
///
/// We keep [packageName] as the canonical lower-case event-type
/// (including any `.template` suffix), expose the optional `id`
/// parameter explicitly, and pass through any other parameters
/// verbatim so callers can inspect them. RFC 6665 §4.1.2.3 says
/// `id` MUST appear at most once, so the type stores it as
/// `String?` rather than a list.
@immutable
final class EventHeader {
  const EventHeader({
    required this.packageName,
    this.id,
    this.params = const {},
  });

  /// Lower-cased event-type, e.g. `presence`, `dialog`,
  /// `message-summary`, `reg`.
  final String packageName;

  /// Optional `id` parameter value (RFC 6665 §4.4.1) — distinguishes
  /// multiple subscriptions to the same resource within a single dialog.
  final String? id;

  /// Other parameters (lower-case keys → raw values), in source order.
  final Map<String, String?> params;

  /// Parse one Event header value. Throws [FormatException] on
  /// malformed input.
  factory EventHeader.parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('empty Event header');
    }
    final parts = trimmed.split(';');
    final pkg = parts.first.trim().toLowerCase();
    if (pkg.isEmpty || _hasIllegalChar(pkg)) {
      throw FormatException('invalid event-type: ${parts.first}');
    }
    String? id;
    final params = <String, String?>{};
    for (var i = 1; i < parts.length; i++) {
      final raw = parts[i].trim();
      if (raw.isEmpty) continue;
      final eq = raw.indexOf('=');
      final String name;
      String? value;
      if (eq < 0) {
        name = raw.toLowerCase();
      } else {
        name = raw.substring(0, eq).trim().toLowerCase();
        value = raw.substring(eq + 1).trim();
        if (value.length >= 2 &&
            value.codeUnitAt(0) == 0x22 &&
            value.codeUnitAt(value.length - 1) == 0x22) {
          value = value.substring(1, value.length - 1);
        }
      }
      if (name == 'id') {
        if (value == null || value.isEmpty) {
          throw const FormatException('Event id must have a value');
        }
        if (id != null) {
          throw const FormatException('duplicate Event id parameter');
        }
        id = value;
      } else {
        params[name] = value;
      }
    }
    return EventHeader(
      packageName: pkg,
      id: id,
      params: Map.unmodifiable(params),
    );
  }

  /// Render to wire format.
  @override
  String toString() {
    final b = StringBuffer(packageName);
    if (id != null) {
      b
        ..write(';id=')
        ..write(id);
    }
    params.forEach((k, v) {
      b.write(';');
      b.write(k);
      if (v != null) {
        b
          ..write('=')
          ..write(v);
      }
    });
    return b.toString();
  }
}

bool _hasIllegalChar(String s) {
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    // token chars per RFC 3261, plus '.' for event-template separator.
    final ok =
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5a) ||
        (c >= 0x61 && c <= 0x7a) ||
        c == 0x2d || // -
        c == 0x2e || // .
        c == 0x5f || // _
        c == 0x2b || // +
        c == 0x21 || // !
        c == 0x25 || // %
        c == 0x2a || // *
        c == 0x27 || // '
        c == 0x7e || // ~
        c == 0x60; // `
    if (!ok) return true;
  }
  return false;
}
