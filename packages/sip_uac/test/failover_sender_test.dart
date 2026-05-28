import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Endpoint _ep(int port) => Endpoint(
      address: InternetAddress('192.0.2.1'),
      port: port,
      protocol: TransportProtocol.udp,
    );

SipResponse _resp(int status, String reason) {
  final wire = 'SIP/2.0 $status $reason\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bKfake\r\n'
      'From: <sip:alice@example.com>;tag=a\r\n'
      'To: <sip:bob@example.com>;tag=b\r\n'
      'Call-ID: fake-1\r\n'
      'CSeq: 1 OPTIONS\r\n'
      'Content-Length: 0\r\n\r\n';
  return _parser.parse(Uint8List.fromList(utf8.encode(wire))) as SipResponse;
}

OutboundRequest _options() => OutboundRequest(
      method: 'OPTIONS',
      requestUri: SipUri.parse('sip:bob@example.com'),
      from: NameAddr.parse('<sip:alice@example.com>'),
      to: NameAddr.parse('<sip:bob@example.com>'),
    );

void main() {
  final target = SipUri.parse('sip:bob@example.com');

  group('FailoverSender', () {
    test('returns the first non-failover response and stops there',
        () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final ep3 = _ep(5063);
      final visited = <Endpoint>[];

      final sender = FailoverSender(
        resolveTargets: (_) async => [ep1, ep2, ep3],
        sendOp: (req, ep) async {
          visited.add(ep);
          return _resp(200, 'OK');
        },
      );

      final rsp = await sender.send(_options(), target);
      expect(rsp.statusCode, 200);
      expect(visited, [ep1]);
      expect(sender.lastAttempted, [ep1]);
    });

    test('skips 503 and transport errors, returns next 2xx', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final ep3 = _ep(5063);

      final sender = FailoverSender(
        resolveTargets: (_) async => [ep1, ep2, ep3],
        sendOp: (req, ep) async {
          if (ep == ep1) return _resp(503, 'Service Unavailable');
          if (ep == ep2) throw StateError('transport down');
          return _resp(200, 'OK');
        },
      );

      final rsp = await sender.send(_options(), target);
      expect(rsp.statusCode, 200);
      expect(sender.lastAttempted, [ep1, ep2, ep3]);
    });

    test('throws FailoverNoTargets when resolver returns empty',
        () async {
      final sender = FailoverSender(
        resolveTargets: (_) async => const <Endpoint>[],
        sendOp: (req, ep) async => _resp(200, 'OK'),
      );

      await expectLater(
        sender.send(_options(), target),
        throwsA(isA<FailoverNoTargets>()),
      );
    });

    test('throws FailoverExhausted when every endpoint fails',
        () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final sender = FailoverSender(
        resolveTargets: (_) async => [ep1, ep2],
        sendOp: (req, ep) async {
          if (ep == ep1) return _resp(503, 'Service Unavailable');
          throw StateError('peer reset');
        },
      );

      await expectLater(
        sender.send(_options(), target),
        throwsA(isA<FailoverExhausted>()
            .having((e) => e.attempted.length, 'attempts', 2)
            .having((e) => e.target, 'target', target)),
      );
      expect(sender.lastAttempted, [ep1, ep2]);
    });
  });
}
