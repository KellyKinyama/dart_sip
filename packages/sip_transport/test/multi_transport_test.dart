import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Endpoint _ep(String ip, int port, TransportProtocol p) =>
    Endpoint(address: InternetAddress(ip), port: port, protocol: p);

class _FakeTransport implements SipTransport {
  _FakeTransport(this.localEndpoint);

  @override
  final Endpoint localEndpoint;
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final sent = <(String, Endpoint)>[];
  var started = false;
  var closed = false;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;
  @override
  Stream<TransportEvent> get events => _events.stream;
  @override
  Future<void> start() async => started = true;
  @override
  Future<void> close() async => closed = true;
  @override
  Future<void> send(List<int> bytes, Endpoint destination) async =>
      sent.add((latin1.decode(bytes), destination));

  void receive(String wire, Endpoint from) => _incoming.add(
    InboundSipMessage(
      message: const SipParser().parse(Uint8List.fromList(utf8.encode(wire))),
      source: from,
      local: localEndpoint,
      receivedAt: DateTime.now(),
    ),
  );
}

const _request =
    'BYE sip:bob@203.0.113.9 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 0.0.0.0:5060;branch=z9hG4bK-1;rport\r\n'
    'Via: SIP/2.0/UDP 198.51.100.1:5060;branch=z9hG4bK-0\r\n'
    'From: <sip:a@x>;tag=1\r\n'
    'To: <sip:b@x>;tag=2\r\n'
    'Call-ID: c\r\n'
    'CSeq: 2 BYE\r\n'
    'Content-Length: 4\r\n\r\n'
    'body';

void main() {
  late _FakeTransport udp;
  late _FakeTransport tcp;
  late _FakeTransport wss;
  late MultiSipTransport multi;

  setUp(() async {
    udp = _FakeTransport(_ep('0.0.0.0', 5060, TransportProtocol.udp));
    tcp = _FakeTransport(_ep('0.0.0.0', 5060, TransportProtocol.tcp));
    wss = _FakeTransport(_ep('192.0.2.1', 8443, TransportProtocol.wss));
    multi = MultiSipTransport([udp, tcp, wss], advertisedHost: 'pbx.example');
    await multi.start();
  });

  test('starts every listener and merges their inbound messages', () async {
    expect([udp, tcp, wss].every((t) => t.started), isTrue);
    final got = <TransportProtocol>[];
    multi.incoming.listen((m) => got.add(m.local.protocol));

    tcp.receive(_request, _ep('203.0.113.9', 40000, TransportProtocol.tcp));
    wss.receive(_request, _ep('203.0.113.9', 40001, TransportProtocol.wss));
    await Future<void>.delayed(Duration.zero);

    expect(got, [TransportProtocol.tcp, TransportProtocol.wss]);
  });

  test('sends through the listener for the destination protocol', () async {
    final dest = _ep('203.0.113.9', 40000, TransportProtocol.tcp);

    await multi.send(utf8.encode(_request), dest);

    expect(udp.sent, isEmpty);
    expect(tcp.sent.single.$2, dest);
  });

  test('rewrites only the top Via of a request to the listener used', () async {
    await multi.send(
      utf8.encode(_request),
      _ep('203.0.113.9', 40000, TransportProtocol.tcp),
    );
    await multi.send(
      utf8.encode(_request),
      _ep('203.0.113.9', 40001, TransportProtocol.wss),
    );

    final viaTcp = tcp.sent.single.$1.split('\r\n')[1];
    final viaWss = wss.sent.single.$1.split('\r\n')[1];
    expect(viaTcp, 'Via: SIP/2.0/TCP pbx.example:5060;branch=z9hG4bK-1;rport');
    expect(viaWss, 'Via: SIP/2.0/WSS 192.0.2.1:8443;branch=z9hG4bK-1;rport');
    expect(tcp.sent.single.$1, contains('Via: SIP/2.0/UDP 198.51.100.1:5060'));
    expect(tcp.sent.single.$1, endsWith('Content-Length: 4\r\n\r\nbody'));
  });

  test('handles the compact Via form', () async {
    await multi.send(
      utf8.encode(_request.replaceFirst('Via: ', 'v:')),
      _ep('203.0.113.9', 40000, TransportProtocol.tcp),
    );

    expect(tcp.sent.single.$1, contains('\r\nv:SIP/2.0/TCP pbx.example:5060;'));
  });

  test('sends responses unchanged', () async {
    const response =
        'SIP/2.0 200 OK\r\n'
        'Via: SIP/2.0/UDP 203.0.113.9:5060;branch=z9hG4bK-x\r\n'
        'Content-Length: 0\r\n\r\n';

    await multi.send(
      utf8.encode(response),
      _ep('203.0.113.9', 40000, TransportProtocol.tcp),
    );

    expect(tcp.sent.single.$1, response);
  });

  test('rejects a destination without a listener', () {
    expect(
      () => multi.send([1], _ep('203.0.113.9', 5061, TransportProtocol.tls)),
      throwsA(isA<TransportError>()),
    );
  });

  test('two listeners for one protocol are refused', () async {
    final dup = MultiSipTransport([
      _FakeTransport(_ep('0.0.0.0', 5060, TransportProtocol.udp)),
      _FakeTransport(_ep('0.0.0.0', 5070, TransportProtocol.udp)),
    ]);
    await expectLater(dup.start(), throwsArgumentError);
  });

  test('close closes every listener', () async {
    await multi.close();
    expect([udp, tcp, wss].every((t) => t.closed), isTrue);
  });
}
