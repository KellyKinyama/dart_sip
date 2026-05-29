import 'package:meta/meta.dart';

import 'message_context.dart';
import 'pseudo_var.dart';

/// Thrown when a template string is syntactically invalid (e.g.
/// references an unknown pseudo-variable, has an unterminated
/// argument, or contains an empty variable name after `$`).
class TemplateError implements Exception {
  TemplateError(this.message, {this.offset = -1});
  final String message;
  final int offset;
  @override
  String toString() => offset >= 0
      ? 'TemplateError@$offset: $message'
      : 'TemplateError: $message';
}

/// A pre-compiled interpolation template.
///
/// Grammar (leg 1):
///
///   template := segment*
///   segment  := literal | varref
///   literal  := any-char except '$'
///             | '$$'              -- escape, renders as '$'
///   varref   := '$' name
///             | '$' name '(' arg ')'
///   name     := one or more letters / digits / underscore
///   arg      := any chars except ')'  (no nesting in leg 1)
///
/// Expand-time semantics: an unknown variable raises [TemplateError]
/// at *parse* time, so an [expand] call cannot fail at runtime.
/// A known variable that resolves to `null` renders as the empty
/// string.
@immutable
final class Template {
  const Template._(this._segments, this.source);

  /// The original template text, useful for debug output / `toString`.
  final String source;

  final List<_Segment> _segments;

  /// Construct a literal template that produces [text] verbatim.
  /// `$` characters in [text] are inserted as-is without being
  /// parsed as variable references.
  factory Template.literal(String text) =>
      Template._(<_Segment>[_Literal(text)], text);

  /// Parse [source] into a template. Throws [TemplateError] on bad
  /// syntax or unknown variable names. The set of known names can be
  /// extended via [extraNames] (e.g. for custom resolvers).
  factory Template.parse(String source, {Set<String> extraNames = const {}}) {
    final segments = <_Segment>[];
    final buf = StringBuffer();
    void flushLiteral() {
      if (buf.isNotEmpty) {
        segments.add(_Literal(buf.toString()));
        buf.clear();
      }
    }

    var i = 0;
    while (i < source.length) {
      final c = source.codeUnitAt(i);
      if (c != 0x24 /* $ */ ) {
        buf.writeCharCode(c);
        i++;
        continue;
      }
      // We saw '$'.
      if (i + 1 < source.length && source.codeUnitAt(i + 1) == 0x24) {
        // '$$' escape.
        buf.writeCharCode(0x24);
        i += 2;
        continue;
      }
      // Read identifier.
      final nameStart = i + 1;
      var nameEnd = nameStart;
      while (nameEnd < source.length &&
          _isNameChar(source.codeUnitAt(nameEnd))) {
        nameEnd++;
      }
      if (nameEnd == nameStart) {
        throw TemplateError('empty variable name', offset: i);
      }
      final name = source.substring(nameStart, nameEnd);
      // Optional '(arg)'.
      String? arg;
      var next = nameEnd;
      if (next < source.length && source.codeUnitAt(next) == 0x28 /* ( */ ) {
        final close = source.indexOf(')', next + 1);
        if (close < 0) {
          throw TemplateError(
            'unterminated argument for \$$name',
            offset: next,
          );
        }
        arg = source.substring(next + 1, close);
        next = close + 1;
      }
      if (!isKnownPseudoVar(name) && !extraNames.contains(name)) {
        throw TemplateError('unknown pseudo-variable \$$name', offset: i);
      }
      flushLiteral();
      segments.add(_VarRef(name, arg));
      i = next;
    }
    flushLiteral();
    return Template._(List.unmodifiable(segments), source);
  }

  /// `true` if the template contains no variable references — it
  /// will expand to the same string regardless of [MessageContext].
  bool get isStatic => _segments.every((s) => s is _Literal);

  /// Render the template against [ctx]. Pseudo-variables that
  /// resolve to `null` render as the empty string.
  String expand(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) {
    if (_segments.length == 1 && _segments.first is _Literal) {
      return (_segments.first as _Literal).text;
    }
    final out = StringBuffer();
    for (final s in _segments) {
      switch (s) {
        case _Literal(:final text):
          out.write(text);
        case _VarRef(:final name, :final arg):
          final v = resolvePseudoVar(
            name,
            ctx,
            arg: arg,
            extra: extraResolvers,
          );
          if (v != null) out.write(v);
      }
    }
    return out.toString();
  }

  @override
  String toString() => 'Template($source)';
}

bool _isNameChar(int c) =>
    (c >= 0x30 && c <= 0x39) || // 0-9
    (c >= 0x41 && c <= 0x5A) || // A-Z
    (c >= 0x61 && c <= 0x7A) || // a-z
    c == 0x5F; // '_'

sealed class _Segment {
  const _Segment();
}

final class _Literal extends _Segment {
  const _Literal(this.text);
  final String text;
}

final class _VarRef extends _Segment {
  const _VarRef(this.name, this.arg);
  final String name;
  final String? arg;
}
