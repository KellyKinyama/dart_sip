@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx({String callId = 'd-1'}) {
  final wire =
      'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'From: Alice <sip:a@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: 1 INVITE\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

DispatcherGroup _group({
  int id = 1,
  DispatchStrategy strategy = DispatchStrategy.roundRobin,
}) => DispatcherGroup(
  id: id,
  strategy: strategy,
  endpoints: const [
    DispatcherEndpoint(host: 'h1.example', port: 5060),
    DispatcherEndpoint(host: 'h2.example', port: 5061, transport: 'tcp'),
    DispatcherEndpoint(host: 'h3.example'),
  ],
);

void main() {
  group('DispatcherGroup', () {
    test('round-robin cycles through endpoints in order', () {
      final g = _group();
      final ctx = _ctx();
      expect(g.next(ctx).host, 'h1.example');
      expect(g.next(ctx).host, 'h2.example');
      expect(g.next(ctx).host, 'h3.example');
      expect(g.next(ctx).host, 'h1.example');
    });

    test('callIdHash is stable per Call-ID', () {
      final g = _group(strategy: DispatchStrategy.callIdHash);
      final a = g.next(_ctx(callId: 'abc')).host;
      final b = g.next(_ctx(callId: 'abc')).host;
      expect(a, b);
    });

    test('empty endpoints rejected at construction', () {
      expect(
        () => DispatcherGroup(id: 99, endpoints: const []),
        throwsArgumentError,
      );
    });
  });

  group('DSL dispatch()', () {
    test('resolves to ForwardAction with chosen endpoint', () {
      final rs = RouteScript.parse(
        'default { dispatch(1); }',
        dispatchers: {1: _group()},
      );
      final eng = Engine(rs);
      final out = eng.evaluate(_ctx()).single as ForwardAction;
      expect(out.host, 'h1.example');
      expect(out.port, 5060);
    });

    test('unknown group id raises ScriptError', () {
      expect(
        () => RouteScript.parse(
          'default { dispatch(7); }',
          dispatchers: {1: _group()},
        ),
        throwsA(
          isA<ScriptError>().having(
            (e) => e.message,
            'message',
            contains('dispatcher group'),
          ),
        ),
      );
    });

    test('non-integer arg rejected', () {
      expect(
        () => RouteScript.parse(
          'default { dispatch("x"); }',
          dispatchers: {1: _group()},
        ),
        throwsA(isA<ScriptError>()),
      );
    });

    test('hash strategy picks same endpoint twice for same Call-ID', () {
      final rs = RouteScript.parse(
        'default { dispatch(2); }',
        dispatchers: {2: _group(id: 2, strategy: DispatchStrategy.callIdHash)},
      );
      final eng = Engine(rs);
      final a =
          (eng.evaluate(_ctx(callId: 'stable')).single as ForwardAction).host;
      final b =
          (eng.evaluate(_ctx(callId: 'stable')).single as ForwardAction).host;
      expect(a, b);
    });
  });
}
