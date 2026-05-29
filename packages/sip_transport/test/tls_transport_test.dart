@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

// Self-signed cert + key generated once with:
//   openssl req -x509 -newkey rsa:2048 -nodes \
//       -keyout server_key.pem -out server_cert.pem \
//       -days 3650 -subj "/CN=localhost" \
//       -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
const _fixtureDir = 'test/fixtures';

SecurityContext _serverContext() {
  return SecurityContext()
    ..useCertificateChain('$_fixtureDir/server_cert.pem')
    ..usePrivateKey('$_fixtureDir/server_key.pem');
}

void main() {
  group('TlsSipTransport', () {
    late TlsSipTransport server;
    late TlsSipTransport client;

    setUp(() async {
      server = TlsSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: _serverContext(),
      );
      client = TlsSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: _serverContext(),
        // Self-signed cert in test → trust it explicitly.
        onBadCertificate: (_) => true,
      );
      await server.start();
      await client.start();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('round-trips OPTIONS and a 200 OK reply over TLS', () async {
      final received = Completer<InboundSipMessage>();
      final responded = Completer<InboundSipMessage>();

      server.incoming.listen((msg) async {
        received.complete(msg);
        final req = msg.message as SipRequest;
        final via = req.parseVias().first;
        await server.send(
          utf8.encode(
            _buildOk(
              via: via,
              from: req.firstHeader('from')!.value(),
              to: req.firstHeader('to')!.value(),
              callId: req.callId!,
              cseq: req.parseCSeq(),
            ),
          ),
          msg.source,
        );
      });
      client.incoming.listen(responded.complete);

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
      expect(got.source.protocol, TransportProtocol.tls);

      final reply = await responded.future.timeout(const Duration(seconds: 4));
      expect((reply.message as SipResponse).statusCode, 200);
    });

    test('rejects send to a non-TLS destination', () async {
      final dest = Endpoint(
        address: InternetAddress.loopbackIPv4,
        port: 1,
        protocol: TransportProtocol.tcp,
      );
      expect(
        () => client.send(const [0x4f, 0x4b], dest),
        throwsA(isA<TransportError>()),
      );
    });

    test(
      'untrusted certificate is refused when onBadCertificate is absent',
      () async {
        final strictClient = TlsSipTransport(
          bindAddress: InternetAddress.loopbackIPv4,
          bindPort: 0,
          serverContext: _serverContext(),
          // No onBadCertificate → SecureSocket will reject self-signed.
        );
        await strictClient.start();
        addTearDown(strictClient.close);

        expect(
          () => strictClient.send(
            utf8.encode(
              _buildOptions(
                toPort: server.localEndpoint.port,
                fromPort: strictClient.localEndpoint.port,
              ),
            ),
            server.localEndpoint,
          ),
          throwsA(isA<HandshakeException>()),
        );
      },
    );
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

String _buildOk({
  required ViaHeader via,
  required String from,
  required String to,
  required String callId,
  required CSeqHeader cseq,
}) =>
    'SIP/2.0 200 OK\r\n'
    'Via: $via\r\n'
    'From: $from\r\n'
    'To: $to\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: $cseq\r\n'
    'Content-Length: 0\r\n'
    '\r\n';
