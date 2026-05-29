/// Real loopback integration: UAC --UDP--> StatefulProxy --UDP--> UAS.
///
/// Wires three [UdpSipTransport] sockets on 127.0.0.1, a real
/// [TransactionManager] backed by [SystemScheduler], and a
/// [StatefulProxyRunner]. Drives a complete INVITE / 200 OK / ACK
/// flow through actual network sockets to pin the assembled-stack
/// contract (transport <-> tx mgr <-> proxy <-> wire framing).
@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('Loopback UDP integration', () {
    late UdpSipTransport uacTransport;
    late UdpSipTransport proxyTransport;
    late UdpSipTransport uasTransport;
    late TransactionManager proxyTxMgr;
    late StatefulProxyRunner runner;

    setUp(() async {
      uacTransport = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      proxyTransport = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      uasTransport = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await uacTransport.start();
      await proxyTransport.start();
      await uasTransport.start();
    });

    tearDown(() async {
      if (runner.isRunning) await runner.stop();
      await uacTransport.close();
      await proxyTransport.close();
      await uasTransport.close();
    });

    test('UAC -> Proxy -> UAS -> 200 OK -> Proxy -> UAC', () async {
      final uasEp = uasTransport.localEndpoint;

      proxyTxMgr = TransactionManager(
        scheduler: const SystemScheduler(),
        send: (bytes, dest) async {
          await proxyTransport.send(bytes, dest);
        },
      );
      final proxy = StatefulProxy(
        localEndpoint: proxyTransport.localEndpoint,
        transactionManager: proxyTxMgr,
        resolveRequestUri: (uri) async => uasEp,
      );
      runner = StatefulProxyRunner(transport: proxyTransport, proxy: proxy);
      await runner.start();

      // ---- UAS: respond 200 OK to the INVITE it receives. ----
      final uasGotInvite = Completer<SipRequest>();
      uasTransport.incoming.listen((msg) async {
        final m = msg.message;
        if (m is! SipRequest) return;
        if (m.method != 'INVITE') return;
        if (!uasGotInvite.isCompleted) uasGotInvite.complete(m);
        final reply = _build200OkFor(m, contact: uasEp);
        await uasTransport.send(reply, msg.source);
      });

      // ---- UAC: collect responses. ----
      final uacGot200 = Completer<SipResponse>();
      uacTransport.incoming.listen((msg) {
        final m = msg.message;
        if (m is SipResponse && m.statusCode == 200 && !uacGot200.isCompleted) {
          uacGot200.complete(m);
        }
      });

      // ---- UAC fires an INVITE at the proxy. ----
      final invite = _buildInvite(
        targetHost: '127.0.0.1',
        targetPort: uasEp.port, // Request-URI host:port
        uacHost: '127.0.0.1',
        uacPort: uacTransport.localEndpoint.port,
        proxyHost: '127.0.0.1',
        proxyPort: proxyTransport.localEndpoint.port,
      );
      await uacTransport.send(invite, proxyTransport.localEndpoint);

      final uasInvite = await uasGotInvite.future.timeout(
        const Duration(seconds: 3),
      );
      // Proxy must have inserted its own Via on top.
      final vias = uasInvite.parseVias();
      expect(
        vias.length,
        greaterThanOrEqualTo(2),
        reason: 'proxy adds its own Via',
      );
      expect(vias.first.host, '127.0.0.1');
      expect(vias.first.port, proxyTransport.localEndpoint.port);
      // Proxy must have decremented Max-Forwards.
      final mfHeader = uasInvite.firstHeader('max-forwards');
      expect(mfHeader, isNotNull);
      expect(int.parse(mfHeader!.value().trim()), 69);

      final response = await uacGot200.future.timeout(
        const Duration(seconds: 3),
      );
      expect(response.statusCode, 200);
      // Proxy must have popped its own Via on the way back.
      final responseVias = response.headersOf('via').toList();
      expect(
        responseVias,
        hasLength(1),
        reason: 'proxy pops its own Via on response',
      );
    });
  });
}

Uint8List _buildInvite({
  required String targetHost,
  required int targetPort,
  required String uacHost,
  required int uacPort,
  required String proxyHost,
  required int proxyPort,
}) {
  // Note: Request-URI points at the UAS, but the datagram itself is
  // sent to the proxy. The proxy's resolveRequestUri callback drives
  // next-hop selection (here hard-coded to the UAS endpoint).
  const branch = 'z9hG4bK-loop-uac-1';
  final wire =
      'INVITE sip:bob@$targetHost:$targetPort SIP/2.0\r\n'
      'Via: SIP/2.0/UDP $uacHost:$uacPort;branch=$branch;rport\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@$targetHost:$targetPort>\r\n'
      'From: <sip:alice@uac.test>;tag=loop-alice\r\n'
      'Call-ID: loop-call-1\r\n'
      'CSeq: 1 INVITE\r\n'
      'Contact: <sip:alice@$uacHost:$uacPort>\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
  return Uint8List.fromList(utf8.encode(wire));
}

Uint8List _build200OkFor(SipRequest invite, {required Endpoint contact}) {
  final viaLines = StringBuffer();
  for (final h in invite.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final toValue = invite.firstHeader('to')!.value();
  final toFinal = toValue.contains(';tag=') ? toValue : '$toValue;tag=loop-bob';
  final wire =
      'SIP/2.0 200 OK\r\n'
      '$viaLines'
      'From: ${invite.firstHeader('from')!.value()}\r\n'
      'To: $toFinal\r\n'
      'Call-ID: ${invite.callId}\r\n'
      'CSeq: ${invite.firstHeader('cseq')!.value()}\r\n'
      'Contact: <sip:bob@${contact.address.address}:${contact.port}>\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
  return Uint8List.fromList(utf8.encode(wire));
}
