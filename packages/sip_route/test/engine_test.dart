@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx({
  String method = 'INVITE',
  String host = 'biloxi.example.com',
}) {
  final wire =
      '$method sip:bob@$host SIP/2.0\r\n'
      'Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKeng01\r\n'
      'Max-Forwards: 70\r\n'
      'To: Bob <sip:bob@$host>\r\n'
      'From: Alice <sip:alice@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: eng-1\r\n'
      'CSeq: 1 $method\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('Engine.evaluate', () {
    test('empty rule set returns empty actions', () {
      final eng = Engine(RuleSet(const []));
      expect(eng.evaluate(_ctx()), isEmpty);
    });

    test('no rule matches => empty actions', () {
      final eng = Engine(
        RuleSet([
          Rule(
            predicate: Pred.method('REGISTER'),
            actions: [ForwardSpec.literal('h1')],
          ),
        ]),
      );
      expect(eng.evaluate(_ctx()), isEmpty);
    });

    test('first matching rule wins (order matters)', () {
      final eng = Engine(
        RuleSet([
          Rule(
            name: 'specific',
            predicate: Pred.and([
              Pred.method('INVITE'),
              Pred.requestHost('biloxi.example.com'),
            ]),
            actions: [ForwardSpec.literal('specific.host')],
          ),
          Rule(
            name: 'default',
            predicate: Pred.always,
            actions: [ForwardSpec.literal('default.host')],
          ),
        ]),
      );
      final actions = eng.evaluate(_ctx());
      expect(actions, hasLength(1));
      expect(actions.first, isA<ForwardAction>());
      expect((actions.first as ForwardAction).host, 'specific.host');
    });

    test('forward host template expands at evaluation time', () {
      final eng = Engine(
        RuleSet([
          Rule(
            predicate: Pred.always,
            actions: [ForwardSpec(host: Template.parse(r'edge-$rd'))],
          ),
        ]),
      );
      final r =
          eng.evaluate(_ctx(host: 'biloxi.example.com')).single
              as ForwardAction;
      expect(r.host, 'edge-biloxi.example.com');
    });

    test('multi-action rule resolves every spec in order', () {
      final eng = Engine(
        RuleSet([
          Rule(
            predicate: Pred.always,
            actions: [
              SetHeaderSpec(name: 'X-Tenant', value: Template.literal('gold')),
              SetHeaderSpec(
                name: 'X-Original-Method',
                value: Template.parse(r'$rm'),
              ),
              ForwardSpec.literal('next.hop'),
            ],
          ),
        ]),
      );
      final actions = eng.evaluate(_ctx());
      expect(actions, hasLength(3));
      expect((actions[0] as SetHeaderAction).value, 'gold');
      expect((actions[1] as SetHeaderAction).value, 'INVITE');
      expect((actions[2] as ForwardAction).host, 'next.hop');
    });

    test('reply / drop are resolved with templated reasons', () {
      final eng = Engine(
        RuleSet([
          Rule(
            predicate: Pred.method('REGISTER'),
            actions: [
              ReplySpec(
                statusCode: 403,
                reason: Template.parse(r'register denied for $fU'),
              ),
            ],
          ),
          Rule(
            predicate: Pred.always,
            actions: [DropSpec(Template.parse(r'unhandled $rm from $fU'))],
          ),
        ]),
      );

      final r1 = eng.evaluate(_ctx(method: 'REGISTER')).single as ReplyAction;
      expect(r1.statusCode, 403);
      expect(r1.reason, 'register denied for alice');

      final r2 = eng.evaluate(_ctx(method: 'OPTIONS')).single as DropAction;
      expect(r2.reason, 'unhandled OPTIONS from alice');
    });

    test('evaluateTraced reports matched rule index', () {
      final eng = Engine(
        RuleSet([
          Rule(predicate: Pred.method('REGISTER'), actions: const []),
          Rule(predicate: Pred.method('INVITE'), actions: const []),
          Rule(predicate: Pred.always, actions: const []),
        ]),
      );
      expect(eng.evaluateTraced(_ctx(method: 'REGISTER')).ruleIndex, 0);
      expect(eng.evaluateTraced(_ctx(method: 'INVITE')).ruleIndex, 1);
      expect(eng.evaluateTraced(_ctx(method: 'OPTIONS')).ruleIndex, 2);
    });

    test('no match in evaluateTraced returns -1', () {
      final eng = Engine(
        RuleSet([Rule(predicate: Pred.method('REGISTER'), actions: const [])]),
      );
      expect(eng.evaluateTraced(_ctx(method: 'INVITE')).ruleIndex, -1);
    });
  });
}
