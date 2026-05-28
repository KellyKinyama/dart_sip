import 'dart:typed_data';

import 'message.dart';
import 'parse_error.dart';

// Byte constants.
const int _cr = 0x0D;
const int _lf = 0x0A;
const int _sp = 0x20;
const int _ht = 0x09;
const int _colon = 0x3A;
const int _digit0 = 0x30;
const int _digit9 = 0x39;
const int _bigA = 0x41;
const int _bigZ = 0x5A;
const int _caseShift = 0x20;

// Compact header forms indexed by lowercase ASCII byte. Faster than a
// 1-char Map lookup on the hot path because no key string is allocated.
final List<String?> _compactByByte = () {
  final out = List<String?>.filled(128, null);
  const m = <int, String>{
    0x61: 'accept-contact',
    0x62: 'referred-by',
    0x63: 'content-type',
    0x64: 'request-disposition',
    0x65: 'content-encoding',
    0x66: 'from',
    0x69: 'call-id',
    0x6B: 'supported',
    0x6C: 'content-length',
    0x6D: 'contact',
    0x6F: 'event',
    0x72: 'refer-to',
    0x73: 'subject',
    0x74: 'to',
    0x75: 'allow-events',
    0x76: 'via',
    0x78: 'session-expires',
    0x79: 'identity',
  };
  m.forEach((k, v) => out[k] = v);
  return out;
}();

/// Byte-oriented SIP message parser.
///
/// Phase 0+1 scope: start-line, header block (with line folding and
/// compact forms), and body separation honouring `Content-Length`.
/// Header values are kept as byte ranges into the original buffer and
/// decoded lazily via [SipHeader.value].
final class SipParser {
  const SipParser();

  /// Parse exactly one SIP message that occupies all of [bytes]. For UDP
  /// this is the natural unit. For TCP framing, slice on the body length
  /// before calling this.
  SipMessage parse(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw SipParseError('empty input', offset: 0);
    }

    // 1. Start line.
    final startLineEnd = _findCrlf(bytes, 0);
    if (startLineEnd < 0) {
      throw SipParseError('missing CRLF after start line', offset: 0);
    }
    final isResponse =
        startLineEnd >= 4 &&
        bytes[0] == 0x53 && // 'S'
        bytes[1] == 0x49 && // 'I'
        bytes[2] == 0x50 && // 'P'
        bytes[3] == 0x2F; // '/'

    // 2. Header block. Reuse one scratch buffer across all header names
    // so we lower-case in place with a single allocation per parse().
    final headers = <SipHeader>[];
    final scratch = Uint8List(64);
    final headerBlockEnd = _parseHeaders(
      bytes,
      startLineEnd + 2,
      headers,
      scratch,
    );

    // 3. Body, sized by Content-Length when present.
    final declared = _contentLengthFromHeaders(bytes, headers);
    final bodyStart = headerBlockEnd;
    final int bodyEnd;
    if (declared == null) {
      bodyEnd = bytes.length;
    } else {
      final wanted = bodyStart + declared;
      if (wanted > bytes.length) {
        throw SipParseError(
          'Content-Length=$declared exceeds buffer '
          '(${bytes.length - bodyStart} bytes available)',
          offset: bodyStart,
        );
      }
      bodyEnd = wanted;
    }

