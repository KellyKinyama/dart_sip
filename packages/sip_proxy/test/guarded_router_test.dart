@Tags(['unit'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_guard/sip_guard.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_store/sip_store.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

InboundSipMessage _inbound(String wire, {String sourceIp = '127.0.0.1'}) {
  final crlf = wire.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  final bytes = Uint8List.fromList(crlf.codeUnits);
  return InboundSipMessage(
    message: _parser.parse(bytes),
    source: Endpoint(
      address: InternetAddress(sourceIp),
      port: 5070,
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

String _invite({String fromUri = 'sip:alice@example.com', String? userAgent}) =>
    'INVITE sip:bob@127.0.0.1:6000 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKuac01\r\n'
    'Max-Forwards: 70\r\n'
    'To: Bob <sip:bob@127.0.0.1>\r\n'
    'From: Alice <$fromUri>;tag=alice-tag\r\n'
    'Call-ID: guarded-1\r\n'
    'CSeq: 1 INVITE\r\n'
    '${userAgent == null ? '' : 'User-Agent: $userAgent\r\n'}'
    'Content-Length: 0\r\n\r\n';

class _RecordingRouter implements Router {
  int calls = 0;
  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    calls += 1;
    return const [DropAction('inner-called')];
  }
}

void main() {
  group('GuardedRouter', () {
    test('passes through when no guards configured', () async {
      final inner = _RecordingRouter();
      final r = GuardedRouter(inner: inner);
      final out = await r.route(_inbound(_invite()));
      expect(inner.calls, 1);
      expect(out.single, isA<DropAction>());
    });

    test('SecFilter deny produces 403', () async {
      final inner = _RecordingRouter();
      final r = GuardedRouter(
        inner: inner,
        secFilter: SecFilter(denySourceIps: const {'127.0.0.1'}),
      );
      final out = await r.route(_inbound(_invite()));
      expect(inner.calls, 0);
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 403);
      final parsed = _parser.parse(reply.bytes) as SipResponse;
      expect(parsed.statusCode, 403);
      expect(parsed.reasonPhrase, contains('sourceIpDenied'));
    });

    test('SecFilter denies by From domain suffix', () async {
      final inner = _RecordingRouter();
      final r = GuardedRouter(
        inner: inner,
        secFilter: SecFilter(denyFromDomainSuffixes: const {'example.com'}),
      );
      final out = await r.route(_inbound(_invite()));
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 403);
      expect(inner.calls, 0);
    });

    test('PikeLimiter trip produces 429 with Retry-After', () async {
      final store = InMemoryStore<String, PikeRecord>(
        sweepInterval: Duration.zero,
      );
      addTearDown(store.close);
      final pike = PikeLimiter(
        store: store,
        samplingWindow: const Duration(seconds: 2),
        maxHitsPerWindow: 1,
        holdTime: const Duration(seconds: 5),
      );
      final inner = _RecordingRouter();
      final r = GuardedRouter(inner: inner, pikeLimiter: pike);
      // First request allowed → inner called.
      await r.route(_inbound(_invite()));
      expect(inner.calls, 1);
      // Second trips the limiter → reply, inner NOT called again.
      final out = await r.route(_inbound(_invite()));
      expect(inner.calls, 1);
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 429);
      final parsed = _parser.parse(reply.bytes) as SipResponse;
      expect(parsed.firstHeader('retry-after')?.value(), isNotNull);
    });

    test('Pipe overload produces 503 tagged with pipe name', () async {
      final store = InMemoryStore<String, TaildropState>(
        sweepInterval: Duration.zero,
      );
      addTearDown(store.close);
      final pipe = TaildropPipe(
        store: store,
        name: 'invite-cap',
        limit: 1,
        period: const Duration(seconds: 10),
      );
      final inner = _RecordingRouter();
      final r = GuardedRouter(inner: inner, pipes: [pipe]);
      await r.route(_inbound(_invite()));
      final out = await r.route(_inbound(_invite()));
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 503);
      expect(reply.bytes, isNotEmpty);
      final parsed = _parser.parse(reply.bytes) as SipResponse;
      expect(parsed.reasonPhrase, contains('invite-cap'));
    });

    test('non-request messages skip guards', () async {
      final inner = _RecordingRouter();
      final r = GuardedRouter(
        inner: inner,
        secFilter: SecFilter(denySourceIps: const {'127.0.0.1'}),
      );
      const response =
          'SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKx\r\n'
          'From: Alice <sip:alice@example.com>;tag=a\r\n'
          'To: Bob <sip:bob@example.com>;tag=b\r\n'
          'Call-ID: g-resp\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n\r\n';
      await r.route(_inbound(response));
      expect(inner.calls, 1);
    });
  });
}
