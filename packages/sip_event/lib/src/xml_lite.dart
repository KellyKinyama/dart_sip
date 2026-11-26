/// Minimal XML reader shared by the event body codecs (PIDF,
/// dialog-info). Internal to sip_event: not exported.
library;

// ===========================================================================
// Minimal XML reader covering the PIDF subset: elements with attributes,
// text content (with the five named entities and numeric char refs), CDATA,
// XML declaration, and comments. Not a general-purpose XML parser — DTDs,
// processing instructions other than `<?xml ?>`, and external entities are
// not supported.
// ===========================================================================

class XmlLiteElement {
  XmlLiteElement({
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
  final List<Object> children; // String (text) or XmlLiteElement

  Iterable<XmlLiteElement> get elements => children.whereType<XmlLiteElement>();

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

class XmlLiteParser {
  XmlLiteParser(this.src);

  final String src;
  int pos = 0;

  XmlLiteElement parseDocument() {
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

  XmlLiteElement _parseElement({required Map<String, String> parentNs}) {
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

    return XmlLiteElement(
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
