@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/fixtures';

SecurityContext _serverContext() {
  return SecurityContext()
    ..useCertificateChain('$_fixtureDir/server_cert.pem')
    ..usePrivateKey('$_fixtureDir/server_key.pem');
}

SecurityContext _clientContextTrustingServer() {
  // Trust the self-signed server cert as a CA for the test (lets the
  // server validate the chain we present back).
  return SecurityContext()
    ..setTrustedCertificates('$_fixtureDir/server_cert.pem');
}

SecurityContext _mutualClientContext() {
  // Reuse the same key/cert pair on the client side — the cert is
  // self-signed and trusted as a "CA" by the server because the
  // server's own context loaded it.
  return SecurityContext()
    ..useCertificateChain('$_fixtureDir/server_cert.pem')
    ..usePrivateKey('$_fixtureDir/server_key.pem')
    ..setTrustedCertificates('$_fixtureDir/server_cert.pem');
}

void main() {
  group('TlsSipTransport mutual-TLS', () {
    test(
      'requireClientCertificate accepts a client that presents one',
      () async {
        final server = TlsSipTransport(
          bindAddress: InternetAddress.loopbackIPv4,
          bindPort: 0,
          serverContext: _serverContext()
            ..setTrustedCertificates('$_fixtureDir/server_cert.pem'),
          requireClientCertificate: true,
        );
        final client = TlsSipTransport(
          bindAddress: InternetAddress.loopbackIPv4,
          bindPort: 0,
          serverContext: _serverContext(),
          clientContext: _mutualClientContext(),
          onBadCertificate: (_) => true,
        );
        await server.start();
        await client.start();
        addTearDown(() async {
          await client.close();
          await server.close();
        });

        final received = Completer<InboundSipMessage>();
        server.incoming.listen(received.complete);

        await client.send(
          utf8.encode(
            _buildOptions(
              toPort: server.localEndpoint.port,
              fromPort: client.localEndpoint.port,
            ),
          ),
          server.localEndpoint,
        );

        final got = await received.future.timeout(const Duration(seconds: 4));
        expect((got.message as SipRequest).method, 'OPTIONS');
      },
    );

    test('requireClientCertificate rejects a client that omits one', () async {
      final server = TlsSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: _serverContext()
          ..setTrustedCertificates('$_fixtureDir/server_cert.pem'),
        requireClientCertificate: true,
      );
      // Client presents no cert (clientContext omitted).
      final client = TlsSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: _serverContext(),
        clientContext: _clientContextTrustingServer(),
        onBadCertificate: (_) => true,
      );
      await server.start();
      await client.start();
      addTearDown(() async {
        await client.close();
        await server.close();
      });

      var delivered = false;
      server.incoming.listen((_) => delivered = true);

      // Either send() throws (some platforms surface the handshake
      // alert synchronously) or it succeeds at the TCP layer and the
      // server-side TLS rejection fires asynchronously. Either way,
      // the server MUST never see a parsed SIP message.
      try {
        await client.send(
          utf8.encode(
            _buildOptions(
              toPort: server.localEndpoint.port,
              fromPort: client.localEndpoint.port,
            ),
          ),
          server.localEndpoint,
        );
      } on Object {
        // expected on platforms that surface the alert synchronously
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(
        delivered,
        isFalse,
        reason:
            'server with requireClientCertificate must not '
            'accept SIP from a client that presents no cert',
      );
    });
  });
}

String _buildOptions({required int toPort, required int fromPort}) {
  final h = StringBuffer()
    ..write('OPTIONS sip:server@127.0.0.1:$toPort SIP/2.0\r\n')
    ..write(
      'Via: SIP/2.0/TLS 127.0.0.1:$fromPort;branch=z9hG4bK-'
      '${DateTime.now().microsecondsSinceEpoch}\r\n',
    )
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <sip:server@127.0.0.1:$toPort>\r\n')
    ..write('From: <sip:client@127.0.0.1:$fromPort>;tag=a\r\n')
    ..write('Call-ID: call-${DateTime.now().microsecondsSinceEpoch}\r\n')
    ..write('CSeq: 1 OPTIONS\r\n')
    ..write('Content-Length: 0\r\n\r\n');
  return h.toString();
}
