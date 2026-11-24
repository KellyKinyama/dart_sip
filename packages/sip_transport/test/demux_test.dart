import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _local = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peer = Endpoint(
  address: InternetAddress('192.0.2.1'),
  port: 5060,
  protocol: TransportProtocol.udp,
);

class _FakeTransport implements SipTransport {
  final _incoming = StreamController<InboundSipMessage>();
  final _events = StreamController<TransportEvent>();
  final sent = <(List<int>, Endpoint)>[];

  @override
  Endpoint get localEndpoint => _local;
  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;
  @override
  Stream<TransportEvent> get events => _events.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> close() async {
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    sent.add((bytes, destination));
  }

  void receive(String method) {
    final wire =
        '$method sip:x@example.com SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 192.0.2.1:5060;branch=z9hG4bK-1\r\n'
        'From: <sip:a@example.com>;tag=a\r\n'
        'To: <sip:x@example.com>\r\n'
        'Call-ID: c1\r\n'
        'CSeq: 1 $method\r\n'
        'Content-Length: 0\r\n\r\n';
    _incoming.add(
      InboundSipMessage(
        message: const SipParser().parse(Uint8List.fromList(utf8.encode(wire))),
        source: _peer,
        local: _local,
        receivedAt: DateTime.now(),
      ),
    );
  }

  void emitEvent(TransportEvent e) => _events.add(e);
}

String _method(InboundSipMessage m) => (m.message as SipRequest).method;

void main() {
  late _FakeTransport inner;
  late SipTransportDemux<String> demux;

  setUp(() {
    inner = _FakeTransport();
    demux = SipTransportDemux<String>(
      inner: inner,
      router: (m) {
        final method = _method(m);
        if (method == 'REGISTER') return const ['registrar'];
        if (method == 'OPTIONS') return const ['registrar', 'calls'];
        if (method == 'MESSAGE') return const [];
        return const ['calls'];
      },
    );
  });

  tearDown(() async {
    await demux.stop();
    await inner.close();
  });

  test('routes each message to the lanes the router picks', () async {
    final registrar = <String>[];
    final calls = <String>[];
    demux.lane('registrar').incoming.listen((m) => registrar.add(_method(m)));
    demux.lane('calls').incoming.listen((m) => calls.add(_method(m)));
    demux.start();

    for (final m in ['REGISTER', 'INVITE', 'OPTIONS', 'MESSAGE', 'BYE']) {
      inner.receive(m);
    }
    await Future<void>.delayed(Duration.zero);

    expect(registrar, ['REGISTER', 'OPTIONS']);
    expect(calls, ['INVITE', 'OPTIONS', 'BYE']);
  });

  test('lanes share the inner endpoint and send path', () async {
    final lane = demux.lane('calls');
    demux.start();

    await lane.send([1, 2, 3], _peer);

    expect(lane.localEndpoint, _local);
    expect(inner.sent.single.$2, _peer);
  });

  test('transport events reach every lane', () async {
    final seen = <String>[];
    demux.lane('registrar').events.listen((_) => seen.add('registrar'));
    demux.lane('calls').events.listen((_) => seen.add('calls'));
    demux.start();

    inner.emitEvent(
      TransportParseError(source: _peer, error: 'bad', bytesReceived: 3),
    );
    await Future<void>.delayed(Duration.zero);

    expect(seen, unorderedEquals(['registrar', 'calls']));
  });

  test('router errors are reported and the message dropped', () async {
    Object? error;
    demux = SipTransportDemux<String>(
      inner: inner,
      router: (_) => throw StateError('boom'),
      onError: (e, _) => error = e,
    );
    final got = <InboundSipMessage>[];
    demux.lane('calls').incoming.listen(got.add);
    demux.start();

    inner.receive('INVITE');
    await Future<void>.delayed(Duration.zero);

    expect(error, isA<StateError>());
    expect(got, isEmpty);
  });

  test('closing a lane leaves the inner transport and other lanes', () async {
    final calls = <String>[];
    final registrarLane = demux.lane('registrar');
    demux.lane('calls').incoming.listen((m) => calls.add(_method(m)));
    demux.start();

    await registrarLane.close();
    inner.receive('REGISTER');
    inner.receive('INVITE');
    await Future<void>.delayed(Duration.zero);

    expect(calls, ['INVITE']);
    expect(() => registrarLane.send([1], _peer), throwsStateError);
  });
}
