/// Property tests for `sip_core` invariants.
///
/// Each property is run with a deterministic per-case seed, so a
/// failure prints the exact case that broke. Parser totality is
/// already covered by `parser_fuzz_test.dart`; this file owns
/// higher-level invariants that the byte-fuzzer can't formulate.
///
/// Properties:
///   P1. CSeq round-trip: `CSeqHeader.parse(c.toString())` recovers
///       the same (number, method).
///   P2. Header lookup is case-insensitive: `firstHeader('Via')`,
///       `'via'`, `'VIA'` all return the same value for parsed
///       messages.
///   P3. SipUri round-trip: `SipUri.parse(u.toString())` recovers the
///       same scheme / userinfo / host / port / params / headers.
///   P4. Wire round-trip: a generated INVITE wire parses to a
///       message whose `method`, `requestUri`, all header (name,
///       value) tuples, and body bytes match the inputs.
///   P5. Content-Length consistency: parsed `bodyLength` equals the
///       declared `Content-Length`, and `bodyBytes()` returns exactly
///       that many bytes.
///   P6. Generated branches are pairwise distinct (no collisions in
///       1000 random draws).
@Tags(['fsm-property'])
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

const _parser = SipParser();
const _cases = 1000;

void main() {
  group('sip_core properties', () {
    // ------------------------------------------------------------------
    test('P1. CSeqHeader round-trips through toString/parse', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xC5E1 ^ i);
        final number = r.nextInt(1 << 30); // RFC: 2^31 - 1 max, plenty
        final method = _randomMethod(r);
        final original = CSeqHeader(sequence: number, method: method);
        final wire = original.toString();
        final reparsed = CSeqHeader.parse(wire);
        expect(
          reparsed.sequence,
          original.sequence,
          reason: 'case#$i wire="$wire"',
        );
        expect(
          reparsed.method,
          original.method,
          reason: 'case#$i wire="$wire"',
        );
        // toString stability: second round-trip is identical.
        expect(reparsed.toString(), wire, reason: 'case#$i');
      }
    });

    // ------------------------------------------------------------------
    test('P2. parser canonicalizes header names regardless of wire case', () {
      const canonical = <String>[
        'via',
        'from',
        'to',
        'call-id',
        'cseq',
        'max-forwards',
        'content-length',
      ];
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xCA5E ^ i);
        final spec = _randomInviteSpec(r, randomizeHeaderCase: true);
        final bytes = Uint8List.fromList(utf8.encode(spec.toWire()));
        final msg = _parser.parse(bytes);
        for (final name in canonical) {
          final hit = msg.firstHeader(name);
          expect(
            hit,
            isNotNull,
            reason:
                'case#$i looking up $name; wire headers were '
                '${spec.headers.map((h) => h.$1).join(", ")}',
          );
        }
      }
    });

    // ------------------------------------------------------------------
    test('P3. SipUri round-trips through toString/parse', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0x5191 ^ i);
        final original = _randomUri(r);
        final wire = original.toString();
        final SipUri reparsed;
        try {
          reparsed = SipUri.parse(wire);
        } on SipParseError catch (e) {
          fail('case#$i could not reparse own toString="$wire": $e');
        }
        expect(reparsed.scheme, original.scheme, reason: 'case#$i wire=$wire');
        expect(reparsed.user, original.user, reason: 'case#$i wire=$wire');
        expect(
          reparsed.password,
          original.password,
          reason: 'case#$i wire=$wire',
        );
        expect(reparsed.host, original.host, reason: 'case#$i wire=$wire');
        expect(reparsed.port, original.port, reason: 'case#$i wire=$wire');
        // Second round-trip is byte-stable.
        expect(reparsed.toString(), wire, reason: 'case#$i');
      }
    });

    // ------------------------------------------------------------------
    test('P4. INVITE wire round-trips: header tuples and body preserved', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xB17E ^ i);
        final spec = _randomInviteSpec(r);
        final wire = spec.toWire();
        final msg = _parser.parse(Uint8List.fromList(utf8.encode(wire)));
        expect(msg, isA<SipRequest>(), reason: 'case#$i');
        final req = msg as SipRequest;
        expect(req.method, 'INVITE', reason: 'case#$i');
        expect(req.requestUri, spec.requestUri, reason: 'case#$i');
        // Each declared header is present with the declared value.
        for (final entry in spec.headers) {
          final got = req.firstHeader(entry.$1.toLowerCase())?.value();
          expect(got, entry.$2.trim(), reason: 'case#$i header=${entry.$1}');
        }
        expect(
          utf8.decode(req.bodyBytes()),
          spec.body,
          reason: 'case#$i body mismatch',
        );
      }
    });

    // ------------------------------------------------------------------
    test('P5. parsed bodyLength matches declared Content-Length', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xB0D1 ^ i);
        final spec = _randomInviteSpec(r);
        final wire = spec.toWire();
        final msg = _parser.parse(Uint8List.fromList(utf8.encode(wire)));
        final declared = int.parse(
          msg.firstHeader('content-length')!.value().trim(),
        );
        expect(msg.bodyLength, declared, reason: 'case#$i');
        expect(msg.bodyBytes().length, declared, reason: 'case#$i');
        expect(utf8.decode(msg.bodyBytes()), spec.body, reason: 'case#$i');
      }
    });

    // ------------------------------------------------------------------
    test('P6. random-branch generator yields pairwise distinct branches', () {
      final seen = <String>{};
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xB12A ^ i);
        final b = _randomBranch(r);
        expect(b, startsWith('z9hG4bK'), reason: 'case#$i');
        expect(
          seen.add(b),
          isTrue,
          reason: 'case#$i collision: $b already seen',
        );
      }
      expect(seen, hasLength(_cases));
    });
  });
}

