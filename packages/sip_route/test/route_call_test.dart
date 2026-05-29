@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx({String method = 'INVITE'}) {
  final wire =
      '$method sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'From: Alice <sip:alice@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: rc-1\r\n'
      'CSeq: 1 $method\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('route() blocks', () {
    test('definition + call inlines actions', () {
      const script = '''
        route to_edge {
          set_header("X-Edge", "yes");
          forward("edge.example", 5060);
        }
        default { route(to_edge); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      final out = eng.evaluate(_ctx());
      expect(out, hasLength(2));
      expect(out.first, isA<SetHeaderAction>());
      expect(out.last, isA<ForwardAction>());
    });

    test('nested route calls expand transitively', () {
      const script = '''
        route inner { forward("h", 5060); }
        route outer { set_header("X", "v"); route(inner); }
        default { route(outer); }
      ''';
      final eng = Engine(RouteScript.parse(script));
      final out = eng.evaluate(_ctx());
      expect(out, hasLength(2));
      expect((out.first as SetHeaderAction).name, 'X');
      expect(out.last, isA<ForwardAction>());
    });

    test('direct cycle is rejected', () {
      const script = '''
        route a { route(b); }
        route b { route(a); }
        default { route(a); }
      ''';
      expect(
        () => RouteScript.parse(script),
        throwsA(
          isA<ScriptError>().having(
            (e) => e.message,
            'message',
            contains('cycle'),
          ),
        ),
      );
    });

    test('self-cycle is rejected', () {
      const script = '''
        route loop { route(loop); }
        default { route(loop); }
      ''';
      expect(() => RouteScript.parse(script), throwsA(isA<ScriptError>()));
    });

    test('unknown route name raises ScriptError', () {
      const script = 'default { route(missing); }';
      expect(
        () => RouteScript.parse(script),
        throwsA(
          isA<ScriptError>().having(
            (e) => e.message,
            'message',
            contains('unknown route'),
          ),
        ),
      );
    });

    test('duplicate definition is rejected', () {
      const script = '''
        route x { forward("h", 5060); }
        route x { reply(404); }
        default { route(x); }
      ''';
      expect(
        () => RouteScript.parse(script),
        throwsA(
          isA<ScriptError>().having(
            (e) => e.message,
            'message',
            contains('duplicate route'),
          ),
        ),
      );
    });
  });
}
