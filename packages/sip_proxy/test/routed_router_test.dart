@Tags(['unit'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart' as proxy;
import 'package:sip_route/sip_route.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

InboundSipMessage _inbound(String wire, {int sourcePort = 5070}) {
  final crlf = wire.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  final bytes = Uint8List.fromList(crlf.codeUnits);
  return InboundSipMessage(
    message: _parser.parse(bytes),
    source: Endpoint(
      address: InternetAddress('127.0.0.1'),
      port: sourcePort,
      protocol: TransportProtocol.udp,
    ),
    local: Endpoint(
      address: InternetAddress('127.0.0.1'),
      port: 5060,
      protocol: TransportProtocol.udp,
    ),
    receivedAt: DateTime.utc(2026),
  );
}

String _invite({
  String method = 'INVITE',
  String requestUri = 'sip:bob@127.0.0.1:6000',
  int maxForwards = 70,
  String? extraHeader,
}) =>
    '$method $requestUri SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKuac01\r\n'
    'Max-Forwards: $maxForwards\r\n'
    'To: Bob <sip:bob@127.0.0.1>\r\n'
    'From: Alice <sip:alice@example.com>;tag=alice-tag\r\n'
    'Call-ID: routed-1\r\n'
    'CSeq: 1 $method\r\n'
    '${extraHeader == null ? '' : '$extraHeader\r\n'}'
    'Content-Length: 0\r\n\r\n';

Endpoint _localProxy() => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: 5060,
  protocol: TransportProtocol.udp,
);

void main() {
  group('RoutedRouter', () {
    test('empty engine + no fallback => 404 Not Found', () async {
      final router = proxy.RoutedRouter(
        engine: Engine(RuleSet(const [])),
        localEndpoint: _localProxy(),
      );
      final actions = await router.route(_inbound(_invite()));
      expect(actions, hasLength(1));
      final reply = actions.single as proxy.ReplyAction;
      expect(reply.statusCode, 404);
    });

    test('empty engine + fallback => delegates to fallback', () async {
      Future<List<proxy.RoutingAction>> fallbackRoute(_) async => [
        const proxy.DropAction('from fallback'),
      ];
      final router = proxy.RoutedRouter(
        engine: Engine(RuleSet(const [])),
        localEndpoint: _localProxy(),
        fallback: _FnRouter(fallbackRoute),
      );
      final actions = await router.route(_inbound(_invite()));
      expect((actions.single as proxy.DropAction).reason, 'from fallback');
    });

    test(
      'Reply action short-circuits to a locally-generated response',
      () async {
        final router = proxy.RoutedRouter(
          engine: Engine(
            RuleSet([
              Rule(
                predicate: Pred.method('REGISTER'),
                actions: [ReplySpec.literal(403, 'Forbidden register')],
              ),
              Rule(
                predicate: Pred.always,
                actions: [ForwardSpec.literal('127.0.0.1', port: 6001)],
              ),
            ]),
          ),
          localEndpoint: _localProxy(),
        );
        final actions = await router.route(
          _inbound(_invite(method: 'REGISTER')),
        );
        final reply = actions.single as proxy.ReplyAction;
        expect(reply.statusCode, 403);
        final wire = utf8.decode(reply.bytes);
        expect(wire, startsWith('SIP/2.0 403 Forbidden register'));
        expect(reply.destination.port, 5070);
      },
    );

    test('Drop action stops the chain', () async {
      final router = proxy.RoutedRouter(
        engine: Engine(
          RuleSet([
            Rule(
              predicate: Pred.always,
              actions: [DropSpec.literal('blocked')],
            ),
          ]),
        ),
        localEndpoint: _localProxy(),
      );
      final actions = await router.route(_inbound(_invite()));
      expect((actions.single as proxy.DropAction).reason, 'blocked');
    });

    test('Forward action emits proxy-stamped wire with Via + MF-1', () async {
      final router = proxy.RoutedRouter(
        engine: Engine(
          RuleSet([
            Rule(
              predicate: Pred.method('INVITE'),
              actions: [ForwardSpec.literal('127.0.0.1', port: 6001)],
            ),
          ]),
        ),
        localEndpoint: _localProxy(),
      );
      final actions = await router.route(_inbound(_invite()));
      final fwd = actions.single as proxy.ForwardAction;
      expect(fwd.destination.address.address, '127.0.0.1');
      expect(fwd.destination.port, 6001);

      final parsed = _parser.parse(fwd.bytes) as SipRequest;
      final vias = parsed.parseVias();
      expect(vias.length, 2, reason: 'proxy must prepend its Via');
      expect(vias.first.host, '127.0.0.1');
      expect(vias.first.port, 5060);
      expect(vias.first.branch, startsWith('z9hG4bK-rtd-'));
      expect(parsed.firstHeader('max-forwards')!.value().trim(), '69');
    });

    test(
      'SetHeader + RemoveHeader edits are applied to the forwarded wire',
      () async {
        final router = proxy.RoutedRouter(
          engine: Engine(
            RuleSet([
              Rule(
                predicate: Pred.always,
                actions: [
                  SetHeaderSpec(
                    name: 'X-Tenant',
                    value: Template.parse(r'gold-$fU'),
                  ),
                  const RemoveHeaderSpec('X-Drop-Me'),
                  ForwardSpec.literal('127.0.0.1', port: 6001),
                ],
              ),
            ]),
          ),
          localEndpoint: _localProxy(),
        );
        final actions = await router.route(
          _inbound(_invite(extraHeader: 'X-Drop-Me: please')),
        );
        final fwd = actions.single as proxy.ForwardAction;
        final parsed = _parser.parse(fwd.bytes) as SipRequest;
        expect(parsed.firstHeader('x-tenant')!.value(), 'gold-alice');
        expect(parsed.firstHeader('x-drop-me'), isNull);
      },
    );

    test('Templated host expands at evaluation', () async {
      final router = proxy.RoutedRouter(
        engine: Engine(
          RuleSet([
            Rule(
              predicate: Pred.always,
              actions: [ForwardSpec(host: Template.parse(r'$rd'), port: 6001)],
            ),
          ]),
        ),
        localEndpoint: _localProxy(),
      );
      final actions = await router.route(_inbound(_invite()));
      final fwd = actions.single as proxy.ForwardAction;
      expect(fwd.destination.address.address, '127.0.0.1');
      expect(fwd.destination.port, 6001);
    });

    test('Max-Forwards = 0 produces 483 Too Many Hops', () async {
      final router = proxy.RoutedRouter(
        engine: Engine(
          RuleSet([
            Rule(
              predicate: Pred.always,
              actions: [ForwardSpec.literal('127.0.0.1', port: 6001)],
            ),
          ]),
        ),
        localEndpoint: _localProxy(),
      );
      final actions = await router.route(_inbound(_invite(maxForwards: 0)));
      final reply = actions.single as proxy.ReplyAction;
      expect(reply.statusCode, 483);
    });

    test('Response messages bypass the engine and go to fallback', () async {
      var fallbackCalled = false;
      final router = proxy.RoutedRouter(
        engine: Engine(RuleSet(const [])),
        localEndpoint: _localProxy(),
        fallback: _FnRouter((_) async {
          fallbackCalled = true;
          return const [proxy.DropAction('response handled')];
        }),
      );
      const responseWire =
          'SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bK1\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bK0\r\n'
          'From: Alice <sip:alice@example.com>;tag=alice-tag\r\n'
          'To: Bob <sip:bob@example.com>;tag=bob-tag\r\n'
          'Call-ID: routed-1\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n\r\n';
      final actions = await router.route(_inbound(responseWire));
      expect(fallbackCalled, isTrue);
      expect((actions.single as proxy.DropAction).reason, 'response handled');
    });

    test('fromProvider picks up engine swaps on every call', () async {
      final holder = EngineHolder(
        Engine(
          RuleSet([
            Rule(
              predicate: Pred.always,
              actions: [ForwardSpec.literal('127.0.0.1', port: 6001)],
            ),
          ]),
        ),
      );
      addTearDown(holder.close);
      final router = proxy.RoutedRouter.fromProvider(
        provider: holder.provider,
        localEndpoint: _localProxy(),
      );

      final a1 = await router.route(_inbound(_invite()));
      expect((a1.single as proxy.ForwardAction).destination.port, 6001);

      holder.replace(
        Engine(
          RuleSet([
            Rule(
              predicate: Pred.always,
              actions: [ForwardSpec.literal('127.0.0.1', port: 6002)],
            ),
          ]),
        ),
      );
      final a2 = await router.route(_inbound(_invite()));
      expect((a2.single as proxy.ForwardAction).destination.port, 6002);
    });
  });
}

class _FnRouter implements proxy.Router {
  _FnRouter(this._fn);
  final Future<List<proxy.RoutingAction>> Function(InboundSipMessage) _fn;
  @override
  Future<List<proxy.RoutingAction>> route(InboundSipMessage m) => _fn(m);
}
