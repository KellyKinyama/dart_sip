@Tags(['loopback'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' show generateSelfSignedP256Cert;
import 'package:sip_core/sip_core.dart';
import 'package:sip_quic/sip_quic.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

Uint8List _request(
  String method,
  String branch, {
  int cseq = 1,
  String body = '',
}) =>
    Uint8List.fromList(utf8.encode('$method sip:bob@example.com SIP/2.0\r\n'
        'Via: SIP/2.0/QUIC 127.0.0.1;branch=$branch\r\n'
        'From: <sip:alice@example.com>;tag=a\r\n'
        'To: <sip:bob@example.com>\r\n'
        'Call-ID: call-$branch\r\n'
        'CSeq: $cseq $method\r\n'
        'Max-Forwards: 70\r\n'
        'Content-Length: ${utf8.encode(body).length}\r\n\r\n'
        '$body'));

Uint8List _response(int code, String branch, String method, {int cseq = 1}) =>
    Uint8List.fromList(utf8.encode('SIP/2.0 $code Status\r\n'
        'Via: SIP/2.0/QUIC 127.0.0.1;branch=$branch\r\n'
        'From: <sip:alice@example.com>;tag=a\r\n'
        'To: <sip:bob@example.com>;tag=b\r\n'
        'Call-ID: call-$branch\r\n'
        'CSeq: $cseq $method\r\n'
        'Content-Length: 0\r\n\r\n'));

/// What a transport receives, in order.
final class _Inbox {
  _Inbox(SipTransport t) {
    t.incoming.listen(_got.add);
  }

  final List<InboundSipMessage> _got = [];
  var _read = 0;

  Future<InboundSipMessage> next() async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (_read >= _got.length) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('no SIP message');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return _got[_read++];
  }

  int get pending => _got.length - _read;
}

String _firstLine(SipMessage m) => utf8.decode(m.buffer).split('\r\n').first;

Future<void> _settle([int ms = 300]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  final cert = generateSelfSignedP256Cert();
  late QuicSipTransport server;
  late QuicSipTransport client;
  late _Inbox atServer;
  late _Inbox atClient;
  late Endpoint serverEp;

  setUp(() async {
    server = QuicSipTransport(bindAddress: _lo, port: 0, certificate: cert);
    client = QuicSipTransport(bindAddress: _lo, port: 0, verifyPeer: false);
    await server.start();
    await client.start();
    atServer = _Inbox(server);
    atClient = _Inbox(client);
    serverEp = server.localEndpoint;
  });

  tearDown(() async {
    await client.close();
    await server.close();
  });

  test('a request and its response; the stream is gone afterwards', () async {
    expect(serverEp.protocol, TransportProtocol.quic);
    await client.send(_request('REGISTER', 'z9hG4bK1'), serverEp);
    final req = await atServer.next();
    expect(_firstLine(req.message), 'REGISTER sip:bob@example.com SIP/2.0');
    expect(req.source.protocol, TransportProtocol.quic);
    expect(req.source.protocol.secure, isTrue);

    await server.send(_response(200, 'z9hG4bK1', 'REGISTER'), req.source);
    final rsp = await atClient.next();
    expect((rsp.message as SipResponse).statusCode, 200);
    expect(rsp.source, serverEp);

    await _settle();
    expect(server.streamsWith(req.source), 0);
    expect(client.streamsWith(serverEp), 0);
    expect(client.activeConnections, 1);
  });

  test('INVITE: provisionals, a non-2xx and its ACK on one stream', () async {
    await client.send(_request('INVITE', 'z9hG4bKinv'), serverEp);
    final inv = await atServer.next();
    await server.send(_response(100, 'z9hG4bKinv', 'INVITE'), inv.source);
    await server.send(_response(180, 'z9hG4bKinv', 'INVITE'), inv.source);
    expect((await atClient.next()).message, isA<SipResponse>());
    expect(((await atClient.next()).message as SipResponse).statusCode, 180);
    expect(server.streamsWith(inv.source), 1);

    await server.send(_response(486, 'z9hG4bKinv', 'INVITE'), inv.source);
    expect(((await atClient.next()).message as SipResponse).statusCode, 486);
    // The ACK of a non-2xx shares the INVITE's branch and stream.
    await client.send(_request('ACK', 'z9hG4bKinv'), serverEp); // CSeq 1 ACK
    final ack = await atServer.next();
    expect((ack.message as SipRequest).method, 'ACK');

    await _settle();
    expect(server.streamsWith(inv.source), 0);
    expect(client.streamsWith(serverEp), 0);
  });

  test('INVITE 200, ACK on its own stream, then the callee hangs up', () async {
    await client.send(_request('INVITE', 'z9hG4bKa'), serverEp);
    final inv = await atServer.next();
    await server.send(_response(200, 'z9hG4bKa', 'INVITE'), inv.source);
    expect(((await atClient.next()).message as SipResponse).statusCode, 200);
    // A 2xx retransmission after the stream ended: dropped, no error.
    await server.send(_response(200, 'z9hG4bKa', 'INVITE'), inv.source);

    await client.send(_request('ACK', 'z9hG4bKack'), serverEp);
    expect(((await atServer.next()).message as SipRequest).method, 'ACK');

    // The callee's BYE: a stream the server opens.
    await server.send(_request('BYE', 'z9hG4bKbye', cseq: 2), inv.source);
    final bye = await atClient.next();
    expect((bye.message as SipRequest).method, 'BYE');
    await client.send(_response(200, 'z9hG4bKbye', 'BYE', cseq: 2), bye.source);
    expect(((await atServer.next()).message as SipResponse).statusCode, 200);

    await _settle();
    expect(atClient.pending, 0, reason: 'the repeated 200 never arrived');
    expect(server.streamsWith(inv.source), 0);
    expect(client.streamsWith(serverEp), 0);
  });

  test('CANCEL runs on a stream of its own', () async {
    await client.send(_request('INVITE', 'z9hG4bKc'), serverEp);
    final inv = await atServer.next();
    await client.send(_request('CANCEL', 'z9hG4bKc'), serverEp);
    final cancel = await atServer.next();
    expect((cancel.message as SipRequest).method, 'CANCEL');
    await server.send(_response(200, 'z9hG4bKc', 'CANCEL'), inv.source);
    await server.send(_response(487, 'z9hG4bKc', 'INVITE'), inv.source);
    final a = (await atClient.next()).message as SipResponse;
    final b = (await atClient.next()).message as SipResponse;
    expect({a.statusCode, b.statusCode}, {200, 487});
    await client.send(_request('ACK', 'z9hG4bKc'), serverEp);
    await atServer.next();
    await _settle();
    expect(server.streamsWith(inv.source), 0);
    expect(client.streamsWith(serverEp), 0);
  });

  test('transactions are independent: answers in any order', () async {
    for (var i = 0; i < 5; i++) {
      await client.send(_request('OPTIONS', 'z9hG4bKo$i'), serverEp);
    }
    final reqs = [for (var i = 0; i < 5; i++) await atServer.next()];
    for (var i = 4; i >= 0; i--) {
      await server.send(
          _response(200 + i, 'z9hG4bKo$i', 'OPTIONS'), reqs[i].source);
    }
    final codes = [
      for (var i = 0; i < 5; i++)
        ((await atClient.next()).message as SipResponse).statusCode,
    ];
    expect(codes, [204, 203, 202, 201, 200]);
  });

  test('a large message spans many packets', () async {
    final body = List.filled(20000, 'x').join();
    await client.send(_request('MESSAGE', 'z9hG4bKbig', body: body), serverEp);
    final got = await atServer.next();
    expect(got.message.bodyLength, 20000);
    expect(utf8.decode(got.message.bodyBytes()), body);
  });

  test('keep-alives keep the connection and never reach SIP', () async {
    await client.close();
    client = QuicSipTransport(
      bindAddress: _lo,
      port: 0,
      verifyPeer: false,
      keepAliveInterval: const Duration(milliseconds: 100),
    );
    await client.start();
    atClient = _Inbox(client);
    await client.send(_request('OPTIONS', 'z9hG4bKk'), serverEp);
    final req = await atServer.next();
    await _settle(700);
    expect(atServer.pending, 0);
    expect(server.activeConnections, 1);
    expect(server.streamsWith(req.source), lessThanOrEqualTo(1),
        reason: 'keep-alive streams are closed, not kept');
  });

  test('a client-only transport takes no connections', () async {
    final other =
        QuicSipTransport(bindAddress: _lo, port: 0, verifyPeer: false);
    await other.start();
    addTearDown(other.close);
    final dest = other.localEndpoint;
    await expectLater(
      client.send(_request('OPTIONS', 'z9hG4bKn'), dest).timeout(
            const Duration(seconds: 15),
          ),
      throwsA(isA<TransportError>()),
    );
  });

  test('refuses other transports', () async {
    await expectLater(
      client.send(
        _request('OPTIONS', 'z9hG4bKu'),
        Endpoint(address: _lo, port: 5060, protocol: TransportProtocol.udp),
      ),
      throwsA(isA<TransportError>()),
    );
  });
}
