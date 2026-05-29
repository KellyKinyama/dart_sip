import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// RFC 3863 — Presence Information Data Format.
///
/// The emitter writes canonical XML — no leading whitespace, single
/// PIDF namespace, attributes in a stable order — so byte-identical
/// re-emission is a useful equality test against [PidfDocument.parse]
/// output.
///
/// The parser is intentionally tolerant of foreign-namespace
/// extensions (RPID `<dm:person>`, OMA extensions, etc.) — anything
/// not in the PIDF namespace inside `<presence>` or `<tuple>` is
/// preserved-by-ignoring rather than rejected, matching real-world
/// PIDF documents seen in the wild.

/// Basic presence status (RFC 3863 §4.1.1).
enum BasicStatus {
  open('open'),
  closed('closed');

  const BasicStatus(this.token);
  final String token;
}

/// One presence tuple (RFC 3863 §4.1).
@immutable
final class PresenceTuple {
  const PresenceTuple({
    required this.id,
    required this.status,
    this.contact,
    this.contactPriority,
    this.note,
    this.timestamp,
  });

  /// Tuple id — must be unique within a [PidfDocument]; XML token chars
  /// only (RFC 3863 §4.1.2). The emitter does NOT validate; supply
  /// known-good values.
  final String id;
  final BasicStatus status;

  /// Optional contact URI (e.g. `sip:alice@phone.example`).
  final String? contact;

  /// Optional contact priority in 0.0..1.0 inclusive (RFC 3863
  /// §4.1.3). The emitter formats with up to 3 decimal places.
  final double? contactPriority;

  /// Optional human-readable note.
  final String? note;

  /// Optional RFC 3339 timestamp (RFC 3863 §4.1.4). Emitted in UTC
  /// (`Z` suffix).
  final DateTime? timestamp;
}

/// Top-level `<presence>` element (RFC 3863 §4).
@immutable
final class PidfDocument {
  const PidfDocument({required this.entity, required this.tuples, this.note});

  /// `entity=` attribute on `<presence>` — the presentity AOR
  /// (typically a `pres:` or `sip:` URI).
  final String entity;

  /// One or more tuples. Caller's responsibility to ensure ids are
  /// unique.
  final List<PresenceTuple> tuples;

  /// Optional document-level note.
  final String? note;

  static const String _ns = 'urn:ietf:params:xml:ns:pidf';
  static const String _xmlDecl = '<?xml version="1.0" encoding="UTF-8"?>';
  static const String mediaType = 'application/pidf+xml';

  /// Render to canonical XML bytes.
  Uint8List toBytes() => Uint8List.fromList(utf8.encode(toXmlString()));

  /// Render to canonical XML string. The same input produces the
  /// same output — useful for equality assertions in tests until the
  /// parser lands.
  String toXmlString() {
    final sb = StringBuffer()
      ..write(_xmlDecl)
      ..write('\n')
      ..write('<presence xmlns="')
      ..write(_ns)
      ..write('" entity="')
      ..write(_escapeAttr(entity))
      ..write('">');
    for (final t in tuples) {
      sb
        ..write('\n  <tuple id="')
        ..write(_escapeAttr(t.id))
        ..write('">');
      sb
        ..write('\n    <status><basic>')
        ..write(t.status.token)
        ..write('</basic></status>');
      if (t.contact != null) {
        sb.write('\n    <contact');
        if (t.contactPriority != null) {
          sb
            ..write(' priority="')
            ..write(_priority(t.contactPriority!))
            ..write('"');
        }
        sb
          ..write('>')
          ..write(_escapeText(t.contact!))
          ..write('</contact>');
      }
      if (t.note != null) {
        sb
          ..write('\n    <note>')
          ..write(_escapeText(t.note!))
          ..write('</note>');
      }
      if (t.timestamp != null) {
        sb
          ..write('\n    <timestamp>')
          ..write(_timestamp(t.timestamp!))
          ..write('</timestamp>');
      }
      sb.write('\n  </tuple>');
    }
    if (note != null) {
      sb
        ..write('\n  <note>')
        ..write(_escapeText(note!))
        ..write('</note>');
    }
    sb.write('\n</presence>');
    return sb.toString();
  }