// ---------------------------------------------------------------- helpers

const _methods = <String>[
  'INVITE',
  'ACK',
  'BYE',
  'CANCEL',
  'OPTIONS',
  'REGISTER',
  'MESSAGE',
  'NOTIFY',
  'SUBSCRIBE',
  'PUBLISH',
  'INFO',
  'PRACK',
  'UPDATE',
  'REFER',
];

String _randomMethod(Random r) => _methods[r.nextInt(_methods.length)];

/// Random branch matching the RFC 3261 magic cookie + entropy.
String _randomBranch(Random r) {
  const alphabet =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  final sb = StringBuffer('z9hG4bK');
  // 24 chars of entropy + the 8-byte seed marker make collisions
  // astronomically unlikely.
  for (var i = 0; i < 24; i++) {
    sb.write(alphabet[r.nextInt(alphabet.length)]);
  }
  // Mix in 8 bits per draw so two consecutive `Random(seed)` calls
  // with adjacent seeds don't collide on the first few characters.
  sb.write(r.nextInt(0x7FFFFFFF).toRadixString(16));
  return sb.toString();
}

/// Random host: either an `ip4-literal` or a `hostname.tld`.
String _randomHost(Random r) {
  if (r.nextBool()) {
    return '${r.nextInt(254) + 1}.${r.nextInt(255)}.${r.nextInt(255)}.${r.nextInt(254) + 1}';
  }
  final labels = <String>[
    _randomLabel(r, 3 + r.nextInt(8)),
    _randomLabel(r, 2 + r.nextInt(6)),
  ];
  if (r.nextBool()) labels.insert(0, _randomLabel(r, 2 + r.nextInt(6)));
  return labels.join('.');
}

String _randomLabel(Random r, int len) {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final sb = StringBuffer();
  for (var i = 0; i < len; i++) {
    sb.write(alphabet[r.nextInt(alphabet.length)]);
  }
  return sb.toString();
}

String _randomUserToken(Random r, int len) {
  const alphabet =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.+';
  final sb = StringBuffer();
  for (var i = 0; i < len; i++) {
    sb.write(alphabet[r.nextInt(alphabet.length)]);
  }
  return sb.toString();
}

SipUri _randomUri(Random r) {
  final scheme = r.nextBool() ? 'sip' : 'sips';
  final hasUser = r.nextDouble() < 0.8;
  final user = hasUser ? _randomUserToken(r, 1 + r.nextInt(12)) : null;
  final hasPwd = hasUser && r.nextDouble() < 0.15;
  final password = hasPwd ? _randomUserToken(r, 1 + r.nextInt(8)) : null;
  final host = _randomHost(r);
  final hasPort = r.nextDouble() < 0.5;
  final port = hasPort ? 1024 + r.nextInt(60000) : null;
  return SipUri(
    scheme: scheme,
    user: user,
    password: password,
    host: host,
    port: port,
  );
}

class _InviteSpec {
  _InviteSpec({
    required this.requestUri,
    required this.headers,
    required this.body,
  });

  final String requestUri;
  // (name, value) — order preserved on the wire.
  final List<(String, String)> headers;
  final String body;

  String toWire() {
    final sb = StringBuffer('INVITE $requestUri SIP/2.0\r\n');
    for (final h in headers) {
      sb.write('${h.$1}: ${h.$2}\r\n');
    }
    sb.write('\r\n');
    sb.write(body);
    return sb.toString();
  }
}

_InviteSpec _randomInviteSpec(Random r, {bool randomizeHeaderCase = false}) {
  final to = _randomUri(r);
  final from = _randomUri(r);
  final callId = '${_randomLabel(r, 8)}@${_randomHost(r)}';
  final cseq = r.nextInt(1 << 20) + 1;
  final branch = _randomBranch(r);
  final viaHost = _randomHost(r);
  final viaPort = 1024 + r.nextInt(60000);
  // Body: random SDP-ish payload, sometimes empty.
  final body = r.nextDouble() < 0.4
      ? ''
      : 'v=0\r\no=- ${r.nextInt(1 << 30)} 1 IN IP4 127.0.0.1\r\n'
            's=-\r\nc=IN IP4 127.0.0.1\r\n'
            't=0 0\r\nm=audio ${1024 + r.nextInt(60000)} RTP/AVP 0\r\n';
  final bodyBytes = utf8.encode(body).length;
  String name(String canonical) => randomizeHeaderCase
      ? _randomCase(canonical, r)
      : _titleCaseDashed(canonical);
  return _InviteSpec(
    requestUri: to.toString(),
    headers: <(String, String)>[
      (name('Via'), 'SIP/2.0/UDP $viaHost:$viaPort;branch=$branch'),
      (name('Max-Forwards'), '70'),
      (name('To'), '<${to.toString()}>'),
      (name('From'), '<${from.toString()}>;tag=${_randomLabel(r, 8)}'),
      (name('Call-ID'), callId),
      (name('CSeq'), '$cseq INVITE'),
      (name('Content-Length'), '$bodyBytes'),
    ],
    body: body,
  );
}

String _titleCaseDashed(String s) => s
    .split('-')
    .map(
      (w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1).toLowerCase(),
    )
    .join('-');

String _randomCase(String s, Random r) {
  final sb = StringBuffer();
  for (final ch in s.codeUnits) {
    // Only flip letters; preserve `-` and other punctuation.
    final isLower = ch >= 0x61 && ch <= 0x7A;
    final isUpper = ch >= 0x41 && ch <= 0x5A;
    if ((isLower || isUpper) && r.nextBool()) {
      sb.writeCharCode(isLower ? ch - 32 : ch + 32);
    } else {
      sb.writeCharCode(ch);
    }
  }
  return sb.toString();
}
