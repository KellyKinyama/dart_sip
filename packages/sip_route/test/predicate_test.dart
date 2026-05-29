@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx({
  String method = 'INVITE',
  String requestUri = 'sip:bob@biloxi.example.com',
}) {
  final wire =
      '$method $requestUri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKpred01\r\n'
      'Max-Forwards: 70\r\n'
      'To: Bob <sip:bob@biloxi.example.com>\r\n'
      'From: Alice <sip:alice@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: pred-1\r\n'
      'CSeq: 1 $method\r\n'
      'X-Tenant: gold\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('Predicate', () {
    test('always / never', () {
      expect(Pred.always.evaluate(_ctx()), isTrue);
      expect(Pred.never.evaluate(_ctx()), isFalse);
    });

    test('method match is case-insensitive', () {
      expect(Pred.method('invite').evaluate(_ctx()), isTrue);
      expect(Pred.method('REGISTER').evaluate(_ctx()), isFalse);
    });

    test('methodIn matches any of the set', () {
      final p = Pred.methodIn(['register', 'invite', 'bye']);
      expect(p.evaluate(_ctx(method: 'INVITE')), isTrue);
      expect(p.evaluate(_ctx(method: 'OPTIONS')), isFalse);
    });

    test('requestHost is case-insensitive', () {
      expect(Pred.requestHost('BILOXI.example.com').evaluate(_ctx()), isTrue);
      expect(Pred.requestHost('other.example').evaluate(_ctx()), isFalse);
    });

    test('requestUser is case-sensitive', () {
      expect(Pred.requestUser('bob').evaluate(_ctx()), isTrue);
      expect(Pred.requestUser('Bob').evaluate(_ctx()), isFalse);
    });

    test('requestHostMatches regex', () {
      expect(
        Pred.requestHostMatches(RegExp(r'\.example\.com$')).evaluate(_ctx()),
        isTrue,
      );
    });

    test('fromDomain / toDomain', () {
      expect(Pred.fromDomain('atlanta.example.com').evaluate(_ctx()), isTrue);
      expect(Pred.toDomain('biloxi.example.com').evaluate(_ctx()), isTrue);
      expect(Pred.fromDomain('elsewhere').evaluate(_ctx()), isFalse);
    });

    test('hasHeader / headerEquals', () {
      expect(Pred.hasHeader('X-Tenant').evaluate(_ctx()), isTrue);
      expect(Pred.hasHeader('X-Missing').evaluate(_ctx()), isFalse);
      expect(Pred.headerEquals('X-Tenant', 'gold').evaluate(_ctx()), isTrue);
      expect(Pred.headerEquals('X-Tenant', 'silver').evaluate(_ctx()), isFalse);
    });

    test('and short-circuits and is associative', () {
      final p = Pred.and([
        Pred.method('INVITE'),
        Pred.requestHost('biloxi.example.com'),
        Pred.hasHeader('X-Tenant'),
      ]);
      expect(p.evaluate(_ctx()), isTrue);

      final p2 = Pred.and([Pred.method('INVITE'), Pred.never]);
      expect(p2.evaluate(_ctx()), isFalse);

      // and([single]) == single.
      expect(Pred.and([Pred.method('INVITE')]).evaluate(_ctx()), isTrue);

      // and([]) == always.
      expect(Pred.and(const []).evaluate(_ctx()), isTrue);
    });

    test('or short-circuits and is associative', () {
      final p = Pred.or([Pred.method('REGISTER'), Pred.method('INVITE')]);
      expect(p.evaluate(_ctx()), isTrue);

      expect(
        Pred.or([Pred.method('REGISTER'), Pred.method('BYE')]).evaluate(_ctx()),
        isFalse,
      );

      // or([]) == never.
      expect(Pred.or(const []).evaluate(_ctx()), isFalse);
    });

    test('not inverts', () {
      expect(Pred.not(Pred.never).evaluate(_ctx()), isTrue);
      expect(Pred.not(Pred.always).evaluate(_ctx()), isFalse);
    });

    test('De Morgan: not(and(a,b)) == or(not a, not b)', () {
      final a = Pred.method('INVITE');
      final b = Pred.requestHost('biloxi.example.com');
      final lhs = Pred.not(Pred.and([a, b]));
      final rhs = Pred.or([Pred.not(a), Pred.not(b)]);
      for (final m in ['INVITE', 'REGISTER']) {
        for (final h in ['sip:bob@biloxi.example.com', 'sip:bob@elsewhere']) {
          final c = _ctx(method: m, requestUri: h);
          expect(
            lhs.evaluate(c),
            rhs.evaluate(c),
            reason: 'De Morgan violated for method=$m uri=$h',
          );
        }
      }
    });
  });
}