    return isResponse
        ? _buildResponse(bytes, 0, startLineEnd, headers, bodyStart, bodyEnd)
        : _buildRequest(bytes, 0, startLineEnd, headers, bodyStart, bodyEnd);
  }

  // ---------- start line ----------

  SipRequest _buildRequest(
    Uint8List b,
    int lineStart,
    int lineEnd,
    List<SipHeader> headers,
    int bodyStart,
    int bodyEnd,
  ) {
    final firstSp = _indexOf(b, _sp, lineStart, lineEnd);
    if (firstSp <= lineStart) {
      throw SipParseError('malformed request line', offset: lineStart);
    }
    final lastSp = _lastIndexOf(b, _sp, firstSp + 1, lineEnd);
    if (lastSp <= firstSp) {
      throw SipParseError('malformed request line', offset: lineStart);
    }
    if (!(lineEnd - lastSp >= 5 &&
        b[lastSp + 1] == 0x53 &&
        b[lastSp + 2] == 0x49 &&
        b[lastSp + 3] == 0x50 &&
        b[lastSp + 4] == 0x2F)) {
      throw SipParseError('bad SIP-Version', offset: lastSp + 1);
    }
    return SipRequest(
      method: String.fromCharCodes(b, lineStart, firstSp),
      requestUri: String.fromCharCodes(b, firstSp + 1, lastSp),
      sipVersion: String.fromCharCodes(b, lastSp + 1, lineEnd),
      buffer: b,
      headers: headers,
      bodyStart: bodyStart,
      bodyEnd: bodyEnd,
    );
  }

  SipResponse _buildResponse(
    Uint8List b,
    int lineStart,
    int lineEnd,
    List<SipHeader> headers,
    int bodyStart,
    int bodyEnd,
  ) {
    final firstSp = _indexOf(b, _sp, lineStart, lineEnd);
    if (firstSp < 0) {
      throw SipParseError('malformed status line', offset: lineStart);
    }
    final secondSp = _indexOf(b, _sp, firstSp + 1, lineEnd);
    if (secondSp < 0) {
      throw SipParseError('missing reason phrase', offset: lineStart);
    }
    // Status code: exactly three ASCII digits (RFC 3261 §7.2).
    if (secondSp - firstSp != 4) {
      throw SipParseError('bad status code length', offset: firstSp + 1);
    }
    final d0 = b[firstSp + 1];
    final d1 = b[firstSp + 2];
    final d2 = b[firstSp + 3];
    if (d0 < _digit0 ||
        d0 > _digit9 ||
        d1 < _digit0 ||
        d1 > _digit9 ||
        d2 < _digit0 ||
        d2 > _digit9) {
      throw SipParseError('non-numeric status code', offset: firstSp + 1);
    }
    final code = (d0 - _digit0) * 100 + (d1 - _digit0) * 10 + (d2 - _digit0);
    if (code < 100 || code > 699) {
      throw SipParseError(
        'status code $code out of range',
        offset: firstSp + 1,
      );
    }
    return SipResponse(
      sipVersion: String.fromCharCodes(b, lineStart, firstSp),
      statusCode: code,
      reasonPhrase: String.fromCharCodes(b, secondSp + 1, lineEnd),
      buffer: b,
      headers: headers,
      bodyStart: bodyStart,
      bodyEnd: bodyEnd,
    );
  }

  // ---------- header block ----------

  int _parseHeaders(
    Uint8List b,
    int start,
    List<SipHeader> out,
    Uint8List scratch,
  ) {
    var i = start;
    final n = b.length;
    while (i < n) {
      if (b[i] == _cr && i + 1 < n && b[i + 1] == _lf) return i + 2;
      if (b[i] == _lf) return i + 1;

      final lineEnd = _findCrlf(b, i);
      if (lineEnd < 0) {
        throw SipParseError('unterminated header line', offset: i);
      }

      final colon = _indexOf(b, _colon, i, lineEnd);
      if (colon < 0) {
        throw SipParseError('header missing colon', offset: i);
      }

      var nameEnd = colon;
      while (nameEnd > i && (b[nameEnd - 1] == _sp || b[nameEnd - 1] == _ht)) {
        nameEnd--;
      }
      if (nameEnd == i) {
        throw SipParseError('empty header name', offset: i);
      }

      final canonical = _canonicalName(b, i, nameEnd, scratch);

      var vStart = colon + 1;
      while (vStart < lineEnd && (b[vStart] == _sp || b[vStart] == _ht)) {
        vStart++;
      }
      var vEnd = lineEnd;

      var cursor = lineEnd + 2;
      while (cursor < n && (b[cursor] == _sp || b[cursor] == _ht)) {
        final contEnd = _findCrlf(b, cursor);
        if (contEnd < 0) {
          throw SipParseError('unterminated folded header', offset: cursor);
        }
        vEnd = contEnd;
        cursor = contEnd + 2;
      }

      while (vEnd > vStart && (b[vEnd - 1] == _sp || b[vEnd - 1] == _ht)) {
        vEnd--;
      }

      out.add(
        SipHeader(
          name: canonical,
          buffer: b,
          valueStart: vStart,
          valueEnd: vEnd,
        ),
      );
      i = cursor;
    }
    throw SipParseError('header block not terminated', offset: i);
  }

  /// Lower-cases the header name bytes [start..end) into [scratch], then
  /// returns the canonical String, expanding compact forms (1-byte names)
  /// without ever allocating the original-case form.
  String _canonicalName(Uint8List b, int start, int end, Uint8List scratch) {
    final len = end - start;
    if (len == 1) {
      var c = b[start];
      if (c >= _bigA && c <= _bigZ) c |= _caseShift;
      final expanded = c < 128 ? _compactByByte[c] : null;
      return expanded ?? String.fromCharCode(c);
    }
    if (len > scratch.length) {
      return String.fromCharCodes(b, start, end).toLowerCase();
    }
    for (var j = 0; j < len; j++) {
      var c = b[start + j];
      if (c >= _bigA && c <= _bigZ) c |= _caseShift;
      scratch[j] = c;
    }
    return String.fromCharCodes(scratch, 0, len);
  }

  /// Parse Content-Length straight from header value bytes — skips
  /// utf8.decode + int.tryParse on the hot path.
  int? _contentLengthFromHeaders(Uint8List b, List<SipHeader> headers) {
    for (final h in headers) {
      if (h.name == 'content-length') {
        var s = h.valueStart;
        final e = h.valueEnd;
        while (s < e && (b[s] == _sp || b[s] == _ht)) {
          s++;
        }
        var end = e;
        while (end > s && (b[end - 1] == _sp || b[end - 1] == _ht)) {
          end--;
        }
        if (s == end) {
          throw SipParseError('empty Content-Length', offset: h.valueStart);
        }
        var n = 0;
        for (var k = s; k < end; k++) {
          final c = b[k];
          if (c < _digit0 || c > _digit9) {
            throw SipParseError(
              'non-numeric Content-Length',
              offset: h.valueStart,
            );
          }
          n = n * 10 + (c - _digit0);
          if (n > 0x7FFFFFFF) {
            throw SipParseError(
              'Content-Length overflow',
              offset: h.valueStart,
            );
          }
        }
        return n;
      }
    }
    return null;
  }

  // ---------- byte helpers ----------

  static int _findCrlf(Uint8List b, int from) {
    final n = b.length - 1;
    for (var i = from; i < n; i++) {
      if (b[i] == _cr && b[i + 1] == _lf) return i;
    }
    return -1;
  }

  static int _indexOf(Uint8List b, int byte, int from, int toExclusive) {
    for (var i = from; i < toExclusive; i++) {
      if (b[i] == byte) return i;
    }
    return -1;
  }

  static int _lastIndexOf(Uint8List b, int byte, int from, int toExclusive) {
    for (var i = toExclusive - 1; i >= from; i--) {
      if (b[i] == byte) return i;
    }
    return -1;
  }
}