  static String _escapeAttr(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static String _escapeText(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  static String _priority(double p) {
    if (p.isNaN || p < 0 || p > 1) {
      throw ArgumentError.value(p, 'contactPriority', 'must be in 0.0..1.0');
    }
    final s = p.toStringAsFixed(3);
    // Trim trailing zeros / dot so 1.000 -> 1, 0.500 -> 0.5.
    var end = s.length;
    while (end > 1 && s[end - 1] == '0') {
      end--;
    }
    if (end > 1 && s[end - 1] == '.') end--;
    return s.substring(0, end);
  }

  static String _timestamp(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n < 10 ? '0$n' : '$n';
    return '${u.year.toString().padLeft(4, '0')}-'
        '${two(u.month)}-${two(u.day)}T'
        '${two(u.hour)}:${two(u.minute)}:${two(u.second)}Z';
  }

  /// Parse RFC 3863 PIDF. Tolerant of foreign-namespace extensions
  /// (RPID etc.) inside `<presence>` / `<tuple>`: anything outside
  /// the PIDF namespace is silently ignored.
  ///
  /// Throws [FormatException] on malformed XML, on a root that
  /// isn't `<presence>` in the PIDF namespace, or on a `<basic>`
  /// value other than `open`/`closed`.
  factory PidfDocument.parse(String xml) {
    final root = _XmlParser(xml).parseDocument();
    if (root.localName != 'presence' || root.namespace != _ns) {
      throw FormatException(
        'expected <presence> in $_ns, got <${root.qName}> in '
        '${root.namespace ?? '(no namespace)'}',
      );
    }
    final entity = root.attrs['entity'];
    if (entity == null || entity.isEmpty) {
      throw const FormatException(
        '<presence> missing required entity attribute',
      );
    }

    final tuples = <PresenceTuple>[];
    String? docNote;
    for (final child in root.elements) {
      if (child.namespace != _ns) continue;
      switch (child.localName) {
        case 'tuple':
          tuples.add(_parseTuple(child));
        case 'note':
          docNote ??= child.text;
        default:
          // unknown PIDF-namespaced element — ignore for forward compat
          break;
      }
    }
    return PidfDocument(entity: entity, tuples: tuples, note: docNote);
  }

  /// Convenience: decode UTF-8 bytes then [parse].
  factory PidfDocument.parseBytes(List<int> bytes) =>
      PidfDocument.parse(utf8.decode(bytes));

  static PresenceTuple _parseTuple(_XmlElement el) {
    final id = el.attrs['id'];
    if (id == null || id.isEmpty) {
      throw const FormatException('<tuple> missing required id attribute');
    }
    BasicStatus? status;
    String? contact;
    double? contactPriority;
    String? note;
    DateTime? timestamp;

    for (final child in el.elements) {
      if (child.namespace != _ns) continue;
      switch (child.localName) {
        case 'status':
          for (final inner in child.elements) {
            if (inner.namespace == _ns && inner.localName == 'basic') {
              status = _parseBasic(inner.text);
            }
          }
        case 'contact':
          contact = child.text;
          final pri = child.attrs['priority'];
          if (pri != null && pri.isNotEmpty) {
            final v = double.tryParse(pri);
            if (v == null || v.isNaN || v < 0 || v > 1) {
              throw FormatException(
                '<contact priority="$pri"> out of range 0.0..1.0',
              );
            }
            contactPriority = v;
          }
        case 'note':
          note ??= child.text;
        case 'timestamp':
          timestamp = _parseTimestamp(child.text);
        default:
          break;
      }
    }
    if (status == null) {
      throw FormatException('<tuple id="$id"> missing <status><basic>');
    }
    return PresenceTuple(
      id: id,
      status: status,
      contact: contact,
      contactPriority: contactPriority,
      note: note,
      timestamp: timestamp,
    );
  }

  static BasicStatus _parseBasic(String raw) {
    final t = raw.trim();
    for (final v in BasicStatus.values) {
      if (v.token == t) return v;
    }
    throw FormatException('unknown <basic> value "$raw"');
  }

  static DateTime _parseTimestamp(String raw) {
    final t = raw.trim();
    final parsed = DateTime.tryParse(t);
    if (parsed == null) {
      throw FormatException('invalid <timestamp> "$raw"');
    }
    return parsed.toUtc();
  }
}

// ===========================================================================
// Minimal XML reader covering the PIDF subset: elements with attributes,
// text content (with the five named entities and numeric char refs), CDATA,
// XML declaration, and comments. Not a general-purpose XML parser — DTDs,
// processing instructions other than `<?xml ?>`, and external entities are
// not supported.
// ===========================================================================

class _XmlElement {
  _XmlElement({
    required this.qName,
    required this.localName,
    required this.namespace,
    required this.attrs,
    required this.children,
  });

  final String qName;
  final String localName;
  final String? namespace;
  final Map<String, String> attrs;
  final List<Object> children; // String (text) or _XmlElement

  Iterable<_XmlElement> get elements => children.whereType<_XmlElement>();

  /// Concatenated text content of direct text children (no recursion
  /// into element children), trimmed of leading/trailing whitespace.
  String get text {
    final sb = StringBuffer();
    for (final c in children) {
      if (c is String) sb.write(c);
    }
    return sb.toString().trim();
  }
}

class _XmlParser {
  _XmlParser(this.src);

  final String src;
  int pos = 0;

  _XmlElement parseDocument() {
    _skipProlog();
    final root = _parseElement(parentNs: const {});
    _skipTrailing();
    if (pos != src.length) {
      throw FormatException('trailing content after root at offset $pos');
    }
    return root;
  }

  void _skipProlog() {
    while (true) {
      _skipWs();
      if (_startsWith('<?')) {
        final end = src.indexOf('?>', pos + 2);
        if (end < 0) {
          throw const FormatException('unterminated processing instruction');
        }
        pos = end + 2;
        continue;
      }
      if (_startsWith('<!--')) {
        final end = src.indexOf('-->', pos + 4);
        if (end < 0) throw const FormatException('unterminated comment');
        pos = end + 3;
        continue;
      }
      if (_startsWith('<!')) {
        // <!DOCTYPE ...> — skip to matching '>'
        final end = src.indexOf('>', pos);
        if (end < 0) throw const FormatException('unterminated <! declaration');
        pos = end + 1;
        continue;
      }
      break;
    }
  }

  void _skipTrailing() {
    while (true) {
      _skipWs();
      if (_startsWith('<!--')) {
        final end = src.indexOf('-->', pos + 4);
        if (end < 0) throw const FormatException('unterminated comment');
        pos = end + 3;
        continue;
      }
      if (_startsWith('<?')) {
        final end = src.indexOf('?>', pos + 2);
        if (end < 0) throw const FormatException('unterminated PI');
        pos = end + 2;
        continue;
      }
      break;
    }
  }

  _XmlElement _parseElement({required Map<String, String> parentNs}) {
    if (!_consume('<')) {
      throw FormatException('expected `<` at offset $pos');
    }
    final qName = _readName();
    final attrs = <String, String>{};
    final xmlnsDecls = <String, String>{};
    while (true) {
      _skipWs();
      if (_peek() == '/' || _peek() == '>') break;
      final attrName = _readName();
      _skipWs();
      if (!_consume('=')) {
        throw FormatException('expected `=` after attribute $attrName at $pos');
      }
      _skipWs();
      final value = _readQuotedAttr();
      if (attrName == 'xmlns') {
        xmlnsDecls[''] = value;
      } else if (attrName.startsWith('xmlns:')) {
        xmlnsDecls[attrName.substring(6)] = value;
      } else {
        attrs[attrName] = value;
      }
    }
    final selfClose = _consume('/');
    if (!_consume('>')) {
      throw FormatException('expected `>` at offset $pos');
    }

    final ns = <String, String>{...parentNs, ...xmlnsDecls};
    final (prefix, local) = _splitQName(qName);
    final namespace = ns[prefix];
    if (prefix.isNotEmpty && namespace == null) {
      throw FormatException('undeclared XML namespace prefix "$prefix"');
    }

    final children = <Object>[];
    if (!selfClose) {
      while (true) {
        if (_startsWith('</')) {
          pos += 2;
          final closeName = _readName();
          _skipWs();
          if (!_consume('>')) {
            throw FormatException('expected `>` closing $closeName at $pos');
          }
          if (closeName != qName) {
            throw FormatException(
              'mismatched close tag: opened <$qName>, closed </$closeName>',
            );
          }
          break;
        }
        if (_startsWith('<!--')) {
          final end = src.indexOf('-->', pos + 4);
          if (end < 0) throw const FormatException('unterminated comment');
          pos = end + 3;
          continue;
        }
        if (_startsWith('<![CDATA[')) {
          final end = src.indexOf(']]>', pos + 9);
          if (end < 0) throw const FormatException('unterminated CDATA');
          children.add(src.substring(pos + 9, end));
          pos = end + 3;
          continue;
        }
        if (_peek() == '<') {
          children.add(_parseElement(parentNs: ns));
          continue;
        }
        if (pos >= src.length) {
          throw FormatException('unexpected EOF inside <$qName>');
        }
        // Text run.
        final start = pos;
        while (pos < src.length && src.codeUnitAt(pos) != 0x3C) {
          pos++;
        }
        if (pos > start) {
          children.add(_decodeEntities(src.substring(start, pos)));
        }
      }
    }

    return _XmlElement(
      qName: qName,
      localName: local,
      namespace: namespace,
      attrs: attrs,
      children: children,
    );
  }

  // ---- low-level helpers ----

  bool _startsWith(String s) => src.startsWith(s, pos);

  String? _peek() => pos < src.length ? src[pos] : null;

  bool _consume(String s) {
    if (_startsWith(s)) {
      pos += s.length;
      return true;
    }
    return false;
  }

  void _skipWs() {
    while (pos < src.length) {
      final c = src.codeUnitAt(pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        pos++;
      } else {
        break;
      }
    }
  }

  String _readName() {
    final start = pos;
    while (pos < src.length) {
      final c = src.codeUnitAt(pos);
      final isName =
          (c >= 0x41 && c <= 0x5A) || // A-Z
          (c >= 0x61 && c <= 0x7A) || // a-z
          (c >= 0x30 && c <= 0x39) || // 0-9
          c == 0x2D || // -
          c == 0x5F || // _
          c == 0x2E || // .
          c == 0x3A; // :
      if (!isName) break;
      pos++;
    }
    if (pos == start) {
      throw FormatException('expected XML name at offset $pos');
    }
    return src.substring(start, pos);
  }

  String _readQuotedAttr() {
    if (pos >= src.length) {
      throw const FormatException('expected quoted attribute value');
    }
    final quote = src.codeUnitAt(pos);
    if (quote != 0x22 && quote != 0x27) {
      throw FormatException('expected quote at offset $pos');
    }
    pos++;
    final start = pos;
    while (pos < src.length && src.codeUnitAt(pos) != quote) {
      pos++;
    }
    if (pos >= src.length) {
      throw const FormatException('unterminated attribute value');
    }
    final raw = src.substring(start, pos);
    pos++; // closing quote
    return _decodeEntities(raw);
  }

  static (String, String) _splitQName(String q) {
    final colon = q.indexOf(':');
    if (colon < 0) return ('', q);
    return (q.substring(0, colon), q.substring(colon + 1));
  }

  static String _decodeEntities(String s) {
    if (!s.contains('&')) return s;
    final sb = StringBuffer();
    var i = 0;
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (c != 0x26) {
        sb.writeCharCode(c);
        i++;
        continue;
      }
      final semi = s.indexOf(';', i + 1);
      if (semi < 0) {
        throw FormatException('unterminated entity at offset $i');
      }
      final ent = s.substring(i + 1, semi);
      switch (ent) {
        case 'amp':
          sb.write('&');
        case 'lt':
          sb.write('<');
        case 'gt':
          sb.write('>');
        case 'quot':
          sb.write('"');
        case 'apos':
          sb.write("'");
        default:
          if (ent.startsWith('#x') || ent.startsWith('#X')) {
            final code = int.tryParse(ent.substring(2), radix: 16);
            if (code == null) {
              throw FormatException('bad hex char ref "&$ent;"');
            }
            sb.writeCharCode(code);
          } else if (ent.startsWith('#')) {
            final code = int.tryParse(ent.substring(1));
            if (code == null) {
              throw FormatException('bad dec char ref "&$ent;"');
            }
            sb.writeCharCode(code);
          } else {
            throw FormatException('unknown XML entity "&$ent;"');
          }
      }
      i = semi + 1;
    }
    return sb.toString();
  }
}
