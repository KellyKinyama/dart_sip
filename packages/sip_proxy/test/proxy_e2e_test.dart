import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

/// End-to-end: UAC -> Proxy -> UAS, then 200 OK back through.
void main() {
  group('Stateless proxy end-to-end', () {
    late UdpSipTransport uac;
    late UdpSipTransport proxyTransport;
    late UdpSipTransport uas;
    late SipProxyRunner runner;

    setUp(() async {
      uac = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      proxyTransport = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      uas = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await uac.start();
      await proxyTransport.start();
      await uas.start();

      runner = SipProxyRunner(
        transport: proxyTransport,
        router: StatelessProxy(localEndpoint: proxyTransport.localEndpoint),
      );
      await runner.start();
    });

    tearDown(() async {
      await runner.stop();
      await uac.close();
      await proxyTransport.close();
      await uas.close();
    });

    test('forwards INVITE to next hop and relays 200 OK back', () async {
      final uasReceived = Completer<InboundSipMessage>();
      final uacReceived = Completer<InboundSipMessage>();

      uas.incoming.listen((msg) async {
        if (uasReceived.isCompleted) return;
        uasReceived.complete(msg);
        final req = msg.message as SipRequest;
        // Build 200 OK by echoing Via headers + adding a To tag.
        final viaLines = StringBuffer();
        for (final h in req.headersOf('via')) {
          viaLines.write('Via: ${h.value()}\r\n');
        }
        final ok =
            'SIP/2.0 200 OK\r\n'
            '$viaLines'
            'From: ${req.firstHeader('from')!.value()}\r\n'
            'To: ${req.firstHeader('to')!.value()};tag=uas-tag\r\n'
            'Call-ID: ${req.callId}\r\n'
            'CSeq: ${req.firstHeader('cseq')!.value()}\r\n'
            'Content-Length: 0\r\n'
            '\r\n';
        // Reply directly back to whoever sent it (the proxy).
        await uas.send(utf8.encode(ok), msg.source);
      });

      uac.incoming.listen(uacReceived.complete);

      final invite = _buildInvite(
        targetHost: '127.0.0.1',
        targetPort: uas.localEndpoint.port,
        fromPort: uac.localEndpoint.port,
      );
      await uac.send(utf8.encode(invite), proxyTransport.localEndpoint);

      // Verify UAS sees INVITE with proxy's Via on top + decremented MF.
      final fromProxy = await uasReceived.future.timeout(
        const Duration(seconds: 2),
      );
      final req = fromProxy.message as SipRequest;
      expect(req.method, 'INVITE');
      final vias = req.parseVias();
      expect(vias.length, 2, reason: 'proxy must have added a Via');
      expect(vias.first.host, '127.0.0.1');
      expect(vias.first.port, proxyTransport.localEndpoint.port);
      expect(vias.first.branch, isNotNull);
      expect(vias.first.branch!.startsWith('z9hG4bK'), isTrue);
      expect(req.firstHeader('max-forwards')!.value().trim(), '69');
      // Proxy forwarded from its socket, not the UAC's.
      expect(fromProxy.source.port, proxyTransport.localEndpoint.port);

      // Verify UAC sees the 200 OK with proxy's Via stripped.
      final reply = await uacReceived.future.timeout(
        const Duration(seconds: 2),
      );
      final resp = reply.message as SipResponse;
      expect(resp.statusCode, 200);
      final replyVias = resp.parseVias();
      expect(replyVias.length, 1, reason: 'proxy must have popped its Via');
      expect(replyVias.first.port, uac.localEndpoint.port);
    });

    test('returns 483 when Max-Forwards reaches zero', () async {
      final replyDone = Completer<InboundSipMessage>();
      uac.incoming.listen(replyDone.complete);

      final invite = _buildInvite(
        targetHost: '127.0.0.1',
        targetPort: uas.localEndpoint.port,
        fromPort: uac.localEndpoint.port,
        maxForwards: 0,
      );
      await uac.send(utf8.encode(invite), proxyTransport.localEndpoint);

      final reply = await replyDone.future.timeout(const Duration(seconds: 2));
      final resp = reply.message as SipResponse;
      expect(resp.statusCode, 483);
      // Reply went back to UAC source endpoint.
      expect(reply.source.port, proxyTransport.localEndpoint.port);
    });
  });
}

int _seq = 0;
String _branch() =>
    'z9hG4bK-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

String _buildInvite({
  required String targetHost,
  required int targetPort,
  required int fromPort,
  int maxForwards = 70,
}) =>
    'INVITE sip:bob@$targetHost:$targetPort SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:$fromPort;branch=${_branch()};rport\r\n'
    'Max-Forwards: $maxForwards\r\n'
    'To: <sip:bob@$targetHost:$targetPort>\r\n'
    'From: <sip:alice@127.0.0.1:$fromPort>;tag=uac-${_seq++}\r\n'
    'Call-ID: call-${DateTime.now().microsecondsSinceEpoch}-${_seq++}\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';
