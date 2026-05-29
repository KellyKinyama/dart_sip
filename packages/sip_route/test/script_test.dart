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
  String user = 'bob',
  String? extra,
}) {
  final wire =
      '$method sip:$user@$host SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:$user@$host>\r\n'
      'From: Alice <sip:alice@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: sc-1\r\n'
      'CSeq: 1 $method\r\n'
      '${extra == null ? '' : '$extra\r\n'}'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('RouteScript.parse', () {
    test('empty script => empty ruleset', () {
      expect(RouteScript.parse('').isEmpty, isTrue);
    });

    test('default block compiles to always-rule', () {
      final rs = RouteScript.parse('default { forward("h.example", 5060); }');
      final eng = Engine(rs);
      final out = eng.evaluate(_ctx()).single as ForwardAction;
      expect(out.host, 'h.example');
      expect(out.port, 5060);
    });

    test('when method == constant builds method predicate', () {
      const script = '''
        when \$rm == "REGISTER" { reply(403, "no registrar"); }
        default { forward("edge", 5060); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      final r1 = eng.evaluate(_ctx(method: 'REGISTER')).single as ReplyAction;
      expect(r1.statusCode, 403);
      expect(r1.reason, 'no registrar');
      final r2 = eng.evaluate(_ctx()).single as ForwardAction;
      expect(r2.host, 'edge');
    });

    test('&& and || compose correctly', () {
      const script = r'''
        when $rm == "INVITE" && ($rd == "biloxi.example.com" || $rd == "other") {
          forward("matched", 5060);
        }
        default { drop("nope"); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect((eng.evaluate(_ctx()).single as ForwardAction).host, 'matched');
      expect(
        (eng.evaluate(_ctx(host: 'else.example')).single as DropAction).reason,
        'nope',
      );
    });

    test('=~ uses Dart regex on RHS', () {
      const script = r'''
        when $rd =~ "\.example\.com$" { forward("e", 5060); }
        default { drop(); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect((eng.evaluate(_ctx()).single as ForwardAction).host, 'e');
      expect(eng.evaluate(_ctx(host: 'foo.com')).single, isA<DropAction>());
    });

    test('!= and ! negate', () {
      const script = r'''
        when $rm != "INVITE" { drop("not-invite"); }
        when !($rd == "biloxi.example.com") { drop("wrong-host"); }
        default { forward("ok", 5060); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect(
        (eng.evaluate(_ctx(method: 'BYE')).single as DropAction).reason,
        'not-invite',
      );
      expect(
        (eng.evaluate(_ctx(host: 'other')).single as DropAction).reason,
        'wrong-host',
      );
      expect((eng.evaluate(_ctx()).single as ForwardAction).host, 'ok');
    });

    test('has_header() builds a header predicate', () {
      const script = '''
        when has_header("X-Tenant") { forward("tenant", 5060); }
        default { drop(); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect(
        (eng.evaluate(_ctx(extra: 'X-Tenant: gold')).single as ForwardAction)
            .host,
        'tenant',
      );
      expect(eng.evaluate(_ctx()).single, isA<DropAction>());
    });

    test(r'$hdr(Name) == "value" works in expressions', () {
      const script = r'''
        when $hdr(X-Tenant) == "gold" { forward("gold", 5060); }
        default { drop(); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      expect(
        (eng.evaluate(_ctx(extra: 'X-Tenant: gold')).single as ForwardAction)
            .host,
        'gold',
      );
      expect(
        eng.evaluate(_ctx(extra: 'X-Tenant: silver')).single,
        isA<DropAction>(),
      );
    });

    test('string interpolation in actions resolves at evaluate', () {
      const script = r'''
        default {
          set_header("X-From-User", "$fU");
          set_header("X-Original", "$rm $ru");
          forward("h", 5060);
        }
      ''';
      final acts = Engine(RouteScript.parse(script)).evaluate(_ctx());
      expect(acts, hasLength(3));
      expect((acts[0] as SetHeaderAction).value, 'alice');
      expect(
        (acts[1] as SetHeaderAction).value,
        'INVITE sip:bob@biloxi.example.com',
      );
    });

    test(r'\$ escape in string keeps a literal dollar sign', () {
      const script = r'''
        default { set_header("X-Cost", "\$10"); forward("h", 5060); }
      ''';
      final acts = Engine(RouteScript.parse(script)).evaluate(_ctx());
      expect((acts.first as SetHeaderAction).value, r'$10');
    });

    test('drop() with no args is valid', () {
      final acts = Engine(
        RouteScript.parse('default { drop(); }'),
      ).evaluate(_ctx());
      expect((acts.single as DropAction).reason, '');
    });

    test('remove_header strips the named header', () {
      const script = '''
        default {
          remove_header("X-Internal");
          forward("h", 5060);
        }
      ''';
      final acts = Engine(RouteScript.parse(script)).evaluate(_ctx());
      expect(acts.first, isA<RemoveHeaderAction>());
    });

    test('# starts a line comment', () {
      const script = '''
        # leading comment
        default { forward("h", 5060); } # trailing
      ''';
      final acts = Engine(RouteScript.parse(script)).evaluate(_ctx());
      expect((acts.single as ForwardAction).host, 'h');
    });

    test('parse errors carry line/column', () {
      expect(
        () => RouteScript.parse('when { forward("x", 5060); }'),
        throwsA(isA<ScriptError>().having((e) => e.line, 'line', 1)),
      );
      expect(
        () => RouteScript.parse('default forward("x", 5060);'),
        throwsA(isA<ScriptError>()),
      );
      expect(
        () => RouteScript.parse(r'when $nope == "x" { drop(); }'),
        throwsA(isA<ScriptError>()),
      );
      expect(
        () => RouteScript.parse('default { unknown_action(); }'),
        throwsA(isA<ScriptError>()),
      );
    });

    test('forward accepts an optional transport ident', () {
      final acts = Engine(
        RouteScript.parse('default { forward("h", 5061, TLS); }'),
      ).evaluate(_ctx());
      final f = acts.single as ForwardAction;
      expect(f.port, 5061);
      expect(f.transport, 'TLS');
    });

    test('first-match-wins is preserved through the DSL', () {
      const script = r'''
        when $rm == "INVITE" { forward("a", 5060); }
        when $rm == "INVITE" { forward("b", 5060); }
      ''';
      final acts = Engine(RouteScript.parse(script)).evaluate(_ctx());
      expect((acts.single as ForwardAction).host, 'a');
    });
  });
}
