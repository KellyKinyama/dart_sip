/// Structure-aware mutators for SIP fuzzing (ROADMAP T4).
///
/// Each mutator produces a single corrupted [Uint8List] input that is
/// targeted at a specific grammar bug class (missing colon, conflicting
/// Content-Length, embedded CR, malformed SDP, etc.). They are shared
/// between:
///
///   * `tool/fuzz.dart` (long-running CLI),
///   * `test/fuzz_structured_test.dart` (CI smoke test), and
///   * `test/fuzz_corpus_regression_test.dart` (crash-input replay).
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

const String _crlf = '\r\n';

/// Build a syntactically-valid INVITE shell. The structured mutators
/// build atop this template so corruption is targeted at one grammar
/// rule at a time.
Uint8List buildInviteShell({
  String body = '',
  String contentType = 'text/plain',
}) {
  final bodyBytes = utf8.encode(body);
  final hdr = StringBuffer()
    ..write('INVITE sip:bob@biloxi.example.com SIP/2.0$_crlf')
    ..write(
      'Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKFUZ$_crlf',
    )
    ..write('Max-Forwards: 70$_crlf')
    ..write('To: Bob <sip:bob@biloxi.example.com>$_crlf')
    ..write('From: Alice <sip:alice@atlanta.example.com>;tag=fuzztag$_crlf')
    ..write('Call-ID: fuzz-call-01@pc33.atlanta.example.com$_crlf')
    ..write('CSeq: 1 INVITE$_crlf')
    ..write('Contact: <sip:alice@pc33.atlanta.example.com>$_crlf');
  if (bodyBytes.isNotEmpty) {
    hdr.write('Content-Type: $contentType$_crlf');
  }
  hdr.write('Content-Length: ${bodyBytes.length}$_crlf$_crlf');
  return Uint8List.fromList([...utf8.encode(hdr.toString()), ...bodyBytes]);
}

String canonicalSdp() =>
    'v=0$_crlf'
    'o=alice 53655765 2353687637 IN IP4 pc33.atlanta.example.com$_crlf'
    's=-$_crlf'
    'c=IN IP4 pc33.atlanta.example.com$_crlf'
    't=0 0$_crlf'
    'm=audio 49170 RTP/AVP 0$_crlf'
    'a=rtpmap:0 PCMU/8000$_crlf';

/// A named structured mutator. Name is used for crash labels.
typedef MutatorFn = Uint8List Function(Random r);

class NamedMutator {
  const NamedMutator(this.name, this.fn);
  final String name;
  final MutatorFn fn;
}

// ---------------------------------------------------------------------------
// Header-grammar mutators.
// ---------------------------------------------------------------------------

Uint8List _injectBefore(String marker, String injection) {
  final shell = utf8.decode(buildInviteShell());
  final i = shell.indexOf(marker);
  if (i < 0) throw StateError('shell template missing $marker');
  final out = shell.replaceRange(i, i, injection);
  return Uint8List.fromList(utf8.encode(out));
}

Uint8List _missingColon(Random r) =>
    _injectBefore('Content-Length:', 'XBroken no colon here$_crlf');

Uint8List _emptyHeaderName(Random r) =>
    _injectBefore('Content-Length:', ': value-with-no-name$_crlf');

Uint8List _whitespaceInHeaderName(Random r) =>
    _injectBefore('Content-Length:', 'X Pad Name: value$_crlf');

Uint8List _nonAsciiHeaderName(Random r) {
  // High-bit byte where a token char is expected.
  final shell = buildInviteShell();
  final inject = utf8.encode('X\u00FFPad: value$_crlf');
  return Uint8List.fromList([
    ...shell.sublist(0, 50),
    ...inject,
    ...shell.sublist(50),
  ]);
}

Uint8List _nullByteInHeaderValue(Random r) {
  final shell = buildInviteShell();
  final inject = [
    ...utf8.encode('X-Pad: pre'),
    0x00,
    ...utf8.encode('post$_crlf'),
  ];
  // Insert before Content-Length: marker.
  final marker = utf8.encode('Content-Length:');
  final at = _indexOfBytes(shell, marker);
  return Uint8List.fromList([
    ...shell.sublist(0, at),
    ...inject,
    ...shell.sublist(at),
  ]);
}

Uint8List _embeddedCRInHeaderValue(Random r) =>
    _injectBefore('Content-Length:', 'X-Pad: value\rwith embedded CR$_crlf');

Uint8List _veryLongHeaderValue(Random r) {
  final padding = 'A' * 16384;
  return _injectBefore('Content-Length:', 'X-Pad: $padding$_crlf');
}

Uint8List _manyHeaders(Random r) {
  final sb = StringBuffer();
  for (var i = 0; i < 2000; i++) {
    sb.write('X-Pad-$i: v$i$_crlf');
  }
  return _injectBefore('Content-Length:', sb.toString());
}

