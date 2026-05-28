import 'package:meta/meta.dart';

import 'internal/parse_util.dart';

/// A case-insensitive, order-preserving collection of header / URI
/// parameters. Values are nullable to model valueless params such as
/// `;lr` or `;rport`.
///
/// Keys are stored in their canonical lower-case form. The original
/// casing is not retained — re-serialisation uses the canonical form.
@immutable
final class SipParams {
  const SipParams._(this._entries);

  /// An empty parameter set. Const-constructible.
  static const SipParams empty = SipParams._(<MapEntry<String, String?>>[]);

  /// Build from an already-prepared list of (lowercased-name, value)
  /// entries. The list is wrapped unmodifiable.
  factory SipParams.fromEntries(List<MapEntry<String, String?>> entries) =>
      SipParams._(List.unmodifiable(entries));

  /// Parse a parameter list of the form `;name[=value];name[=value]...`.
  /// The leading semicolon is optional. Whitespace around `;` and `=` is
  /// tolerated. Values may be quoted-strings (`"..."`); the quotes are
  /// stripped and `\` escapes are honoured.
  factory SipParams.parse(String s) {
    final trimmed = trimLws(s);
    if (trimmed.isEmpty) return empty;
    final start = trimmed.startsWith(';') ? 1 : 0;
    final pieces = splitTopLevel(trimmed.substring(start), ';');
    final entries = <MapEntry<String, String?>>[];
    for (final raw in pieces) {
      final p = trimLws(raw);
      if (p.isEmpty) continue;
      final eq = indexOfTopLevel(p, const [0x3D]); // '='
      if (eq < 0) {
        entries.add(MapEntry(p.toLowerCase(), null));
      } else {
        final name = trimLws(p.substring(0, eq)).toLowerCase();
        final value = unquoteIfQuoted(trimLws(p.substring(eq + 1)));
        entries.add(MapEntry(name, value));
      }
    }
    return SipParams._(List.unmodifiable(entries));
  }

  final List<MapEntry<String, String?>> _entries;

  bool get isEmpty => _entries.isEmpty;
  bool get isNotEmpty => _entries.isNotEmpty;
  int get length => _entries.length;

  /// All entries in their original order.
  Iterable<MapEntry<String, String?>> get entries => _entries;

  /// True iff a parameter with [name] is present, regardless of value.
  bool has(String name) {
    final key = name.toLowerCase();
    for (final e in _entries) {
      if (e.key == key) return true;
    }
    return false;
  }

  /// Returns the value of [name], or `null` if missing or valueless.
  /// Use [has] to disambiguate "missing" from "present without value".
  String? operator [](String name) {
    final key = name.toLowerCase();
    for (final e in _entries) {
      if (e.key == key) return e.value;
    }
    return null;
  }

  @override
  String toString() {
    if (_entries.isEmpty) return '';
    final b = StringBuffer();
    for (final e in _entries) {
      b
        ..write(';')
        ..write(e.key);
      if (e.value != null) {
        b
          ..write('=')
          ..write(e.value);
      }
    }
    return b.toString();
  }
}
