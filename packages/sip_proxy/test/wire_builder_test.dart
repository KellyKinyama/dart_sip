import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Uint8List _wire(String s) => Uint8List.fromList(utf8.encode(s));

const _invite =
    'INVITE sip:bob@example.com SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKabc\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@example.com>\r\n'
    'From: <sip:alice@example.com>;tag=a\r\n'
    'Call-ID: c1\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

void main() {
  group('SipWireBuilder', () {
    test('round-trips an unchanged message and recomputes Content-Length', () {
      final msg = _parser.parse(_wire(_invite));
      final out = SipWireBuilder.from(msg).build();
      final reparsed = _parser.parse(out) as SipRequest;
      expect(reparsed.method, 'INVITE');
      expect(reparsed.requestUri, 'sip:bob@example.com');
      expect(reparsed.firstHeader('content-length')!.value().trim(), '0');
      expect(
        reparsed.firstHeader('via')!.value(),
        'SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKabc',
      );
    });

    test('prepends a header at the top of the header block', () {
      final msg = _parser.parse(_wire(_invite));
      final out = SipWireBuilder.from(msg)
        ..prependHeader('via', 'SIP/2.0/UDP 10.0.0.99:5060;branch=z9hG4bKnew');
      final reparsed = _parser.parse(out.build()) as SipRequest;
      final vias = reparsed.parseVias();
      expect(vias.length, 2);
      expect(vias.first.host, '10.0.0.99');
      expect(vias.first.branch, 'z9hG4bKnew');
      expect(vias[1].host, '10.0.0.1');
    });

    test('replaces an existing header value', () {
      final msg = _parser.parse(_wire(_invite));
      final out = SipWireBuilder.from(msg)
        ..replaceFirstHeader('max-forwards', '69');
      final reparsed = _parser.parse(out.build()) as SipRequest;
      expect(reparsed.firstHeader('max-forwards')!.value().trim(), '69');
    });

    test('removes a header', () {
      final msg = _parser.parse(_wire(_invite));
      final out = SipWireBuilder.from(msg)..removeFirstHeader('max-forwards');
      final reparsed = _parser.parse(out.build()) as SipRequest;
      expect(reparsed.firstHeader('max-forwards'), isNull);
    });

    test('updates Content-Length when body changes', () {
      final msg = _parser.parse(_wire(_invite));
      final out = SipWireBuilder.from(msg)..setBody(utf8.encode('hello'));
      final bytes = out.build();
      final reparsed = _parser.parse(bytes) as SipRequest;
      expect(reparsed.firstHeader('content-length')!.value().trim(), '5');
      expect(utf8.decode(reparsed.bodyBytes()), 'hello');
    });

    test('emits exactly one Content-Length even if source had one', () {
      final msg = _parser.parse(_wire(_invite));
      final bytes = SipWireBuilder.from(msg).build();
      final ascii = utf8.decode(bytes);
      final clCount = 'Content-Length'.allMatches(ascii).length;
      expect(clCount, 1);
    });

    test('rejects header names with upper-case characters', () {
      final msg = _parser.parse(_wire(_invite));
      final b = SipWireBuilder.from(msg);
      expect(() => b.prependHeader('Via', 'x'), throwsArgumentError);
      expect(
        () => b.replaceFirstHeader('Max-Forwards', '1'),
        throwsArgumentError,
      );
    });

    test('round-trips a response message', () {
      const ok =
          'SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKabc\r\n'
          'Via: SIP/2.0/UDP 10.0.0.2:5060;branch=z9hG4bKxyz\r\n'
          'From: <sip:alice@example.com>;tag=a\r\n'
          'To: <sip:bob@example.com>;tag=b\r\n'
          'Call-ID: c1\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n'
          '\r\n';
      final msg = _parser.parse(_wire(ok)) as SipResponse;
      final out = SipWireBuilder.from(msg)..removeFirstHeader('via');
      final reparsed = _parser.parse(out.build()) as SipResponse;
      expect(reparsed.statusCode, 200);
      final vias = reparsed.parseVias();
      expect(vias.length, 1);
      expect(vias.first.host, '10.0.0.2');
    });
  });
}
