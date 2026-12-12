@Tags(['loopback'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    expect(server.streamsWith(req.source), 1,
        reason: 'only the unanswered OPTIONS: keep-alives are PINGs');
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

  group('connection migration', () {
    late _Nat nat;
    late List<QuicPathChange> moves;

    setUp(() async {
      await server.close();
      server = QuicSipTransport(
        bindAddress: _lo,
        port: 0,
        certificate: cert,
        pathValidationTimeout: const Duration(milliseconds: 400),
      );
      await server.start();
      atServer = _Inbox(server);
      serverEp = server.localEndpoint;
      moves = [];
      server.pathChanges.listen(moves.add);
      nat = await _Nat.start(serverEp);
      addTearDown(nat.close);
    });

    /// REGISTER through the NAT; returns where the server saw it from.
    Future<Endpoint> register() async {
      await client.send(_request('REGISTER', 'z9hG4bKr1'), nat.front);
      final req = await atServer.next();
      await server.send(_response(200, 'z9hG4bKr1', 'REGISTER'), req.source);
      await atClient.next();
      return req.source;
    }

    test('the server follows a client whose NAT mapping changes', () async {
      final first = await register();
      expect(first.port, nat.back.port);

      await nat.rebind();
      await client.send(_request('OPTIONS', 'z9hG4bKo1'), nat.front);
      final opt = await atServer.next();
      expect(opt.source.port, nat.back.port);
      expect(opt.source.port, isNot(first.port));
      await server.send(_response(200, 'z9hG4bKo1', 'OPTIONS'), opt.source);
      expect(((await atClient.next()).message as SipResponse).statusCode, 200);

      await _settle();
      expect(moves.map((m) => m.state), [
        QuicPathState.validating,
        QuicPathState.validated,
      ]);
      expect(server.currentAddressOf(first)?.port, nat.back.port);

      // The registrar still has the old address: it leads to the
      // connection, wherever the client now is.
      await server.send(_request('INVITE', 'z9hG4bKi1'), first);
      final inv = await atClient.next();
      expect((inv.message as SipRequest).method, 'INVITE');
      expect(server.activeConnections, 1);
    });

    test('an old packet replayed from elsewhere moves nothing', () async {
      final first = await register();
      final old = nat.fromClient.last;
      final spoof = await RawDatagramSocket.bind(_lo, 0);
      addTearDown(spoof.close);
      spoof.send(old, serverEp.address, serverEp.port);
      await _settle();
      expect(moves, isEmpty);
      expect(server.currentAddressOf(first)?.port, nat.back.port);
    });

    test('a new path that never answers is dropped for the old one', () async {
      final first = await register();
      // An on-path attacker forwards the client's next packet from an
      // address of its own that leads nowhere.
      nat.divertNext = true;
      await client.send(_request('OPTIONS', 'z9hG4bKo2'), nat.front);
      final opt = await atServer.next();
      expect(opt.source.port, isNot(first.port));
      // The answer waits for the path; then goes the validated way.
      await server.send(_response(200, 'z9hG4bKo2', 'OPTIONS'), opt.source);
      expect(((await atClient.next()).message as SipResponse).statusCode, 200);

      // Back on the client's real path: the check timed out, or the
      // client's own next packet (newer) came that way first.
      expect(moves.first.state, QuicPathState.validating);
      expect(moves.last.state,
          isIn([QuicPathState.failed, QuicPathState.validated]));
      expect(moves.last.to.port, first.port);
      expect(server.currentAddressOf(first)?.port, first.port);
    });

    test('connection IDs change when either end moves (RFC 9000 §9.5)',
        () async {
      final first = await register();
      // Spare IDs reach both ends with the next exchanges.
      await client.send(_request('OPTIONS', 'z9hG4bKc0'), nat.front);
      final o0 = await atServer.next();
      await server.send(_response(200, 'z9hG4bKc0', 'OPTIONS'), o0.source);
      await atClient.next();
      await _settle(200);

      // The client moves (a new socket behind the same NAT mapping).
      final clientBefore = _Nat.dcids(nat.fromClient);
      final n0 = nat.fromClient.length;
      await client.rebind();
      await client.send(_request('OPTIONS', 'z9hG4bKc1'), nat.front);
      final o1 = await atServer.next();
      await server.send(_response(200, 'z9hG4bKc1', 'OPTIONS'), o1.source);
      await atClient.next();
      final clientAfter = _Nat.dcids(nat.fromClient.skip(n0));
      expect(clientAfter, isNotEmpty);
      expect(clientAfter.intersection(clientBefore), isEmpty);

      // The NAT remaps: the server, following, switches too.
      await _settle(200);
      final serverBefore = _Nat.dcids(nat.fromServer);
      await nat.rebind();
      final n1 = nat.fromServer.length;
      await client.send(_request('OPTIONS', 'z9hG4bKc2'), nat.front);
      final o2 = await atServer.next();
      await server.send(_response(200, 'z9hG4bKc2', 'OPTIONS'), o2.source);
      await atClient.next();
      final serverAfter = _Nat.dcids(nat.fromServer.skip(n1));
      expect(serverAfter, isNotEmpty);
      expect(serverAfter.intersection(serverBefore), isEmpty);
      expect(server.currentAddressOf(first)?.port, nat.back.port);
    });

    test('a client that rebinds its socket keeps its connection', () async {
      await client.send(_request('REGISTER', 'z9hG4bKr2'), serverEp);
      final req = await atServer.next();
      await server.send(_response(200, 'z9hG4bKr2', 'REGISTER'), req.source);
      await atClient.next();
      final before = client.boundEndpoint;

      await client.rebind();
      expect(client.boundEndpoint.port, isNot(before.port));
      // What SIP advertises stays: one registrar binding per phone.
      expect(client.localEndpoint.port, before.port);
      await _settle();
      expect(
          server.currentAddressOf(req.source)?.port, client.boundEndpoint.port);

      await server.send(_request('MESSAGE', 'z9hG4bKm1'), req.source);
      final msg = await atClient.next();
      expect((msg.message as SipRequest).method, 'MESSAGE');
      expect(client.activeConnections, 1);
      expect(server.activeConnections, 1);
    });
  });
}

/// A NAT between the client and the server: the client sends to
/// [front]; the server sees [back], which [rebind] replaces.
final class _Nat {
  _Nat._(this.server, this.front_);

  static Future<_Nat> start(Endpoint server) async {
    final front = await RawDatagramSocket.bind(_lo, 0);
    final nat = _Nat._(server, front);
    nat._attach(await RawDatagramSocket.bind(_lo, 0));
    front.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = front.receive()) != null) {
        nat._client = (d!.address, d.port);
        final data = d.data;
        nat.fromClient.add(data);
        if (nat.divertNext) {
          nat.divertNext = false;
          nat._divert.then((s) => s.send(data, server.address, server.port));
        } else {
          nat.back.send(data, server.address, server.port);
        }
      }
    });
    return nat;
  }

  final Endpoint server;
  final RawDatagramSocket front_;
  late RawDatagramSocket back;
  (InternetAddress, int)? _client;
  final List<Uint8List> fromClient = [];
  final List<Uint8List> fromServer = [];

  /// Destination connection IDs of short-header packets in [packets].
  static Set<String> dcids(Iterable<Uint8List> packets) => {
        for (final d in packets)
          if (d.length > 9 && (d[0] & 0x80) == 0) d.sublist(1, 9).join(','),
      };

  /// Send the client's next datagram from a socket nothing comes back
  /// through.
  var divertNext = false;
  late final Future<RawDatagramSocket> _divert = RawDatagramSocket.bind(_lo, 0);

  Endpoint get front => Endpoint(
        address: _lo,
        port: front_.port,
        protocol: TransportProtocol.quic,
      );

  void _attach(RawDatagramSocket s) {
    back = s;
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = s.receive()) != null) {
        final c = _client;
        fromServer.add(d!.data);
        if (c != null) front_.send(d.data, c.$1, c.$2);
      }
    });
  }

  Future<void> rebind() async {
    final old = back;
    _attach(await RawDatagramSocket.bind(_lo, 0));
    old.close();
  }

  Future<void> close() async {
    front_.close();
    back.close();
    (await _divert).close();
  }
}
