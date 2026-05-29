@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('WsSipTransport', () {
    late WsSipTransport server;
    late WsSipTransport client;

    setUp(() async {
      server = WsSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      client = WsSipTransport(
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
            via: 'WS',
          ),
        ),
        server.localEndpoint,
      );

      final got = await received.future.timeout(const Duration(seconds: 4));
      expect((got.message as SipRequest).method, 'OPTIONS');
      expect(got.source.protocol, TransportProtocol.ws);

      final reply = await responded.future.timeout(const Duration(seconds: 4));
      expect((reply.message as SipResponse).statusCode, 200);
    });

    test('accepts a text-frame SIP message', () async {
      final received = Completer<InboundSipMessage>();
      server.incoming.listen(received.complete);

      // Raw WebSocket client sending a TEXT frame (the typical path
      // for browser-side SIP/WS clients).
      final ws = await WebSocket.connect(
        'ws://${server.localEndpoint.address.address}:${server.localEndpoint.port}',
        protocols: const ['sip'],
      );
      addTearDown(ws.close);
      ws.add(
        _buildOptions(
          toPort: server.localEndpoint.port,
          fromPort: 0,
          via: 'WS',
        ),
      );

      final got = await received.future.timeout(const Duration(seconds: 4));
      expect((got.message as SipRequest).method, 'OPTIONS');
    });

    test('drops CRLF / CRLFCRLF keep-alive frames silently', () async {
      final errs = <TransportEvent>[];
      final sub = server.events.listen(errs.add);

      final ws = await WebSocket.connect(
        'ws://${server.localEndpoint.address.address}:${server.localEndpoint.port}',
        protocols: const ['sip'],
      );
      addTearDown(ws.close);
      ws.add('\r\n');
      ws.add('\r\n\r\n');
      ws.add(Uint8List.fromList(const [0x0D, 0x0A]));
      ws.add(Uint8List.fromList(const [0x0D, 0x0A, 0x0D, 0x0A]));

      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(errs, isEmpty);
      await sub.cancel();
    });

    test('returns 426 to a plain HTTP request', () async {
      final res = await HttpClient()
          .getUrl(
            Uri.parse(
              'http://${server.localEndpoint.address.address}:${server.localEndpoint.port}/',
            ),
          )
          .then((r) => r.close());
      expect(res.statusCode, HttpStatus.upgradeRequired);
    });

    test('rejects send to a non-WS destination', () {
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

    test('surfaces a parse error without dropping the connection', () async {
      final errs = <TransportEvent>[];
      final eSub = server.events.listen(errs.add);

      final ws = await WebSocket.connect(
        'ws://${server.localEndpoint.address.address}:${server.localEndpoint.port}',
        protocols: const ['sip'],
      );
      addTearDown(ws.close);

      ws.add('not a sip message at all\r\n\r\n');

      // Follow-up valid message must still arrive.
      final ok = Completer<InboundSipMessage>();
      server.incoming.listen(ok.complete);
      ws.add(
        _buildOptions(
          toPort: server.localEndpoint.port,
          fromPort: 0,
          via: 'WS',
        ),
      );

      final got = await ok.future.timeout(const Duration(seconds: 4));
      expect((got.message as SipRequest).method, 'OPTIONS');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(errs.whereType<TransportParseError>(), isNotEmpty);
      await eSub.cancel();
    });
  });

  group('WssSipTransport', () {
    SecurityContext context() {
      return SecurityContext()
        ..useCertificateChain('test/fixtures/server_cert.pem')
        ..usePrivateKey('test/fixtures/server_key.pem');
    }

    late WssSipTransport server;
    late WssSipTransport client;

    setUp(() async {
      server = WssSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: context(),
      );
      client = WssSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
        serverContext: context(),
        onBadCertificate: (_) => true,
      );
      await server.start();
      await client.start();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('round-trips OPTIONS and a 200 OK reply over WSS', () async {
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
            via: 'WSS',
          ),
        ),
        server.localEndpoint,
      );

      final got = await received.future.timeout(const Duration(seconds: 6));
      expect((got.message as SipRequest).method, 'OPTIONS');
      expect(got.source.protocol, TransportProtocol.wss);

      final reply = await responded.future.timeout(const Duration(seconds: 6));
      expect((reply.message as SipResponse).statusCode, 200);
    });
  });
}

String _buildOptions({
  required int toPort,
  required int fromPort,
  required String via,
}) {
  final h = StringBuffer()
    ..write('OPTIONS sip:server@127.0.0.1:$toPort SIP/2.0\r\n')
    ..write(
      'Via: SIP/2.0/$via 127.0.0.1:$fromPort;branch=z9hG4bK-'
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
