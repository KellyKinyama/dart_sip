@Tags(['unit'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx(String sourceIp) {
  const wire =
      'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'From: Alice <sip:a@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: cidr-1\r\n'
      'CSeq: 1 INVITE\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
    source: Endpoint(
      address: InternetAddress(sourceIp),
      port: 5060,
      protocol: TransportProtocol.udp,
    ),
  );
}

void main() {
  group('CidrRange', () {
    test('IPv4 /24 includes inside, excludes outside', () {
      final r = CidrRange.parse('10.0.0.0/24');
      expect(r.contains(InternetAddress('10.0.0.1')), isTrue);
      expect(r.contains(InternetAddress('10.0.0.255')), isTrue);
      expect(r.contains(InternetAddress('10.0.1.0')), isFalse);
    });

    test('IPv4 /0 matches every address', () {
      final r = CidrRange.parse('0.0.0.0/0');
      expect(r.contains(InternetAddress('1.2.3.4')), isTrue);
      expect(r.contains(InternetAddress('255.255.255.255')), isTrue);
    });

    test('IPv4 /32 is exact host', () {
      final r = CidrRange.parse('192.0.2.5/32');
      expect(r.contains(InternetAddress('192.0.2.5')), isTrue);
      expect(r.contains(InternetAddress('192.0.2.6')), isFalse);
    });

    test('IPv6 /64 inside / outside', () {
      final r = CidrRange.parse('2001:db8::/32');
      expect(r.contains(InternetAddress('2001:db8::1')), isTrue);
      expect(r.contains(InternetAddress('2001:db9::1')), isFalse);
    });

    test('cross-family lookup is false', () {
      final r = CidrRange.parse('10.0.0.0/8');
      expect(r.contains(InternetAddress('2001:db8::1')), isFalse);
    });

    test('malformed CIDR throws FormatException', () {
      expect(() => CidrRange.parse('10.0.0.0'), throwsFormatException);
      expect(() => CidrRange.parse('10.0.0.0/33'), throwsFormatException);
      expect(() => CidrRange.parse('not-an-ip/8'), throwsFormatException);
    });
  });

  group('Pred.sourceInCidr', () {
    test('matches request from inside network', () {
      final p = Pred.sourceInCidr('10.0.0.0/8');
      expect(p.evaluate(_ctx('10.5.6.7')), isTrue);
      expect(p.evaluate(_ctx('11.0.0.1')), isFalse);
    });

    test('null source evaluates to false', () {
      const wire =
          'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
          'Max-Forwards: 70\r\n'
          'To: <sip:bob@biloxi.example.com>\r\n'
          'From: Alice <sip:a@atlanta.example.com>;tag=t1\r\n'
          'Call-ID: cidr-2\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n\r\n';
      final ctx = MessageContext(
        request:
            _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
      );
      expect(Pred.sourceInCidr('10.0.0.0/8').evaluate(ctx), isFalse);
    });
  });

  group('DSL source_in_cidr', () {
    test('routes only requests from the trusted range', () {
      const script = '''
        when source_in_cidr("10.0.0.0/8") { forward("trusted", 5060); }
        default { reply(403, "untrusted"); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect(eng.evaluate(_ctx('10.1.2.3')).single, isA<ForwardAction>());
      expect(eng.evaluate(_ctx('192.0.2.1')).single, isA<ReplyAction>());
    });

    test('malformed range surfaces as ScriptError', () {
      expect(
        () => RouteScript.parse('when source_in_cidr("nope") { drop(); }'),
        throwsA(isA<ScriptError>()),
      );
    });
  });
}