Uint8List _conflictingContentLength(Random r) =>
    _injectBefore('Content-Length:', 'Content-Length: 9999$_crlf');

Uint8List _negativeContentLength(Random r) {
  final shell = utf8.decode(buildInviteShell());
  final out = shell.replaceFirst('Content-Length: 0', 'Content-Length: -42');
  return Uint8List.fromList(utf8.encode(out));
}

Uint8List _hugeContentLength(Random r) {
  final shell = utf8.decode(buildInviteShell());
  final out = shell.replaceFirst(
    'Content-Length: 0',
    'Content-Length: 999999999',
  );
  return Uint8List.fromList(utf8.encode(out));
}

Uint8List _bareLfLineTerminators(Random r) {
  final shell = utf8.decode(buildInviteShell());
  return Uint8List.fromList(utf8.encode(shell.replaceAll('\r\n', '\n')));
}

Uint8List _foldedHeader(Random r) =>
    // Classic line-folding (deprecated by RFC 7230 §3.2.4 but historically
    // allowed by SIP). Make sure the parser either accepts or rejects
    // cleanly without crashing.
    _injectBefore(
      'Content-Length:',
      'X-Pad: first-token$_crlf'
          ' continuation-token$_crlf',
    );

Uint8List _missingFinalCrlf(Random r) {
  final shell = buildInviteShell();
  // Strip the terminating CRLF CRLF.
  return Uint8List.sublistView(shell, 0, shell.length - 2);
}

Uint8List _statusLineMutilated(Random r) {
  return Uint8List.fromList(utf8.encode('SIP/2.0 200\r\n\r\n'));
}

Uint8List _requestLineMissingVersion(Random r) {
  return Uint8List.fromList(utf8.encode('INVITE sip:bob@example.com\r\n\r\n'));
}

Uint8List _requestLineExtraTokens(Random r) {
  return Uint8List.fromList(
    utf8.encode('INVITE sip:bob@example.com SIP/2.0 EXTRA\r\n\r\n'),
  );
}

Uint8List _badStatusCode(Random r) {
  final code = r.nextBool() ? 'ABC' : '${r.nextInt(2000) - 500}';
  return Uint8List.fromList(utf8.encode('SIP/2.0 $code Reason\r\n\r\n'));
}

Uint8List _badCseqMethod(Random r) {
  final shell = utf8.decode(buildInviteShell());
  return Uint8List.fromList(
    utf8.encode(shell.replaceFirst('CSeq: 1 INVITE', 'CSeq: abc XYZ')),
  );
}

Uint8List _badViaBranch(Random r) {
  final shell = utf8.decode(buildInviteShell());
  return Uint8List.fromList(
    utf8.encode(
      shell.replaceFirst(
        'branch=z9hG4bKFUZ',
        'branch=', // empty branch param value
      ),
    ),
  );
}

Uint8List _malformedUriRequestTarget(Random r) {
  final shell = utf8.decode(buildInviteShell());
  return Uint8List.fromList(
    utf8.encode(
      shell.replaceFirst(
        'sip:bob@biloxi.example.com',
        'sip:bob@@@:::not-a-uri',
      ),
    ),
  );
}

// ---------------------------------------------------------------------------
// SDP-grammar mutators (body is application/sdp).
// ---------------------------------------------------------------------------

