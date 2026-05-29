@Tags(['fsm-property'])
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();
const _cases = 1000;

const _methods = ['INVITE', 'REGISTER', 'OPTIONS', 'BYE', 'MESSAGE', 'NOTIFY'];

String _randomLabel(Random r) {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final n = 3 + r.nextInt(7);
  return String.fromCharCodes(
    Iterable.generate(
      n,
      (_) => alphabet.codeUnitAt(r.nextInt(alphabet.length)),
    ),
  );
}

String _randomHost(Random r) => '${_randomLabel(r)}.${_randomLabel(r)}.example';

MessageContext _randomContext(Random r) {
  final method = _methods[r.nextInt(_methods.length)];
  final host = _randomHost(r);
  final user = _randomLabel(r);
  final cseq = 1 + r.nextInt(1 << 20);
  final wire =
      '$method sip:$user@$host SIP/2.0\r\n'
      'Via: SIP/2.0/UDP ${_randomHost(r)}:5060;branch=z9hG4bK${_randomLabel(r)}\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:$user@$host>\r\n'
      'From: <sip:${_randomLabel(r)}@${_randomHost(r)}>;tag=${_randomLabel(r)}\r\n'
      'Call-ID: ${_randomLabel(r)}@${_randomHost(r)}\r\n'
      'CSeq: $cseq $method\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('routing properties', () {
    test('PR1: literal templates expand to their source text', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA001 ^ i);
        final s = _randomLabel(r);
        final t = Template.literal(s);
        expect(t.expand(_randomContext(r)), s, reason: 'literal#$i source=$s');
      }
    });

    test('PR2: single-var templates equal the resolver output (or empty)', () {
      const names = [
        'rm',
        'ru',
        'rU',
        'rd',
        'fU',
        'fd',
        'tU',
        'td',
        'ci',
        'cs',
        'cm',
      ];
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA002 ^ i);
        final ctx = _randomContext(r);
        final name = names[r.nextInt(names.length)];
        final expanded = Template.parse('\$$name').expand(ctx);
        final resolved = resolvePseudoVar(name, ctx) ?? '';
        expect(expanded, resolved, reason: 'var=$name iter=$i');
      }
    });

    test(r'PR3: $$ escape always renders a single literal $', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA003 ^ i);
        final ctx = _randomContext(r);
        final t = Template.parse(r'$$' * (1 + r.nextInt(8)));
        expect(t.expand(ctx), '\$' * (t.source.length ~/ 2));
      }
    });

    test('PR4: Engine first-match wins — appending rules cannot demote', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA004 ^ i);
        final ctx = _randomContext(r);
        final baseRule = Rule(
          predicate: Pred.always,
          actions: [ForwardSpec.literal('always')],
        );
        final extra = Rule(
          predicate: Pred.always,
          actions: [ForwardSpec.literal('shadowed')],
        );
        final eng1 = Engine(RuleSet([baseRule]));
        final eng2 = Engine(RuleSet([baseRule, extra]));
        final a1 = (eng1.evaluate(ctx).single as ForwardAction).host;
        final a2 = (eng2.evaluate(ctx).single as ForwardAction).host;
        expect(a2, a1, reason: 'second always-rule must not preempt first');
      }
    });

    test('PR5: De Morgan holds across random contexts', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA005 ^ i);
        final ctx = _randomContext(r);
        final a = Pred.method(_methods[r.nextInt(_methods.length)]);
        final b = Pred.requestHost(_randomHost(r));
        final lhs = Pred.not(Pred.and([a, b]));
        final rhs = Pred.or([Pred.not(a), Pred.not(b)]);
        expect(lhs.evaluate(ctx), rhs.evaluate(ctx), reason: 'iter $i');
      }
    });

    test('PR6: every parseable template expands without throwing', () {
      // Build random valid templates by sampling from known pseudo-vars.
      final names = knownPseudoVarNames
          .where((n) => n != 'hdr') // hdr needs an argument
          .toList();
      for (var i = 0; i < _cases; i++) {
        final r = Random(0xA006 ^ i);
        final ctx = _randomContext(r);
        final sb = StringBuffer();
        final pieces = 1 + r.nextInt(6);
        for (var k = 0; k < pieces; k++) {
          if (r.nextBool()) {
            sb.write(_randomLabel(r));
            sb.write(' ');
          } else {
            sb.write('\$');
            sb.write(names[r.nextInt(names.length)]);
            sb.write(' ');
          }
        }
        final tpl = Template.parse(sb.toString());
        // Must not throw on expand.
        tpl.expand(ctx);
      }
    });
  });
}
