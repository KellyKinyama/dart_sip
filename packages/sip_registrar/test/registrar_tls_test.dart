// End-to-end loopback integration test for the registrar running on
// a real `TlsSipTransport` edge (Phase 41). Mirrors the per-transport
// integration shape used by sip_b2bua's TLS test but exercises the
// registrar path: REGISTER over TLS → 200 OK over TLS, with the
// binding landing in the LocationService.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/fixtures';

SecurityContext _serverContext() => SecurityContext()
  ..useCertificateChain('$_fixtureDir/server_cert.pem')
  ..usePrivateKey('$_fixtureDir/server_key.pem');

Future<TlsSipTransport> _bindTls() async {
  final t = TlsSipTransport(
    bindAddress: InternetAddress.loopbackIPv4,
    bindPort: 0,
    serverContext: _serverContext(),
    onBadCertificate: (_) => true,
  );
  await t.start();
  return t;
}

void main() {
  group('Registrar — TLS edge transport', () {
    test('REGISTER over TLS → 200 OK and binding lands in store',
        () async {
      final server = await _bindTls();
      final client = await _bindTls();
      addTearDown(() async {
        await client.close();
        await server.close();
      });

      final loc = InMemoryLocationService();
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
      );
      final runner = RegistrarRunner(
        transport: server,
        registrar: registrar,
      );
      await runner.start();
      addTearDown(runner.stop);

      const callId = 'tls-reg-1';
      final clientPort = client.localEndpoint.port;
      final serverPort = server.localEndpoint.port;
      final wire =
          'REGISTER sip:sip.example.com SIP/2.0\r\n'
          'Via: SIP/2.0/TLS 127.0.0.1:$clientPort'
          ';branch=z9hG4bKtlsreg-1\r\n'
          'Max-Forwards: 70\r\n'
          'From: "Alice" <sip:alice@sip.example.com>;tag=alice-tls-1\r\n'
          'To: "Alice" <sip:alice@sip.example.com>\r\n'
          'Call-ID: $callId\r\n'
          'CSeq: 1 REGISTER\r\n'
          'Contact: <sip:alice@127.0.0.1:$clientPort;transport=tls>\r\n'
          'Expires: 600\r\n'
          'Content-Length: 0\r\n\r\n';

      final got200 = Completer<SipResponse>();
      client.incoming.listen((m) {
        final msg = m.message;
        if (msg is SipResponse &&
            msg.statusCode == 200 &&
            !got200.isCompleted) {
          got200.complete(msg);
        }
      });

      await client.send(
        Uint8List.fromList(utf8.encode(wire)),
        server.localEndpoint,
      );

      final resp = await got200.future.timeout(const Duration(seconds: 6));
      expect(resp.statusCode, 200);
      expect(resp.firstHeader('contact'), isNotNull,
          reason: '200 OK to REGISTER echoes the binding');
      expect(loc.totalBindings, 1);

      final bindings = await loc.get('sip:alice@sip.example.com');
      expect(bindings, hasLength(1));
      expect(
        bindings.single.contact.uri.toString(),
        contains('127.0.0.1:$clientPort'),
      );

      // Server saw an inbound TLS flow.
      expect(server.activeConnections, greaterThanOrEqualTo(1));
      // Sanity: the request really did ride a TLS Via.
      expect(
        resp.firstHeader('via')!.value(),
        contains('SIP/2.0/TLS'),
      );
      // serverPort is referenced only to keep the binding traceable.
      expect(serverPort, greaterThan(0));
    });
  });
}
