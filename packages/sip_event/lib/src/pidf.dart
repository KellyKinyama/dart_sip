import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'xml_lite.dart';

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
    final root = XmlLiteParser(xml).parseDocument();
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

  static PresenceTuple _parseTuple(XmlLiteElement el) {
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
