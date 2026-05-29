@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx() {
  const wire = '''INVITE sip:bob@biloxi.example.com SIP/2.0
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKtpl01
Max-Forwards: 70
To: Bob <sip:bob@biloxi.example.com>
From: Alice <sip:alice@atlanta.example.com>;tag=alice-tag
Call-ID: tpl-call-01
CSeq: 1 INVITE
Content-Length: 0

''';
  final crlf = wire.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(crlf.codeUnits)) as SipRequest,
  );
}

void main() {
  group('Template.parse', () {
    test('pure literal stays literal', () {
      final t = Template.parse('hello world');
      expect(t.isStatic, isTrue);
      expect(t.expand(_ctx()), 'hello world');
    });

    test(r'$$ is an escape for a literal dollar sign', () {
      final t = Template.parse(r'price: $$10');
      expect(t.isStatic, isTrue);
      expect(t.expand(_ctx()), r'price: $10');
    });

    test('single variable reference expands', () {
      final t = Template.parse(r'method=$rm');
      expect(t.isStatic, isFalse);
      expect(t.expand(_ctx()), 'method=INVITE');
    });

    test('multiple variables interleaved with literals', () {
      final t = Template.parse(r'$rm $ru from $fU@$fd');
      expect(
        t.expand(_ctx()),
        'INVITE sip:bob@biloxi.example.com from alice@atlanta.example.com',
      );
    });

    test(r'argumented variable: $hdr(Call-ID)', () {
      final t = Template.parse(r'id=$hdr(Call-ID)');
      expect(t.expand(_ctx()), 'id=tpl-call-01');
    });

    test('null-resolving var renders as empty string', () {
      final t = Template.parse(r'tag=[$tt]');
      expect(t.expand(_ctx()), 'tag=[]');
    });

    test('unknown variable name throws at parse time', () {
      expect(() => Template.parse(r'$nope'), throwsA(isA<TemplateError>()));
    });

    test('empty variable name (\$ at EOF) throws', () {
      expect(() => Template.parse(r'literal $'), throwsA(isA<TemplateError>()));
    });

    test('unterminated argument throws', () {
      expect(() => Template.parse(r'$hdr(Foo'), throwsA(isA<TemplateError>()));
    });

    test('extraNames lets unknown var parse cleanly', () {
      final t = Template.parse(r'$custom', extraNames: {'custom'});
      // Without resolver it expands to ''.
      expect(t.expand(_ctx()), '');
      // With resolver it expands to the resolver's value.
      expect(
        t.expand(_ctx(), extraResolvers: {'custom': (_, __) => 'ok'}),
        'ok',
      );
    });

    test('Template.literal does not interpret \$', () {
      final t = Template.literal(r'pure $rm string');
      expect(t.isStatic, isTrue);
      expect(t.expand(_ctx()), r'pure $rm string');
    });
  });
}
