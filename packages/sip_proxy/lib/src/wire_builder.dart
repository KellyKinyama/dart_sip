import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'canonical_names.dart';

/// Edit-and-re-serialize helper for parsed SIP messages.
///
/// The model in `sip_core` is immutable (headers are byte ranges into the
/// original buffer). For proxy forwarding we need to insert a new Via,
/// decrement Max-Forwards, pop a Via on responses, etc. — this builder
/// captures those edits without mutating the source and emits a fresh
/// `Uint8List` on [build].
///
/// All header names accepted by the builder must be canonical lower-case
/// (e.g. `via`, `max-forwards`). They will be re-emitted in title-case
/// where known.
final class SipWireBuilder {
  SipWireBuilder._({
    required this.source,
    required String startLine,
    required List<_OriginalHeader> original,
  }) : _startLine = startLine,
       _original = original;

  /// Wrap a parsed [message] for editing.
  factory SipWireBuilder.from(SipMessage message) {
    final start = switch (message) {
      SipRequest(:final method, :final requestUri, :final sipVersion) =>
        '$method $requestUri $sipVersion',
      SipResponse(:final sipVersion, :final statusCode, :final reasonPhrase) =>
        '$sipVersion $statusCode $reasonPhrase',
    };
    final original = <_OriginalHeader>[
      for (final h in message.headers) _OriginalHeader(h),
    ];
    return SipWireBuilder._(
      source: message,
      startLine: start,
      original: original,
    );
  }

  final SipMessage source;
  String _startLine;
  final List<_OriginalHeader> _original;
  final List<_PrependedHeader> _prepended = <_PrependedHeader>[];
  Uint8List? _bodyOverride;

  /// Replace the request-line / status-line. Caller is responsible for
  /// well-formedness; the value must NOT include CRLF.
  void setStartLine(String line) {
    if (line.contains('\r') || line.contains('\n')) {
      throw ArgumentError.value(line, 'line', 'must not contain CR or LF');
    }
    _startLine = line;
  }

  /// Insert a header immediately after the start-line, before all
  /// original headers and before any earlier prepends. Use this so the
  /// most recently prepended header is on top (matches the Via stacking
  /// semantics expected by RFC 3261).
  void prependHeader(String canonicalName, String value) {
    _checkName(canonicalName);
    _prepended.insert(0, _PrependedHeader(canonicalName, value));
  }

  /// Append a header to the end of the header block.
  void appendHeader(String canonicalName, String value) {
    _checkName(canonicalName);
    _original.add(_OriginalHeader.synthetic(canonicalName, value));
  }

  /// Replace the value of the first occurrence of [canonicalName]. If no
  /// such header exists, append one.
  void replaceFirstHeader(String canonicalName, String value) {
    _checkName(canonicalName);
    for (final entry in _original) {
      if (!entry.removed && entry.name == canonicalName) {
        entry.replacementValue = value;
        return;
      }
    }
    appendHeader(canonicalName, value);
  }

  /// Remove the first occurrence of [canonicalName].
  /// Returns `true` if a header was removed.
  bool removeFirstHeader(String canonicalName) {
    _checkName(canonicalName);
    for (final entry in _original) {
      if (!entry.removed && entry.name == canonicalName) {
        entry.removed = true;
        return true;
      }
    }
    return false;
  }

  /// Override the body. Pass an empty list to clear it.
  void setBody(List<int> body) {
    _bodyOverride = body is Uint8List ? body : Uint8List.fromList(body);
  }

  /// Serialize. Content-Length is always (re-)computed from the final
  /// body length and emitted exactly once.
  Uint8List build() {
    final body = _bodyOverride ?? source.bodyBytes();
    // Strip any existing content-length; we always emit a fresh one.
    for (final entry in _original) {
      if (entry.name == 'content-length') entry.removed = true;
    }
    _prepended.removeWhere((p) => p.name == 'content-length');

    final builder = BytesBuilder(copy: false);
    _writeAscii(builder, _startLine);
    _writeCrlf(builder);

    for (final p in _prepended) {
      _writeHeader(builder, p.name, p.value);
    }
    for (final entry in _original) {
      if (entry.removed) continue;
      if (entry.replacementValue != null) {
        _writeHeader(builder, entry.name, entry.replacementValue!);
      } else if (entry.header != null) {
        _writeHeaderFromBytes(builder, entry.header!);
      } else {
        _writeHeader(builder, entry.name, entry.syntheticValue ?? '');
      }
    }
    // Fresh Content-Length.
    _writeHeader(builder, 'content-length', body.length.toString());
    _writeCrlf(builder);
    builder.add(body);
    return builder.toBytes();
  }

  static void _checkName(String n) {
    if (n.isEmpty) throw ArgumentError.value(n, 'name', 'header name empty');
    for (final c in n.codeUnits) {
      if (c >= 0x41 && c <= 0x5A) {
        throw ArgumentError.value(n, 'name', 'must be lower-case canonical');
      }
    }
  }

  static void _writeHeader(BytesBuilder b, String name, String value) {
    _writeAscii(b, displayHeaderName(name));
    b
      ..addByte(0x3A) // :
      ..addByte(0x20); // space
    _writeAscii(b, value);
    _writeCrlf(b);
  }

  /// Copy a header's raw value bytes directly from the source buffer —
  /// preserves UTF-8 and any internal whitespace exactly.
  static void _writeHeaderFromBytes(BytesBuilder b, SipHeader h) {
    _writeAscii(b, displayHeaderName(h.name));
    b
      ..addByte(0x3A)
      ..addByte(0x20)
      ..add(Uint8List.sublistView(h.buffer, h.valueStart, h.valueEnd));
    _writeCrlf(b);
  }

  static void _writeAscii(BytesBuilder b, String s) {
    // Header names and our synthesized values are ASCII; fall back to
    // UTF-8 if a caller stuffs unicode into a value string.
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c > 0x7F) {
        b.add(utf8.encode(s));
        return;
      }
    }
    for (var i = 0; i < s.length; i++) {
      b.addByte(s.codeUnitAt(i));
    }
  }

  static void _writeCrlf(BytesBuilder b) => b
    ..addByte(0x0D)
    ..addByte(0x0A);
}

@immutable
final class _PrependedHeader {
  const _PrependedHeader(this.name, this.value);
  final String name;
  final String value;
}

final class _OriginalHeader {
  _OriginalHeader(SipHeader h)
    : header = h,
      name = h.name,
      syntheticValue = null;

  _OriginalHeader.synthetic(this.name, String value)
    : header = null,
      syntheticValue = value;

  final SipHeader? header;
  final String name;
  final String? syntheticValue;
  String? replacementValue;
  bool removed = false;
}
