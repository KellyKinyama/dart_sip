@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx(String wire) {
  final crlf = wire.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  final m = _parser.parse(Uint8List.fromList(crlf.codeUnits));
  return MessageContext(request: m as SipRequest);
}

const _invite = '''INVITE sip:bob@biloxi.example.com:5061 SIP/2.0
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKpv01
Max-Forwards: 70
To: Bob <sip:bob@biloxi.example.com>
From: Alice <sip:alice@atlanta.example.com>;tag=alice-tag
Call-ID: pv-call-01@pc33.atlanta.example.com
CSeq: 314159 INVITE
X-Custom: hello world
Content-Length: 0

''';

void main() {
  group('pseudo-var resolvers', () {
    final ctx = _ctx(_invite);

    test(r'$rm yields method', () {
      expect(resolvePseudoVar('rm', ctx), 'INVITE');
    });
    test(r'$ru yields full request URI', () {
      expect(resolvePseudoVar('ru', ctx), 'sip:bob@biloxi.example.com:5061');
    });
    test(r'$rU yields request username', () {
      expect(resolvePseudoVar('rU', ctx), 'bob');
    });
    test(r'$rd yields request host', () {
      expect(resolvePseudoVar('rd', ctx), 'biloxi.example.com');
    });
    test(r'$rp yields request port when explicit', () {
      expect(resolvePseudoVar('rp', ctx), '5061');
    });
    test(r'$fU yields From username', () {
      expect(resolvePseudoVar('fU', ctx), 'alice');
    });
    test(r'$fd yields From domain', () {
      expect(resolvePseudoVar('fd', ctx), 'atlanta.example.com');
    });
    test(r'$ft yields From tag', () {
      expect(resolvePseudoVar('ft', ctx), 'alice-tag');
    });
    test(r'$tU yields To username', () {
      expect(resolvePseudoVar('tU', ctx), 'bob');
    });
    test(r'$tt is null when To has no tag', () {
      expect(resolvePseudoVar('tt', ctx), isNull);
    });
    test(r'$ci yields Call-ID', () {
      expect(
        resolvePseudoVar('ci', ctx),
        'pv-call-01@pc33.atlanta.example.com',
      );
    });
    test(r'$cs yields CSeq sequence', () {
      expect(resolvePseudoVar('cs', ctx), '314159');
    });
    test(r'$cm yields CSeq method', () {
      expect(resolvePseudoVar('cm', ctx), 'INVITE');
    });
    test(r'$ml yields body length zero', () {
      expect(resolvePseudoVar('ml', ctx), '0');
    });
    test(r'$mb is null when body empty', () {
      expect(resolvePseudoVar('mb', ctx), isNull);
    });
    test(r'$hdr(...) returns named header value', () {
      expect(resolvePseudoVar('hdr', ctx, arg: 'X-Custom'), 'hello world');
    });
    test(r'$hdr(...) is case-insensitive on name', () {
      expect(resolvePseudoVar('hdr', ctx, arg: 'x-CUSTOM'), 'hello world');
    });
    test(r'$hdr(...) returns null for missing header', () {
      expect(resolvePseudoVar('hdr', ctx, arg: 'X-Missing'), isNull);
    });
    test('unknown pseudo-var returns null', () {
      expect(resolvePseudoVar('zz', ctx), isNull);
    });
    test('source-dependent pseudos are null without transport metadata', () {
      expect(resolvePseudoVar('si', ctx), isNull);
      expect(resolvePseudoVar('sp', ctx), isNull);
      expect(resolvePseudoVar('rt', ctx), isNull);
    });
    test('extra resolvers shadow defaults', () {
      final extra = <String, PseudoVarResolver>{'rm': (_, __) => 'OVERRIDE'};
      expect(resolvePseudoVar('rm', ctx, extra: extra), 'OVERRIDE');
    });

    test(r'known names registry is non-empty and contains $rm', () {
      expect(knownPseudoVarNames, contains('rm'));
      expect(isKnownPseudoVar('rm'), isTrue);
      expect(isKnownPseudoVar('does-not-exist'), isFalse);
    });
  });
}