Uint8List _sdpRemoveProtoVersion(Random r) {
  final body = canonicalSdp().replaceFirst('v=0$_crlf', '');
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpBadPortNumeric(Random r) {
  final body = canonicalSdp().replaceFirst(
    'm=audio 49170',
    'm=audio ${r.nextBool() ? -1 : 70000}',
  );
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpBadPortAlpha(Random r) {
  final body = canonicalSdp().replaceFirst('m=audio 49170', 'm=audio abc');
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpDuplicateM(Random r) {
  final sb = StringBuffer(canonicalSdp());
  for (var i = 0; i < 256; i++) {
    sb.write('m=audio ${49170 + i} RTP/AVP 0$_crlf');
  }
  return buildInviteShell(body: sb.toString(), contentType: 'application/sdp');
}

Uint8List _sdpManyAttributes(Random r) {
  final sb = StringBuffer(canonicalSdp());
  for (var i = 0; i < 2000; i++) {
    sb.write('a=custom-attr-$i:value-$i$_crlf');
  }
  return buildInviteShell(body: sb.toString(), contentType: 'application/sdp');
}

Uint8List _sdpHugeFmtp(Random r) {
  final body = '${canonicalSdp()}a=fmtp:0 ${'X' * 16384}$_crlf';
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpBadConnection(Random r) {
  final body = canonicalSdp().replaceFirst(
    'c=IN IP4 pc33.atlanta.example.com',
    'c=IN', // truncated
  );
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpBitFlipBody(Random r) {
  final body = canonicalSdp().codeUnits.toList();
  for (var i = 0; i < 1 + r.nextInt(5); i++) {
    final at = r.nextInt(body.length);
    body[at] ^= 1 << r.nextInt(8);
  }
  final mutated = String.fromCharCodes(body);
  return buildInviteShell(body: mutated, contentType: 'application/sdp');
}

Uint8List _sdpEmptyAttribute(Random r) {
  final body = '${canonicalSdp()}a=$_crlf';
  return buildInviteShell(body: body, contentType: 'application/sdp');
}

Uint8List _sdpBinaryGarbage(Random r) {
  final body = canonicalSdp();
  final asBytes = utf8.encode(body);
  final insertAt = r.nextInt(asBytes.length);
  final junk = Uint8List(64);
  for (var i = 0; i < junk.length; i++) {
    junk[i] = r.nextInt(256);
  }
  final merged = [
    ...asBytes.sublist(0, insertAt),
    ...junk,
    ...asBytes.sublist(insertAt),
  ];
  // Build shell manually with raw bytes body.
  final shell = buildInviteShell(
    body: 'X' * merged.length,
    contentType: 'application/sdp',
  );
  // Replace the X-fill body with the binary garbage.
  final marker = utf8.encode('\r\n\r\n');
  final at = _indexOfBytes(shell, marker) + marker.length;
  return Uint8List.fromList([...shell.sublist(0, at), ...merged]);
}

Uint8List _sdpContentLengthUnderstated(Random r) {
  final body = canonicalSdp();
  final shell = utf8.decode(
    buildInviteShell(body: body, contentType: 'application/sdp'),
  );
  // Cut declared Content-Length in half.
  final actual = utf8.encode(body).length;
  final tampered = shell.replaceFirst(
    'Content-Length: $actual',
    'Content-Length: ${actual ~/ 2}',
  );
  return Uint8List.fromList(utf8.encode(tampered));
}

Uint8List _sdpContentLengthOverstated(Random r) {
  final body = canonicalSdp();
  final shell = utf8.decode(
    buildInviteShell(body: body, contentType: 'application/sdp'),
  );
  final actual = utf8.encode(body).length;
  final tampered = shell.replaceFirst(
    'Content-Length: $actual',
    'Content-Length: ${actual + 4096}',
  );
  return Uint8List.fromList(utf8.encode(tampered));
}

// ---------------------------------------------------------------------------
// Registry.
// ---------------------------------------------------------------------------

const List<NamedMutator> structuredMutators = [
  NamedMutator('header.missing-colon', _missingColon),
  NamedMutator('header.empty-name', _emptyHeaderName),
  NamedMutator('header.whitespace-in-name', _whitespaceInHeaderName),
  NamedMutator('header.non-ascii-name', _nonAsciiHeaderName),
  NamedMutator('header.null-byte-value', _nullByteInHeaderValue),
  NamedMutator('header.embedded-cr-value', _embeddedCRInHeaderValue),
  NamedMutator('header.very-long-value', _veryLongHeaderValue),
  NamedMutator('header.many-headers', _manyHeaders),
  NamedMutator('header.conflicting-content-length', _conflictingContentLength),
  NamedMutator('header.negative-content-length', _negativeContentLength),
  NamedMutator('header.huge-content-length', _hugeContentLength),
  NamedMutator('header.bare-lf', _bareLfLineTerminators),
  NamedMutator('header.folded', _foldedHeader),
  NamedMutator('header.missing-final-crlf', _missingFinalCrlf),
  NamedMutator('start.status-mutilated', _statusLineMutilated),
  NamedMutator('start.request-missing-version', _requestLineMissingVersion),
  NamedMutator('start.request-extra-tokens', _requestLineExtraTokens),
  NamedMutator('start.bad-status-code', _badStatusCode),
  NamedMutator('header.bad-cseq-method', _badCseqMethod),
  NamedMutator('header.bad-via-branch', _badViaBranch),
  NamedMutator('header.malformed-request-uri', _malformedUriRequestTarget),
  NamedMutator('sdp.no-proto-version', _sdpRemoveProtoVersion),
  NamedMutator('sdp.bad-port-numeric', _sdpBadPortNumeric),
  NamedMutator('sdp.bad-port-alpha', _sdpBadPortAlpha),
  NamedMutator('sdp.duplicate-m', _sdpDuplicateM),
  NamedMutator('sdp.many-attributes', _sdpManyAttributes),
  NamedMutator('sdp.huge-fmtp', _sdpHugeFmtp),
  NamedMutator('sdp.bad-connection', _sdpBadConnection),
  NamedMutator('sdp.bit-flip', _sdpBitFlipBody),
  NamedMutator('sdp.empty-attribute', _sdpEmptyAttribute),
  NamedMutator('sdp.binary-garbage', _sdpBinaryGarbage),
  NamedMutator('sdp.cl-understated', _sdpContentLengthUnderstated),
  NamedMutator('sdp.cl-overstated', _sdpContentLengthOverstated),
];

int _indexOfBytes(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i <= haystack.length - needle.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}
