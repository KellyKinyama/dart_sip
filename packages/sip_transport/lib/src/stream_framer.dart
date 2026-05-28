import 'dart:typed_data';

/// Incremental SIP-over-stream framer.
///
/// Stream transports (TCP/TLS/WS) deliver bytes in arbitrary chunks.
/// This class accumulates bytes from successive [add] calls and yields
/// one complete SIP message (header block + body of declared
/// `Content-Length`) per element of the returned [Iterable].
///
/// The framer:
///   * Tolerates RFC 5626 §3.5.1 CRLFCRLF / CRLF "ping" sequences that
///     appear *between* messages (they are silently skipped).
///   * Requires the body length to be advertised via `Content-Length`
///     (or its compact form `l:`). Per RFC 3261 §7.5, a message on a
///     stream transport MUST carry one, with `Content-Length: 0` if
///     there is no body. A missing header is treated as zero anyway,
///     matching the lenient behavior most stacks ship with.
///   * Aborts via [FormatException] on a malformed start-line, an
///     un-parseable `Content-Length`, or a message whose total length
///     would exceed [maxMessageBytes].
final class SipStreamFramer {
  SipStreamFramer({this.maxMessageBytes = 1 << 20}); // 1 MiB

  final int maxMessageBytes;

  Uint8List _buf = Uint8List(0);
  int _expectedBody = -1;
  int _headersEnd = -1;

  /// Append [chunk] to the buffer and yield each complete SIP message
  /// (header block + body) that the new bytes completed.
  Iterable<Uint8List> add(List<int> chunk) sync* {
    if (chunk.isNotEmpty) {
      final next = Uint8List(_buf.length + chunk.length);
      next.setRange(0, _buf.length, _buf);
      next.setRange(_buf.length, next.length, chunk);
      _buf = next;
    }

    while (true) {
      if (_expectedBody == -1) {
        // Skip any leading CRLF/CRLFCRLF keep-alive bytes.
        var start = 0;
        while (start + 1 < _buf.length &&
            _buf[start] == 0x0D &&
            _buf[start + 1] == 0x0A) {
          start += 2;
        }
        if (start > 0) {
          _buf = Uint8List.sublistView(_buf, start);
        }

        final he = _findHeaderEnd(_buf);
        if (he < 0) {
          if (_buf.length > maxMessageBytes) {
            throw FormatException(
              'SIP header block exceeds $maxMessageBytes bytes',
            );
          }
          return;
        }
        _headersEnd = he;
        final cl = _extractContentLength(_buf, he);
        if (cl < 0) {
          throw const FormatException('invalid Content-Length');
        }
        _expectedBody = cl;
      }

      final total = _headersEnd + _expectedBody;
      if (total > maxMessageBytes) {
        throw FormatException('SIP message exceeds $maxMessageBytes bytes');
      }
      if (_buf.length < total) return;

      // Snapshot+copy the completed message and recycle the remainder.
      final out = Uint8List(total)..setRange(0, total, _buf);
      _buf = Uint8List.sublistView(_buf, total);
      _expectedBody = -1;
      _headersEnd = -1;
      yield out;
    }
  }

  /// Bytes accumulated but not yet emitted (for diagnostics / tests).
  int get pendingBytes => _buf.length;

  static int _findHeaderEnd(Uint8List b) {
    final end = b.length - 3;
    for (var i = 0; i < end; i++) {
      if (b[i] == 0x0D &&
          b[i + 1] == 0x0A &&
          b[i + 2] == 0x0D &&
          b[i + 3] == 0x0A) {
        return i + 4;
      }
    }
    return -1;
  }

  static int _extractContentLength(Uint8List b, int headersEnd) {
    // Skip start-line.
    var lineStart = 0;
    while (lineStart + 1 < headersEnd) {
      if (b[lineStart] == 0x0D && b[lineStart + 1] == 0x0A) {
        lineStart += 2;
        break;
      }
      lineStart++;
    }
    // Iterate header lines up to (but not including) the trailing CRLFCRLF.
    while (lineStart < headersEnd - 2) {
      var lineEnd = lineStart;
      while (lineEnd + 1 < headersEnd) {
        if (b[lineEnd] == 0x0D && b[lineEnd + 1] == 0x0A) break;
        lineEnd++;
      }
      final colon = _indexOf(b, lineStart, lineEnd, 0x3A);
      if (colon > lineStart) {
        if (_isContentLengthName(b, lineStart, colon)) {
          var vs = colon + 1;
          while (vs < lineEnd && (b[vs] == 0x20 || b[vs] == 0x09)) {
            vs++;
          }
          var ve = lineEnd;
          while (ve > vs && (b[ve - 1] == 0x20 || b[ve - 1] == 0x09)) {
            ve--;
          }
          if (vs == ve) return -1;
          var n = 0;
          for (var i = vs; i < ve; i++) {
            final c = b[i];
            if (c < 0x30 || c > 0x39) return -1;
            n = n * 10 + (c - 0x30);
            if (n > 1 << 30) return -1;
          }
          return n;
        }
      }
      lineStart = lineEnd + 2;
    }
    return 0;
  }

  static int _indexOf(Uint8List b, int s, int e, int target) {
    for (var i = s; i < e; i++) {
      if (b[i] == target) return i;
    }
    return -1;
  }

  // Lowercase ASCII letter comparison.
  static int _lc(int c) => (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c;

  static bool _isContentLengthName(Uint8List b, int s, int colonAt) {
    var end = colonAt;
    while (end > s && (b[end - 1] == 0x20 || b[end - 1] == 0x09)) {
      end--;
    }
    final len = end - s;
    if (len == 1) return _lc(b[s]) == 0x6C; // 'l' compact form
    const target = <int>[
      0x63, 0x6F, 0x6E, 0x74, 0x65, 0x6E, 0x74, 0x2D, //
      0x6C, 0x65, 0x6E, 0x67, 0x74, 0x68,
    ];
    if (len != target.length) return false;
    for (var i = 0; i < target.length; i++) {
      if (_lc(b[s + i]) != target[i]) return false;
    }
    return true;
  }
}
