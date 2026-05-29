@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('TcpSipTransport', () {
    late TcpSipTransport server;
    late TcpSipTransport client;

    setUp(() async {
      server = TcpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      client = TcpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await server.start();
      await client.start();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('round-trips OPTIONS and a 200 OK reply', () async {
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

      final got = await received.future.timeout(const Duration(seconds: 2));
      expect((got.message as SipRequest).method, 'OPTIONS');
      expect(got.source.protocol, TransportProtocol.tcp);

      final reply = await responded.future.timeout(const Duration(seconds: 2));
      expect((reply.message as SipResponse).statusCode, 200);
    });

    test('reuses one connection for two back-to-back messages', () async {
      final received = <InboundSipMessage>[];
      server.incoming.listen(received.add);

      final wire1 = _buildOptions(
        toPort: server.localEndpoint.port,
        fromPort: client.localEndpoint.port,
      );
      final wire2 = _buildOptions(
        toPort: server.localEndpoint.port,
        fromPort: client.localEndpoint.port,
        callId: 'second-call',
      );
      await client.send(utf8.encode(wire1), server.localEndpoint);
      await client.send(utf8.encode(wire2), server.localEndpoint);

      // Give the server a moment to consume both.
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (received.length < 2 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(received, hasLength(2));
      expect(client.activeConnections, 1, reason: 'pooled');
      expect(server.activeConnections, 1, reason: 'one inbound accept');
    });

    test('reassembles a body that spans multiple TCP segments', () async {
      final received = Completer<InboundSipMessage>();
      server.incoming.listen(received.complete);

      // 4 KB body forces the kernel to split across several segments
      // for at least some configurations; the framer must reassemble.
      final body = 'A' * 4096;
      final wire = _buildMessage(
        method: 'MESSAGE',
        toPort: server.localEndpoint.port,
        fromPort: client.localEndpoint.port,
        body: body,
        contentType: 'text/plain',
      );
      await client.send(utf8.encode(wire), server.localEndpoint);

      final got = await received.future.timeout(const Duration(seconds: 3));
      final req = got.message as SipRequest;
      expect(req.method, 'MESSAGE');
      expect(req.bodyLength, body.length);
      expect(utf8.decode(req.bodyBytes()), body);
    });

    test('rejects send to non-TCP destination', () async {
      final dest = Endpoint(
        address: InternetAddress.loopbackIPv4,
        port: 1,
        protocol: TransportProtocol.udp,
      );
      expect(
        () => client.send(const [0x4f, 0x4b], dest),
        throwsA(isA<TransportError>()),
      );
    });

    test('connection-refused outbound surfaces as an error', () async {
      // A port we know is unused (server bound to ephemeral 0 already
      // owns one valid port; pick a destination port that is almost
      // certainly closed: server.localEndpoint.port + 1 is a guess —
      // use a fresh allocation+close to discover a closed port.)
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closedPort = probe.port;
      await probe.close();

      final dest = Endpoint(
        address: InternetAddress.loopbackIPv4,
        port: closedPort,
        protocol: TransportProtocol.tcp,
      );
      expect(
        () => client.send(const [0x4f, 0x4b], dest),
        throwsA(isA<SocketException>()),
      );
    });

    test('dropConnection tears the pooled outbound entry down', () async {
      server.incoming.listen((_) {});
      await client.send(
        utf8.encode(
          _buildOptions(
            toPort: server.localEndpoint.port,
            fromPort: client.localEndpoint.port,
          ),
        ),
        server.localEndpoint,
      );
      // Let the send settle so the pool entry is registered.
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (client.activeConnections == 0 &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(client.activeConnections, 1);

      expect(client.dropConnection(server.localEndpoint), isTrue);
      expect(client.activeConnections, 0);
      expect(
        client.dropConnection(server.localEndpoint),
        isFalse,
        reason: 'no pooled entry remains',
      );

      // Next send re-dials.
      await client.send(
        utf8.encode(
          _buildOptions(
            toPort: server.localEndpoint.port,
            fromPort: client.localEndpoint.port,
            callId: 'after-drop',
          ),
        ),
        server.localEndpoint,
      );
      expect(client.activeConnections, 1);
    });
  });
}

String _buildOptions({
  required int toPort,
  required int fromPort,
  String? callId,
}) => _buildMessage(
  method: 'OPTIONS',
  toPort: toPort,
  fromPort: fromPort,
  callId: callId,
);

String _buildMessage({
  required String method,
  required int toPort,
  required int fromPort,
  String? callId,
  String body = '',
  String? contentType,
}) {
  final h = StringBuffer()
    ..write('$method sip:server@127.0.0.1:$toPort SIP/2.0\r\n')
    ..write(
      'Via: SIP/2.0/TCP 127.0.0.1:$fromPort;branch=z9hG4bK-'
      '${DateTime.now().microsecondsSinceEpoch}\r\n',
    )
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <sip:server@127.0.0.1:$toPort>\r\n')
    ..write('From: <sip:client@127.0.0.1:$fromPort>;tag=a\r\n')
    ..write(
      'Call-ID: ${callId ?? 'call-${DateTime.now().microsecondsSinceEpoch}'}\r\n',
    )
    ..write('CSeq: 1 $method\r\n');
  if (contentType != null) {
    h.write('Content-Type: $contentType\r\n');
  }
  h.write('Content-Length: ${body.length}\r\n\r\n');
  h.write(body);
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
