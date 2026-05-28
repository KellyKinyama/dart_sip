import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

Uint8List _wire(String s) =>
    Uint8List.fromList(utf8.encode(s.replaceAll('\n', '\r\n')));

void main() {
  const parser = SipParser();

  group('start line', () {
    test('parses a basic INVITE request line', () {
      final msg = parser.parse(
        _wire(
          'INVITE sip:bob@biloxi.example.com SIP/2.0\n'
          'Max-Forwards: 70\n'
          'Content-Length: 0\n'
          '\n',
        ),
      );
      expect(msg, isA<SipRequest>());
      final req = msg as SipRequest;
      expect(req.method, 'INVITE');
      expect(req.requestUri, 'sip:bob@biloxi.example.com');
      expect(req.sipVersion, 'SIP/2.0');
      expect(req.bodyLength, 0);
    });

    test('parses a basic 200 OK response line', () {
      final msg = parser.parse(
        _wire(
          'SIP/2.0 200 OK\n'
          'Content-Length: 0\n'
          '\n',
        ),
      );
      expect(msg, isA<SipResponse>());
      final res = msg as SipResponse;
      expect(res.statusCode, 200);
      expect(res.reasonPhrase, 'OK');
    });

    test('rejects bogus status code', () {
      expect(
        () => parser.parse(_wire('SIP/2.0 xx OK\nContent-Length: 0\n\n')),
        throwsA(isA<SipParseError>()),
      );
    });
  });

  group('headers', () {
    test('expands compact forms and lowercases names', () {
      final msg = parser.parse(
        _wire(
          'OPTIONS sip:carol@chicago.example.com SIP/2.0\n'
          'v: SIP/2.0/UDP pc33.atlanta.example.com;branch=z9hG4bK776asdhds\n'
          'f: "Alice" <sip:alice@atlanta.example.com>;tag=1928301774\n'
          't: Bob <sip:bob@biloxi.example.com>\n'
          'i: a84b4c76e66710\n'
          'CSeq: 63104 OPTIONS\n'
          'l: 0\n'
          '\n',
        ),
      );
      expect(msg.firstHeader('via'), isNotNull);
      expect(msg.firstHeader('from'), isNotNull);
      expect(msg.firstHeader('to'), isNotNull);
      expect(msg.firstHeader('call-id')?.value(), 'a84b4c76e66710');
      expect(msg.firstHeader('content-length')?.value(), '0');
    });

    test('handles folded (continuation) header values', () {
      final msg = parser.parse(
        _wire(
          'INVITE sip:bob@biloxi.example.com SIP/2.0\n'
          'Subject: a long\n'
          ' subject line\n'
          '\tcontinued again\n'
          'Content-Length: 0\n'
          '\n',
        ),
      );
      final subj = msg.firstHeader('subject');
      expect(subj, isNotNull);
      // Folded whitespace is preserved literally in the byte range; we
      // simply require the trailing chunk to be present.
      expect(subj!.value().contains('continued again'), isTrue);
    });

    test('honours Content-Length to delimit the body', () {
      const sdp = 'v=0\r\no=- 0 0 IN IP4 0.0.0.0\r\n';
      final body = utf8.encode(sdp);
      final head = utf8.encode(
        'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
        'Content-Type: application/sdp\r\n'
        'Content-Length: ${body.length}\r\n'
        '\r\n',
      );
      final wire = Uint8List(head.length + body.length)
        ..setRange(0, head.length, head)
        ..setRange(head.length, head.length + body.length, body);
      final msg = parser.parse(wire);
      expect(msg.bodyLength, body.length);
      expect(utf8.decode(msg.bodyBytes()), sdp);
    });

    test('rejects Content-Length larger than the buffer', () {
      expect(
        () => parser.parse(
          _wire(
            'INVITE sip:bob@biloxi.example.com SIP/2.0\n'
            'Content-Length: 999\n'
            '\n',
          ),
        ),
        throwsA(isA<SipParseError>()),
      );
    });
  });

  group('RFC 4475 conformance (incremental)', () {
    // §3.1.1.1 wsinv: a valid INVITE crammed with unusual but legal
    // whitespace, tab folding, escaped chars in display names, etc.
    // Phase 0 only asserts that the request line + body length come out
    // right; full structural assertions land with the Via/From/To
    // parsers in Phase 1.
    test('3.1.1.1 wsinv — start line + body length (partial)', () {
      final msg = parser.parse(
        _wire(
          'INVITE sip:vivekg@chair-dnrc.example.com;unknownparam SIP/2.0\n'
          'TO :\n'
          ' sip:vivekg@chair-dnrc.example.com ;   tag    = 1918181833n\n'
          'from   : "J Rosenberg \\\\\\""       <sip:jdrosen@example.com>\n'
          '  ;\n'
          '  tag = 98asjd8\n'
          'MaX-fOrWaRdS: 0068\n'
          'Call-ID: wsinv.ndaksdj@192.0.2.1\n'
          'Content-Length   : 0\n'
          'cseq: 0009\n'
          '  INVITE\n'
          'Via  : SIP  /   2.0\n'
          ' /UDP\n'
          '    192.0.2.2;branch=390skdjuw\n'
          's :\n'
          '\n',
        ),
      );
      expect(msg, isA<SipRequest>());
      final req = msg as SipRequest;
      expect(req.method, 'INVITE');
      expect(req.requestUri, 'sip:vivekg@chair-dnrc.example.com;unknownparam');
      expect(req.bodyLength, 0);
      // Compact 's' (Subject) and case-insensitive 'MaX-fOrWaRdS' resolve.
      expect(req.firstHeader('subject'), isNotNull);
      expect(req.firstHeader('max-forwards')?.value(), '0068');
    });
  });
}
